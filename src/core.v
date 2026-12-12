// FlexPIO v3 core (docs/design-notes.md, "v3: 32-bit ISA, host port, separate data memory").
//
// Pipeline (as v2 step 10):
//   fetch:   fetch_addr goes straight into the instruction memory (the macro registers it), so the
//            memory output shows mem[fa] in the next cycle. Port A reads every cycle.
//   execute: the instruction register (ir) holds the instruction at pc_e. Everything executes here.
// Costs: control instructions (JMP, CALL, RET, JMPR, BR, BRBIT, DJNZ, BRQ) 2 cycles, taken or not; LOAD 2;
// DELAY N cycles; IN_S/OUT_S bits * N + 2; WAIT/SEND/RECV until they can finish; the rest 1.
//
// Halt: the core finishes nothing while halted (a LOAD's second cycle still writes its register).
// When it runs again it refetches the instruction it had not finished (1 bubble), so code written
// by the host while it was halted is seen. Restart: address 0, return stack, stalls, serial unit
// and LOAD cleared; registers and pins are kept (as v2).
//
// Blocks: decoder.v (opcode flags, register numbers), regfile.v, alu.v, branch_unit.v (the branch
// decision), stall_unit.v (DELAY, WAIT), program_counter.v (fetch, instruction register, return
// stack, halt/resume), serial_unit.v (IN_S/OUT_S). This file wires them and holds what touches
// several of them: the execute/finish timing, LOAD's second cycle, the register write port and the
// requests to the memories, pins and mailbox.
`default_nettype none

module core #(
	parameter [2:0] CORE_ID = 3'd0,
	parameter       NUM_CORES = 2
) (
	input  wire        clk,
	input  wire        rst_n,
	input  wire        halted,        // level: the host halted this core (1 after reset)
	input  wire        restart,       // pulse: restart at address 0 (the host also clears halted)
	input  wire        step,          // pulse (host STEP, only while halted): run one instruction

	// Instruction memory, port A
	output wire [8:0]  fetch_addr,
	input  wire [31:0] instr,

	// CSTORE: one word into any core's instruction memory (port B)
	output wire        cs_we,
	output wire [2:0]  cs_core,
	output wire [8:0]  cs_addr,
	output wire [31:0] cs_data,

	// Data memory (dmem.v): a read's data comes back in the next cycle
	output wire        dm_rd,
	output wire        dm_wr,
	output wire [10:0] dm_addr,       // byte address (a word access ignores bit 0); dmem.v uses its low DM_AW bits
	output wire        dm_word,
	output wire [15:0] dm_wdata,      // byte access: the byte in [7:0]
	input  wire [15:0] dm_rdata,      // the word containing the byte

	// Pins (pins.v). pins_in: {ui, uo, uio} as programs read them (synchronised)
	input  wire [23:0] pins_in,
	output wire        out_we,        // OUT_P / OUT_I finishes
	output wire [1:0]  out_g,
	output wire [7:0]  out_val,
	output wire [7:0]  out_mask,
	output wire [1:0]  out_mode,
	output wire        ss_we,         // side-set: first cycle of an instruction with [25] set
	output wire [1:0]  ss_val,
	output wire        own_we,        // PINOWN finishes
	output wire [1:0]  own_g,
	output wire [7:0]  own_mask,
	output wire        own_free,
	input  wire [7:0]  own_held,      // pins of own_g this core holds after this cycle's PINOWN
	output wire [15:0] alt_sel,       // serial unit drives these pins (0-15) ...
	output wire [15:0] alt_out,       // ... with these levels

	// Mailbox (mailbox.v)
	output wire        mbox_send_req,
	output wire        mbox_recv_req,
	output wire [2:0]  mbox_core_sel,
	output wire [15:0] mbox_send_data,
	input  wire        mbox_send_stall,
	input  wire        mbox_recv_stall,
	input  wire        mbox_recv_wr,
	input  wire [15:0] mbox_recv_data,
	// Host FIFOs (fifo8.v in project.v): all status from registered counts
	input  wire [7:0]  h2c_head,      // host-to-core FIFO: oldest byte
	input  wire        h2c_empty,
	input  wire [3:0]  h2c_level,
	input  wire        c2h_full,      // core-to-host FIFO
	input  wire [3:0]  c2h_level,
	output wire        c2h_wr,        // PUSH finishes: c2h_data into the core-to-host FIFO
	output wire [7:0]  c2h_data,
	output wire        h2c_rd,        // PULL finishes: drop the head byte
	output wire        irq_set,       // IRQ finishes
	input  wire [7:0]  mbox_in_map,
	input  wire [7:0]  mbox_out_map,

	// Host view (PEEK)
	input  wire [3:0]  dbg_reg,
	output wire [15:0] dbg_reg_data,
	output wire [8:0]  pc_e,
	output wire [7:0]  status0,       // {halted, stalled, ld2, delay, wait, serial busy, send stall, recv stall}
	output wire [2:0]  stack_depth
`ifdef FORMAL
	,
	output wire [31:0] f_ir,          // formal only (formal/core_fv.sv): the instruction register,
	output wire        f_exec,        // an instruction is in execute and the core runs,
	output wire        f_retire,      // it completes this cycle (a LOAD: its first cycle),
	output wire        f_take,        // a control instruction takes its jump,
	output wire        f_advance,     // the instruction register loads the memory output
	output wire [8:0]  f_jt           // the jump target (JMPR: base + Ra)
`endif
);
	`include "flexpio_isa.vh"

	// ------------------------------------------------------------------ decode
	wire [31:0] ir;
	wire        valid_e, run, resume, redirect, advance;
	wire o_in_p, o_in_pi, o_out_p, o_out_i, o_pinown, o_in_s, o_out_s, o_rate, o_ratei;
	wire o_wait, o_waiti, o_delay, o_load, o_store, o_send, o_recv, o_mbox, o_cstore;
	wire o_ldi, o_mov, o_alu, o_alui, o_jmp, o_call, o_ret, o_br, o_bri, o_brbit, o_djnz, o_jmpr, o_brq, o_push, o_pull, o_fstat, o_irq, o_crc, o_crcrd, o_crccfg, o_sermode;
	wire o_ctl, o_bform, o_wt;
	wire [3:0] f_rd, ra_i, rb_i;
	wire [3:0] f_ra = ir[18:15];
	wire [3:0] b_ra = ir[20:17];
	decoder u_dec (
		.ir(ir), .o_in_p(o_in_p), .o_in_pi(o_in_pi), .o_out_p(o_out_p), .o_out_i(o_out_i),
		.o_pinown(o_pinown), .o_in_s(o_in_s), .o_out_s(o_out_s), .o_rate(o_rate), .o_ratei(o_ratei),
		.o_wait(o_wait), .o_waiti(o_waiti), .o_delay(o_delay), .o_load(o_load), .o_store(o_store),
		.o_send(o_send), .o_recv(o_recv), .o_mbox(o_mbox), .o_cstore(o_cstore), .o_ldi(o_ldi),
		.o_mov(o_mov), .o_alu(o_alu), .o_alui(o_alui), .o_jmp(o_jmp), .o_call(o_call), .o_ret(o_ret),
		.o_br(o_br), .o_bri(o_bri), .o_brbit(o_brbit), .o_djnz(o_djnz), .o_jmpr(o_jmpr), .o_brq(o_brq), .o_push(o_push), .o_pull(o_pull), .o_fstat(o_fstat), .o_irq(o_irq), .o_crc(o_crc), .o_crcrd(o_crcrd), .o_crccfg(o_crccfg), .o_sermode(o_sermode),
		.o_ctl(o_ctl), .o_bform(o_bform), .o_wt(o_wt), .f_rd(f_rd), .ra_i(ra_i), .rb_i(rb_i)
	);

	// ------------------------------------------------------------------ registers
	wire [15:0] ra, rb, rc;
	reg         wr_en;
	reg  [3:0]  wr_a;
	reg  [15:0] wr_d;
	// The Rd-source port is shared with the host's PEEK (saves a 16:1 x 16 read mux per core): when the
	// instruction in execute does not read Rd as a source, the port reads dbg_reg and dbg_q captures it.
	// PEEK holds dbg_reg for a whole SPI byte, and every loop has a branch, so dbg_q catches up.
	wire        use_rc = run && valid_e && (o_store || o_cstore || o_out_s || o_wt);
	reg  [15:0] dbg_q;
	// Ra / Rb of the instruction in execute next cycle: ir changes only when it loads the memory output.
	wire        n_bform = instr[31:26] == OP_BR || instr[31:26] == OP_BRI
	                   || instr[31:26] == OP_BRBIT || instr[31:26] == OP_DJNZ;
	wire        n_ra_b  = n_bform || instr[31:26] == OP_JMPR;    // Ra at [20:17] (decoder.v's ra_i)
	wire [3:0]  ra_in   = n_ra_b ? instr[20:17] : instr[18:15];
	wire [3:0]  rb_in   = n_bform ? instr[16:13] : instr[14:11];
	regfile u_rf (
		.clk(clk), .rst_n(rst_n), .adv(advance), .ra_in(ra_in), .rb_in(rb_in), .rc_i(use_rc ? f_rd : dbg_reg),
		.ra(ra), .rb(rb), .rc(rc), .wr_en(wr_en), .wr_a(wr_a), .wr_d(wr_d)
	);
	always @(posedge clk or negedge rst_n)
		if (!rst_n)       dbg_q <= 16'd0;
		else if (!use_rc) dbg_q <= rc;
	assign dbg_reg_data = dbg_q;

	// ------------------------------------------------------------------ ALU and branch decision
	wire [15:0] alu_y, dec;
	wire        alu_wr, cond;
	// The immediate select is decoded from the fetched instruction into a flop (timing, 2026-12-11):
	// the opcode decode was in front of the ALU's B input on the slowest path. Same as o_alui, since
	// ir loads only on advance and resets to 0.
	reg alui_q;
	always @(posedge clk or negedge rst_n)
		if (!rst_n)       alui_q <= 1'b0;
		else if (advance) alui_q <= instr[31:26] == OP_ALUI;
	alu u_alu (.op(ir[3:0]), .a(ra), .b(alui_q ? {{5{ir[14]}}, ir[14:4]} : rb), .y(alu_y), .wr(alu_wr));
	branch_unit u_br (.ir(ir), .o_bri(o_bri), .o_brbit(o_brbit), .o_djnz(o_djnz), .ra(ra), .rb(rb),
		.cond(cond), .dec(dec));
	// BRQ: the queue states are all registered (mailbox counts; the host FIFOs once they exist)
	wire [2:0] q_k = ir[19:17];
	// ROOM needs a queue: a core that does not exist (or the core's own number) has none, so ROOM is
	// never taken there, the same as MSG (2026-12-12; until then ROOM was always taken for them)
	wire       q_ok = ({29'd0, q_k} < NUM_CORES) && (q_k != CORE_ID);
	reg        qcond;
	always @(*) case (ir[22:21])
		2'd0:    qcond = !h2c_empty;                  // host data waiting
		2'd1:    qcond = !c2h_full;                   // room to the host
		2'd2:    qcond = mbox_in_map[q_k];            // a message from core k is waiting
		default: qcond = q_ok && !mbox_out_map[q_k];  // the queue to core k has room
	endcase
	wire take = o_jmp || o_call || o_jmpr || (o_bform && cond) || (o_brq && qcond);
	// JMPR: base + Ra (low 9 bits, wraps)
	wire [8:0] jt = o_jmpr ? ir[8:0] + ra[8:0] : ir[8:0];

	// ------------------------------------------------------------------ pins as programs read them
	wire [1:0]  grp = ir[1:0];
	wire [7:0]  gpins = grp == G_UIO ? pins_in[7:0] : grp == G_UO ? pins_in[15:8]
	                  : grp == G_UI  ? pins_in[23:16] : 8'd0;

	// ------------------------------------------------------------------ execute and stalls
	// exec: an instruction is in execute and the core runs. finish: it completes this cycle.
	// Not in the resume cycle: that cycle only refetches the instruction (found by formal/core.sby:
	// without !resume, the instruction completed in the resume cycle and again after the refetch)
	reg         ld2;        // second cycle of a LOAD
	reg  [3:0]  ld_rd;
	reg         ld_w, ld_hi;
	reg         ss_done;    // side-set of the instruction in execute already applied (stalling instr)
	wire exec = valid_e && run && !ld2 && !resume;

	wire        d_stall, w_stall, w_to, s_stall, s_busy;
	wire [15:0] w_left, rate_m1, s_rx;
	stall_unit u_stall (
		.clk(clk), .rst_n(rst_n), .restart(restart), .exec(exec), .ir(ir),
		.o_delay(o_delay), .o_wt(o_wt), .o_waiti(o_waiti), .gpins(gpins), .ra(ra), .rb(rb), .rc(rc),
		.rate_m1(rate_m1), .d_stall(d_stall), .w_stall(w_stall), .w_to(w_to), .w_left(w_left)
	);

	wire mb_stall = (o_send && mbox_send_stall) || (o_recv && mbox_recv_stall);
	wire hf_stall = (o_push && c2h_full) || (o_pull && h2c_empty)          // host FIFOs
	             || ((o_crc || o_crcrd || o_crccfg) && crc_busy);                      // CRC unit busy (shifting, or a serial bit waiting)
	wire stalled  = d_stall || w_stall || s_stall || mb_stall || hf_stall || o_load;   // a LOAD always holds once
	wire finish   = exec && !stalled;            // the instruction completes this cycle
	wire first    = exec && !ss_done;            // first cycle of the instruction in execute

	// ------------------------------------------------------------------ STEP
	// step_q releases the halt until one instruction completes (with its stalls; a LOAD counts at
	// its first cycle, its second runs anyway). Both inputs of halted_eff are flops, and finish only
	// feeds step_q's D, so STEP adds nothing to the long paths.
	reg  step_q;
	wire halted_eff = halted && !step_q;
	always @(posedge clk or negedge rst_n)
		if (!rst_n)                          step_q <= 1'b0;
		else if (restart)                    step_q <= 1'b0;
		else if (step)                       step_q <= 1'b1;
		else if (finish || (exec && o_load)) step_q <= 1'b0;

	// ------------------------------------------------------------------ program counter
	program_counter u_pc (
		.clk(clk), .rst_n(rst_n), .halted(halted_eff), .restart(restart), .instr(instr),
		.finish(finish), .ld2(ld2), .o_ctl(o_ctl), .o_call(o_call), .o_ret(o_ret), .take(take), .jt(jt),
		.fetch_addr(fetch_addr), .ir(ir), .valid_e(valid_e), .pc_e(pc_e), .run(run), .resume(resume),
		.redirect(redirect), .advance(advance), .depth(stack_depth)
	);

	// ------------------------------------------------------------------ LOAD (2 cycles) and side-set state
	wire        finish_ld1 = exec && o_load;              // LOAD's first cycle: the read is issued
	wire [10:0] ld_addr    = {1'b0, ir[14:5]} + ra[10:0];   // base 0-1023 + index, mod the memory size
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			ld2 <= 1'b0; ld_rd <= 4'd0; ld_w <= 1'b0; ld_hi <= 1'b0; ss_done <= 1'b0;
		end else begin
			// A LOAD's second cycle runs even if the core is halted or restarted meanwhile
			ld2 <= finish_ld1;
			if (finish_ld1) begin ld_rd <= f_rd; ld_w <= ir[3]; ld_hi <= ld_addr[0]; end
			if (restart || resume || redirect || advance) ss_done <= 1'b0;
			else if (run && first && stalled)             ss_done <= 1'b1;
		end
	end

	// ------------------------------------------------------------------ data memory
	assign dm_rd    = finish_ld1;
	assign dm_wr    = finish && o_store;
	assign dm_addr  = ld_addr;
	assign dm_word  = ir[3];
	assign dm_wdata = rc;
	wire [15:0] ld_val = ld_w ? dm_rdata : {8'd0, ld_hi ? dm_rdata[15:8] : dm_rdata[7:0]};

	// ------------------------------------------------------------------ CSTORE
	assign cs_we   = finish && o_cstore;
	assign cs_core = ir[10:8];
	assign cs_addr = ra[8:0];
	assign cs_data = {rc, rb};

	// ------------------------------------------------------------------ pins
	assign out_we   = finish && (o_out_p || o_out_i);
	assign out_g    = grp;
	assign out_val  = o_out_i ? ir[22:15] : ra[7:0];
	assign out_mask = o_out_i ? ir[14:7]  : rb[7:0];
	assign out_mode = ir[3:2];
	assign ss_we    = first && ir[25];
	assign ss_val   = ir[24:23];
	assign own_we   = finish && o_pinown;
	assign own_g    = grp;
	assign own_mask = ir[5] ? ir[14:7] : ra[7:0];
	assign own_free = ir[4];

	// ------------------------------------------------------------------ mailbox
	// ------------------------------------------------------------------ CRC unit (helper 1)
	wire        crc_busy, s_feed, s_feed_bit, s_feed_lsb;
	wire [31:0] crc_val;
`ifdef FLEXPIO_NO_CRC
	assign crc_busy = 1'b0;                 // measurement build: no CRC unit
	assign crc_val  = 32'd0;
	wire   _unused_crc = &{s_feed, s_feed_bit, s_feed_lsb, o_crccfg, 1'b0};
`else
	crc_unit u_crc (
		.clk(clk), .rst_n(rst_n), .restart(restart),
		.cfg_we(finish && o_crccfg), .cfg_init(ir[0]), .cfg_val({ra, rb}),
		.start(finish && o_crc), .data(ra), .n(ir[3:0]), .lsb(ir[4]), .clr(finish && o_crcrd && ir[1]),
		.feed(s_feed), .feed_bit(s_feed_bit), .feed_lsb(s_feed_lsb), .busy(crc_busy), .crc(crc_val)
	);
`endif

	assign c2h_wr   = finish && o_push;
	assign c2h_data = ra[7:0];
	assign h2c_rd   = finish && o_pull;
	assign irq_set  = finish && o_irq;

	assign mbox_send_req  = exec && o_send;
	assign mbox_recv_req  = exec && o_recv;
	assign mbox_core_sel  = o_send ? ir[21:19] : ir[17:15];
	assign mbox_send_data = ra;

	// ------------------------------------------------------------------ serial unit
	serial_unit u_serial (
		.clk(clk), .rst_n(rst_n), .restart(restart), .run(exec),
		.is_rate(finish && (o_rate || o_ratei)), .rate_val(o_ratei ? ir[15:0] : ra),
		.is_mode(finish && o_sermode), .mode_val(ir[7:0]),
		.is_out_s(o_out_s), .is_in_s(o_in_s),
		.data_pin(ir[18:14]), .clk_pin(ir[13:9]), .bit_count(ir[8:5]), .flags(ir[3:0]),
		.tx_data(rc), .pins(pins_in),
		.stall(s_stall), .busy(s_busy), .rate_m1_o(rate_m1), .rx_data(s_rx),
		.alt_sel(alt_sel), .alt_out(alt_out), .crc_feed(s_feed), .crc_bit(s_feed_bit), .crc_lsb(s_feed_lsb)
	);

	// ------------------------------------------------------------------ register write (one port)
	// The address and data are chosen from the opcode alone; only the enable waits for finish
	// (timing, 2026-12-08: finish comes from the stall logic late in the cycle, and gating the data
	// mux with it put the stall logic in front of all 16 data bits). Same writes as before: the
	// data only matters when the enable is set.
	always @(*) begin
		wr_a = f_rd; wr_d = alu_y;
		if (ld2) begin
			wr_a = ld_rd; wr_d = ld_val;
		end else if (o_load) begin                                // LOAD +: Ra += 1 or 2 now
			wr_a = f_ra; wr_d = ra + (ir[3] ? 16'd2 : 16'd1);
		end else if (o_ldi)                wr_d = ir[15:0];
		else if (o_mov)                    wr_d = ra;
		else if (o_alu || o_alui)          wr_d = alu_y;
		else if (o_djnz)                   begin wr_a = b_ra; wr_d = dec; end
		else if (o_store)                  begin wr_a = f_ra; wr_d = ra + (ir[3] ? 16'd2 : 16'd1); end
		else if (o_in_p || o_in_pi)        wr_d = {8'd0, gpins & (o_in_pi ? ir[14:7] : ra[7:0])};
		else if (o_in_s)                   wr_d = s_rx;
		else if (o_wt)                     wr_d = w_left;
		else if (o_recv)                   wr_d = mbox_recv_data;
		else if (o_mbox)                   wr_d = {8'd0, ir[0] ? mbox_out_map : mbox_in_map};
		else if (o_pinown)                 wr_d = {8'd0, own_held};
		else if (o_pull)                   wr_d = {8'd0, h2c_head};
		else if (o_fstat)                  wr_d = {12'd0, ir[0] ? 4'd8 - c2h_level : h2c_level};
		else if (o_crcrd)                  wr_d = ir[0] ? crc_val[31:16] : crc_val[15:0];
	end
	always @(*) begin
		wr_en = 1'b0;
		if (ld2)                           wr_en = 1'b1;
		else if (finish_ld1)               wr_en = ir[4];
		else if (finish) begin
			if (o_ldi || o_mov || o_djnz || o_in_p || o_in_pi || o_in_s || o_mbox || o_pinown || o_pull || o_fstat || o_crcrd) wr_en = 1'b1;
			else if (o_alu || o_alui)      wr_en = alu_wr;
			else if (o_store)              wr_en = ir[4];
			else if (o_wt)                 wr_en = w_to;
			else if (o_recv)               wr_en = mbox_recv_wr;
		end
	end

`ifdef FORMAL
	assign f_ir      = ir;
	assign f_exec    = exec;
	assign f_retire  = finish || finish_ld1;
	assign f_take    = take;
	assign f_advance = advance;
	assign f_jt      = jt;
`endif

	assign status0 = {halted, exec && stalled, ld2, d_stall && exec, w_stall && exec, s_busy,
	                  exec && o_send && mbox_send_stall, exec && o_recv && mbox_recv_stall};
endmodule
