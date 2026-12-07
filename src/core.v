// FlexPIO v3 core (docs/design-notes.md, "v3: 32-bit ISA, host port, separate data memory").
//
// Pipeline (as v2 step 10):
//   fetch:   fetch_addr goes straight into the instruction memory (the macro registers it), so the
//            memory output shows mem[fa] in the next cycle. Port A reads every cycle.
//   execute: the instruction register (ir) holds the instruction at pc_e. Everything executes here.
// Costs: control instructions (JMP, CALL, RET, BR, BRBIT, DJNZ) 2 cycles, taken or not; LOAD 2;
// DELAY N cycles; IN_S/OUT_S bits * N + 2; WAIT/SEND/RECV until they can finish; the rest 1.
//
// Halt: the core finishes nothing while halted (a LOAD's second cycle still writes its register).
// When it runs again it refetches the instruction it had not finished (1 bubble), so code written
// by the host while it was halted is seen. Restart: address 0, return stack, stalls, serial unit
// and LOAD cleared; registers and pins are kept (as v2).
`default_nettype none

module core #(
	parameter [2:0] CORE_ID = 3'd0
) (
	input  wire        clk,
	input  wire        rst_n,
	input  wire        halted,        // level: the host halted this core (1 after reset)
	input  wire        restart,       // pulse: restart at address 0 (the host also clears halted)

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
	input  wire [7:0]  mbox_in_map,
	input  wire [7:0]  mbox_out_map,

	// Host view (PEEK)
	input  wire [3:0]  dbg_reg,
	output wire [15:0] dbg_reg_data,
	output reg  [8:0]  pc_e,
	output wire [7:0]  status0,       // {halted, stalled, ld2, delay, wait, serial busy, send stall, recv stall}
	output wire [2:0]  stack_depth
`ifdef FORMAL
	,
	output wire [31:0] f_ir,          // formal only (formal/core_fv.sv): the instruction register,
	output wire        f_exec,        // an instruction is in execute and the core runs,
	output wire        f_retire,      // it completes this cycle (a LOAD: its first cycle),
	output wire        f_take,        // a control instruction takes its jump,
	output wire        f_advance      // the instruction register loads the memory output
`endif
);
	`include "flexpio_isa.vh"

	// ------------------------------------------------------------------ fetch / pipeline state
	reg  [8:0]  fa;         // address the memory output belongs to
	reg         dv;         // the memory output is on the program's path
	reg  [31:0] ir;
	reg         valid_e;    // ir holds an instruction (not a bubble)
	reg         halted_q;
	reg         ld2;        // second cycle of a LOAD
	reg  [3:0]  ld_rd;
	reg         ld_w, ld_hi;
	reg         ss_done;    // side-set of the instruction in execute already applied (stalling instr)
	reg  [8:0]  ret0, ret1, ret2, ret3;
	reg  [2:0]  depth;

	wire resume = halted_q && !halted && !restart;
	wire run    = !halted && !restart;

	wire [5:0] op = ir[31:26];
	wire [3:0] f_rd = ir[22:19];
	wire [3:0] f_ra = ir[18:15];
	wire [3:0] f_rb = ir[14:11];
	wire [3:0] b_ra = ir[20:17];
	wire [3:0] b_rb = ir[16:13];

	// Opcode flags (a reserved opcode matches none: a 1-cycle NOP)
	wire o_in_p   = op == OP_IN_P,   o_in_pi  = op == OP_IN_PI;
	wire o_out_p  = op == OP_OUT_P,  o_out_i  = op == OP_OUT_I;
	wire o_pinown = op == OP_PINOWN;
	wire o_in_s   = op == OP_IN_S,   o_out_s  = op == OP_OUT_S;
	wire o_rate   = op == OP_RATE,   o_ratei  = op == OP_RATEI;
	wire o_wait   = op == OP_WAIT,   o_waiti  = op == OP_WAITI;
	wire o_delay  = op == OP_DELAY;
	wire o_load   = op == OP_LOAD,   o_store  = op == OP_STORE;
	wire o_send   = op == OP_SEND,   o_recv   = op == OP_RECV,  o_mbox = op == OP_MBOX;
	wire o_cstore = op == OP_CSTORE;
	wire o_ldi    = op == OP_LDI,    o_mov    = op == OP_MOV;
	wire o_alu    = op == OP_ALU,    o_alui   = op == OP_ALUI;
	wire o_jmp    = op == OP_JMP,    o_call   = op == OP_CALL,  o_ret  = op == OP_RET;
	wire o_br     = op == OP_BR,     o_bri    = op == OP_BRI;
	wire o_brbit  = op == OP_BRBIT,  o_djnz   = op == OP_DJNZ;
	wire o_ctl    = o_jmp || o_call || o_ret || o_br || o_bri || o_brbit || o_djnz;
	wire o_bform  = o_br || o_bri || o_brbit || o_djnz;     // branch register layout
	wire o_serial = o_in_s || o_out_s;
	wire o_wt     = o_wait || o_waiti;

	// ------------------------------------------------------------------ register file
	reg  [15:0] rf [0:15];       // rf[0] is never written (R0 reads 0); declared so every index is in range
	wire [3:0]  ra_i = o_bform ? b_ra : f_ra;
	wire [3:0]  rb_i = o_bform ? b_rb : f_rb;
	wire [15:0] ra = (ra_i == 4'd0) ? 16'd0 : rf[ra_i];
	wire [15:0] rb = (rb_i == 4'd0) ? 16'd0 : rf[rb_i];
	wire [15:0] rc = (f_rd == 4'd0) ? 16'd0 : rf[f_rd];    // Rd field as a source (STORE, OUT_S, CSTORE, WAIT Rt)
	assign dbg_reg_data = (dbg_reg == 4'd0) ? 16'd0 : rf[dbg_reg];

	// ------------------------------------------------------------------ ALU
	wire [15:0] imm11 = {{5{ir[14]}}, ir[14:4]};
	wire [15:0] opb   = o_alui ? imm11 : rb;
	wire [3:0]  sh    = opb[3:0];
	reg  [15:0] alu_y;
	integer k;
	always @(*) begin
		alu_y = 16'd0;
		case (ir[3:0])
			ALU_ADD:   alu_y = ra + opb;
			ALU_SUB:   alu_y = ra - opb;
			ALU_AND:   alu_y = ra & opb;
			ALU_OR:    alu_y = ra | opb;
			ALU_XOR:   alu_y = ra ^ opb;
			ALU_SHL:   alu_y = ra << sh;
			ALU_SHR:   alu_y = ra >> sh;
			ALU_ROL:   alu_y = (ra << sh) | (ra >> (5'd16 - {1'b0, sh}));
			ALU_ROR:   alu_y = (ra >> sh) | (ra << (5'd16 - {1'b0, sh}));
			ALU_NOT:   alu_y = ~ra;
			ALU_SWAP:  alu_y = {ra[7:0], ra[15:8]};
			ALU_BREV:  for (k = 0; k < 16; k = k + 1) alu_y[k] = ra[15 - k];
			ALU_PAR:   alu_y = {15'd0, ^ra};
			ALU_BREVB: for (k = 0; k < 16; k = k + 1) alu_y[k] = ra[(k & 8) | (7 - (k & 7))];
			default:   alu_y = 16'd0;
		endcase
	end
	wire alu_wr = ir[3:0] <= ALU_BREVB;

	// ------------------------------------------------------------------ branches
	wire [15:0] cmp_b = o_bri ? {8'd0, ir[16:9]} : rb;
	wire [15:0] dec   = ra - 16'd1;
	reg         cond;
	always @(*) begin
		if (o_brbit)     cond = ra[ir[16:13]] == ir[21];
		else if (o_djnz) cond = dec != 16'd0;
		else case (ir[22:21])
			COND_EQ: cond = ra == cmp_b;
			COND_NE: cond = ra != cmp_b;
			COND_LT: cond = ra <  cmp_b;
			default: cond = ra >= cmp_b;
		endcase
	end

	// ------------------------------------------------------------------ pins as programs read them
	wire [1:0]  grp = ir[1:0];
	wire [7:0]  gpins = grp == G_UIO ? pins_in[7:0] : grp == G_UO ? pins_in[15:8]
	                  : grp == G_UI  ? pins_in[23:16] : 8'd0;

	// ------------------------------------------------------------------ stalls
	// exec: an instruction is in execute and the core runs. finish: it completes this cycle.
	// Not in the resume cycle: that cycle only refetches the instruction (found by formal/core.sby:
	// without !resume, the instruction completed in the resume cycle and again after the refetch)
	wire exec = valid_e && run && !ld2 && !resume;

	// DELAY N (field = N - 1): counts down from the field; finishes when the count reaches 0
	reg         d_active;
	reg  [15:0] d_cnt;
	wire [15:0] d_now   = d_active ? d_cnt : ir[15:0];
	wire        d_stall = o_delay && d_now != 16'd0;

	// WAIT: pins of group G & mask == pattern & mask, or (timeout) Rt periods of the RATE clock
	wire [7:0]  w_pat  = o_waiti ? ir[18:11] : ra[7:0];
	wire [7:0]  w_mask = o_waiti ? ir[10:3]  : rb[7:0];
	wire        w_to   = ir[2];
	reg         w_active;
	reg  [15:0] w_cnt, w_pre;
	wire        w_match   = (gpins & w_mask) == (w_pat & w_mask);
	wire [15:0] w_now     = w_active ? w_cnt : rc;
	wire        w_expired = w_to && w_now == 16'd0;
	wire        w_stall   = o_wt && !w_match && !w_expired;
	wire [15:0] w_left    = (w_match && w_now == 16'd0) ? 16'd1 : w_now;
	wire [15:0] rate_m1;
	wire [15:0] w_pre_now = w_active ? w_pre : 16'd0;

	// Serial unit
	wire        s_stall, s_busy;
	wire [15:0] s_rx;

	wire mb_stall = (o_send && mbox_send_stall) || (o_recv && mbox_recv_stall);
	wire ld1      = o_load;                      // first cycle of a LOAD: issue the read, hold
	wire stalled  = d_stall || w_stall || s_stall || mb_stall || ld1;
	wire finish   = exec && !stalled;            // the instruction completes this cycle
	wire first    = exec && !ss_done;            // first cycle of the instruction in execute

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			d_active <= 1'b0; d_cnt <= 16'd0;
			w_active <= 1'b0; w_cnt <= 16'd0; w_pre <= 16'd0;
		end else if (restart) begin
			d_active <= 1'b0;
			w_active <= 1'b0;
		end else if (exec) begin
			if (o_delay && d_stall) begin d_active <= 1'b1; d_cnt <= d_now - 16'd1; end
			else d_active <= 1'b0;
			if (w_stall && w_to) begin
				w_active <= 1'b1;
				if (w_pre_now == rate_m1) begin w_pre <= 16'd0; w_cnt <= w_now - 16'd1; end
				else begin w_pre <= w_pre_now + 16'd1; w_cnt <= w_now; end
			end else w_active <= 1'b0;
		end
	end

	// ------------------------------------------------------------------ LOAD (first cycle) and its address
	wire        finish_ld1 = exec && o_load;              // LOAD's first cycle: the read is issued
	wire [10:0] ld_addr    = {1'b0, ir[14:5]} + ra[10:0];   // base 0-1023 + index, mod the memory size

	// ------------------------------------------------------------------ control flow
	wire        take   = o_jmp || o_call || (o_bform && cond);
	wire [8:0]  pc_inc = pc_e + 9'd1;
	wire [8:0]  target = o_ret ? ret0 : take ? ir[8:0] : pc_inc;
	wire        redirect = finish && o_ctl;
	wire [8:0]  resume_addr = valid_e ? pc_e : fa;
	wire        advance = run && !resume && (ld2 || !valid_e || (finish && !o_ctl));

	assign fetch_addr = restart  ? 9'd0
	                  : resume   ? resume_addr
	                  : redirect ? target
	                  : advance  ? (dv ? fa + 9'd1 : fa)
	                  :            fa;

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			fa <= 9'd0; dv <= 1'b0; ir <= 32'd0; valid_e <= 1'b0; pc_e <= 9'd0;
			halted_q <= 1'b1; ld2 <= 1'b0; ld_rd <= 4'd0; ld_w <= 1'b0; ld_hi <= 1'b0; ss_done <= 1'b0;
			ret0 <= 9'd0; ret1 <= 9'd0; ret2 <= 9'd0; ret3 <= 9'd0; depth <= 3'd0;
		end else begin
			halted_q <= halted;
			// A LOAD's second cycle runs even if the core is halted or restarted meanwhile
			ld2 <= finish_ld1;
			if (finish_ld1) begin ld_rd <= f_rd; ld_w <= ir[3]; ld_hi <= ld_addr[0]; end
			if (restart) begin
				fa <= 9'd0; dv <= 1'b1; pc_e <= 9'd0; valid_e <= 1'b0; ss_done <= 1'b0;
				ret0 <= 9'd0; ret1 <= 9'd0; ret2 <= 9'd0; ret3 <= 9'd0; depth <= 3'd0;
			end else if (resume) begin
				fa <= resume_addr; dv <= 1'b1; valid_e <= 1'b0; ss_done <= 1'b0;
			end else if (!run) begin
				// Halted in a LOAD's second cycle: the LOAD is done, so a resume must not repeat it.
				// fa already holds the next address (dv = 1), which is where resume_addr then points.
				if (ld2) valid_e <= 1'b0;
			end else begin
				if (first && stalled) ss_done <= 1'b1;
				if (redirect) begin
					fa <= target; dv <= 1'b1; valid_e <= 1'b0; ss_done <= 1'b0;
					if (o_call) begin
						ret3 <= ret2; ret2 <= ret1; ret1 <= ret0; ret0 <= pc_inc;
						if (depth != 3'd4) depth <= depth + 3'd1;
					end else if (o_ret) begin
						ret0 <= ret1; ret1 <= ret2; ret2 <= ret3; ret3 <= 9'd0;
						if (depth != 3'd0) depth <= depth - 3'd1;
					end
				end else if (advance) begin
					ir <= instr; pc_e <= fa; valid_e <= dv; fa <= dv ? fa + 9'd1 : fa; dv <= 1'b1;
					ss_done <= 1'b0;
				end
			end
		end
	end
	assign stack_depth = depth;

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
	assign mbox_send_req  = exec && o_send;
	assign mbox_recv_req  = exec && o_recv;
	assign mbox_core_sel  = o_send ? ir[21:19] : ir[17:15];
	assign mbox_send_data = ra;

	// ------------------------------------------------------------------ serial unit
	serial_unit u_serial (
		.clk(clk), .rst_n(rst_n), .restart(restart), .run(exec),
		.is_rate(finish && (o_rate || o_ratei)), .rate_val(o_ratei ? ir[15:0] : ra),
		.is_out_s(o_out_s), .is_in_s(o_in_s),
		.data_pin(ir[18:14]), .clk_pin(ir[13:9]), .bit_count(ir[8:5]), .flags(ir[3:0]),
		.tx_data(rc), .pins(pins_in),
		.stall(s_stall), .busy(s_busy), .rate_m1_o(rate_m1), .rx_data(s_rx),
		.alt_sel(alt_sel), .alt_out(alt_out)
	);

	// ------------------------------------------------------------------ register write
	reg        wr_en;
	reg [3:0]  wr_a;
	reg [15:0] wr_d;
	always @(*) begin
		wr_en = 1'b0; wr_a = f_rd; wr_d = alu_y;
		if (ld2) begin
			wr_en = 1'b1; wr_a = ld_rd; wr_d = ld_val;
		end else if (finish_ld1 && ir[4]) begin                   // LOAD +: Ra += 1 or 2 now
			wr_en = 1'b1; wr_a = f_ra; wr_d = ra + (ir[3] ? 16'd2 : 16'd1);
		end else if (finish) begin
			if (o_ldi)                begin wr_en = 1'b1; wr_d = ir[15:0]; end
			else if (o_mov)           begin wr_en = 1'b1; wr_d = ra; end
			else if (o_alu || o_alui) wr_en = alu_wr;
			else if (o_djnz)          begin wr_en = 1'b1; wr_a = b_ra; wr_d = dec; end
			else if (o_store && ir[4]) begin wr_en = 1'b1; wr_a = f_ra; wr_d = ra + (ir[3] ? 16'd2 : 16'd1); end
			else if (o_in_p || o_in_pi) begin wr_en = 1'b1; wr_d = {8'd0, gpins & (o_in_pi ? ir[14:7] : ra[7:0])}; end
			else if (o_in_s)          begin wr_en = 1'b1; wr_d = s_rx; end
			else if (o_wt && w_to)    begin wr_en = 1'b1; wr_d = w_left; end
			else if (o_recv)          begin wr_en = mbox_recv_wr; wr_d = mbox_recv_data; end
			else if (o_mbox)          begin wr_en = 1'b1; wr_d = {8'd0, ir[0] ? mbox_out_map : mbox_in_map}; end
			else if (o_pinown)        begin wr_en = 1'b1; wr_d = {8'd0, own_held}; end
		end
	end
	// Registers reset to 0 with the chip (not on RESTART, which keeps them, as v2)
	integer ri;
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			for (ri = 0; ri < 16; ri = ri + 1) rf[ri] <= 16'd0;
		end else if (wr_en && wr_a != 4'd0) rf[wr_a] <= wr_d;
	end

`ifdef FORMAL
	assign f_ir      = ir;
	assign f_exec    = exec;
	assign f_retire  = finish || finish_ld1;
	assign f_take    = take;
	assign f_advance = advance;
`endif

	assign status0 = {halted, exec && stalled, ld2, d_stall && exec, w_stall && exec, s_busy,
	                  exec && o_send && mbox_send_stall, exec && o_recv && mbox_recv_stall};
endmodule
