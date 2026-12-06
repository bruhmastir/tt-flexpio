`default_nettype none

module pio_core #(
	parameter ADDR_W     = 8,
	parameter START_ADDR = 0,
	parameter START_PAGE = 0    // step 11: memory address = {page, ADDR_W-bit address}
) (
	input  wire              clk,
	input  wire              rst_n,
	input  wire              halt,
	input  wire              halt_fall,
	input  wire              resume,
	input  wire [15:0]       instr,
	input  wire [7:0]        uio_pins,
	input  wire [7:0]        ui_in_pins,

	// Fetching (pc_f: the address the memory reads at the next edge, combinational)
	output wire [ADDR_W:0]   pc_f,        // {page, address}
	output wire              imem_ren,

	// Storing
	output wire              imem_we,
	output wire [ADDR_W:0]   imem_waddr,  // {data page, Raddr}
	output wire [15:0]       imem_wdata,

	// Pin requests
	output wire              pin_update,
	output wire [7:0]        pin_mask,
	output wire [7:0]        pin_value,
	output wire [1:0]        pin_mode,
	output wire [7:0]        alt_oe,
	output wire [7:0]        alt_sel,
	output wire [7:0]        alt_out,
	output wire              set_owner,
	output wire [7:0]        owner_mask,
	output wire [7:0]        owner_vals,

	// Mailboxes (mailbox.v, shared by all cores in project.v)
	output wire              mbox_send_req,   // SEND in execute
	output wire              mbox_recv_req,   // RECV in execute
	output wire [2:0]        mbox_core_sel,   // the other core it names
	output wire [7:0]        mbox_send_data,
	input  wire              mbox_send_stall, // queue full: SEND waits
	input  wire              mbox_recv_stall, // queue empty: RECV waits
	input  wire              mbox_recv_wr,    // 0: invalid core number, RECV writes nothing
	input  wire [7:0]        mbox_recv_data,
	input  wire [7:0]        mbox_in_map,     // MBOX Rd, IN
	input  wire [7:0]        mbox_out_map,    // MBOX Rd, OUT

	// Debug view
	output wire [ADDR_W-1:0] pc_e,
	output wire              page_e,      // status: code page of pc_e
	output reg               dpage,       // status: data page (STORE)
	input  wire [2:0]        dbg_reg,
	output wire [7:0]        dbg_reg_data,
	output wire              delay_stall,
	output wire              wait_stall,
	output wire              send_stall,      // status: stalled on SEND
	output wire              recv_stall,      // status: stalled on RECV
	output wire              busy,
	output wire [2:0]        stack_depth
`ifdef FORMAL
	,
	output wire [15:0]       f_instr,     // formal only (formal/core_fv.sv): instruction register,
	output wire              f_exec,      // a real instruction in execute, it is waiting,
	output wire              f_waiting,   // JMPA/JMPB taken, jump target, instruction register loads
	output wire              f_take,
	output wire [ADDR_W-1:0] f_jmp_addr,
	output wire              f_ir_load
`endif
);

	// =========================================================================
	// Decoder Outputs
	// =========================================================================
	// Register file control
	wire        wr_en;           // Write enable for destination register
	wire [2:0]  wr_addr;         // Write register address
	wire [2:0]  rd_addr1;        // Read register 1 address ([7:5])
	wire [2:0]  rd_addr2;        // Read register 2 address ([4:2])
	wire [2:0]  rd_addr3;        // Read register 3 address ([10:8])
	wire [1:0]  wr_data_src_sel; // Write data source selector
	wire [7:0]  immediate;       // Immediate field [7:0]

	// ALU & datapath
	wire [2:0]  alu_op;          // ALU operation select

	// Program counter & control flow
	wire        jmp_en;          // Unconditional jump (JMP)
	wire        call_en;         // CALL: push return address, then jump
	wire        con_jmp_en;      // Conditional jump (JMPA or JMPB)
	wire        ret_en;          // Return from call
	wire [7:0]  target_addr;     // JMP / CALL target address ([7:0])
	wire        target_src;      // 0 = target_addr from instruction, 1 = rd_data3
	wire        jmp_a;           // JMPA: single-register test
	wire        jmp_b;           // JMPB: two-register compare
	wire [1:0]  jump_cond;       // Condition bits [1:0]
	wire [2:0]  bit_index;       // JMPA bit-test index ([4:2])

	// Pin I/O, Wait, Delay, Store & Ownership
	wire        is_wait;         // WAIT instruction
	wire        is_delay;        // DELAY instruction
	wire [10:0] delay_count;     // DELAY cycle count ([10:0], up to 2047)
	wire        is_rate;         // RATE: load serial bit period from {rd_data1, rd_data2}
	wire        is_out;          // Any OUT instruction (OUT_I, OUT_S, OUT_P)
	wire        is_out_i;        // OUT_I: value from out_val, mask from immediate
	wire        is_out_s;        // OUT_S: serial output
	wire [1:0]  out_mode;        // OUT_P / OUT_I mode for unselected pins ([10:9])
	wire        out_val;         // OUT_I: value driven on selected pins ([8])
	wire        is_in;           // Any IN instruction (IN_P, IN_S)
	wire        is_in_s;         // IN_S: serial input
	wire [2:0]  target_pin;      // IN_S / OUT_S target pin ([7:5])
	wire [2:0]  bit_count;       // IN_S / OUT_S bit count ([4:2])
	wire        valid_e;         // 0 = bubble, 1 = normal
	wire        store_we;        // Enable write for store instructions
	wire        is_send;         // SEND n, Rs
	wire        is_recv;         // RECV Rd, n
	wire        is_mbox;         // MBOX Rd, IN/OUT
	wire [2:0]  mbox_core;       // core number field
	wire        mbox_out;        // MBOX: 1 = OUT bitmap
	wire        is_page;         // PAGE
	wire        page_data;       // PAGE: 1 = data page
	wire        page_val;        // PAGE: value
	wire        is_load;         // LOAD Rd, Ra, L|H
	wire        load_hi;         // LOAD: high byte
	wire        wait_to;         // WAIT: with timeout (Rt periods of RATE)
	wire [7:0]  wait_left;       // WAIT with timeout: periods left (0 = timed out)
	wire [15:0] rate_m1;         // serial bit period N - 1 (the timeout's period)

	// =========================================================================
	// Internal Datapath & Status Wires
	// =========================================================================
	wire [7:0]  rd_data1;
	wire [7:0]  rd_data2;
	wire [7:0]  rd_data3;
	wire [7:0]  alu_result;
	wire        cond_take;
	wire        stall;
	wire        serial_stall;
	wire [7:0]  rx_data;
	wire [1:0]  serial_flags;

	// =========================================================================
	// Execution Gating & Datapath Muxes
	// =========================================================================
	// Instruction register: the memory output is registered here, so the slow SRAM output only
	// has to reach these flops, not the decoder, jump unit and next-address logic
	// (program_counter.v explains the pipeline)
	wire        ir_load;
	reg  [15:0] instr_q;
	always @(posedge clk) begin
		if (ir_load) instr_q <= instr;
	end

	// Bubble: every control flag reads 0 (registered flags are gated below), so nothing has a side effect
	wire        exec_valid = valid_e && !halt_fall && !halt;

	wire        pc_restart = halt_fall && !resume;
	wire        pc_resume  = halt_fall && resume;

	wire [15:0] rate_val   = {rd_data1, rd_data2};
	wire [7:0]  tx_data    = rd_data3;
	wire [7:0]  mbox_map   = mbox_out ? mbox_out_map : mbox_in_map;
	// "I/O unit" write source; LOAD Ra+ writes Ra + 1 to Ra as it executes (decoder: wr_addr)
	wire [7:0]  in_data    = is_load ? rd_data1 + 8'd1
	                       : is_wait ? wait_left
	                       : is_recv ? mbox_recv_data
	                       : is_mbox ? mbox_map
	                       : is_in_s ? rx_data : (uio_pins & rd_data1);

	reg [7:0] wr_data;
	always @(*) begin
		case (wr_data_src_sel)
			2'b00:   wr_data = immediate;
			2'b01:   wr_data = in_data;      // IN_P: masked pins
			2'b10:   wr_data = rd_data1;     // MOV: origin reg [7:5]
			default: wr_data = alu_result;   // 2'b11: ALU
		endcase
	end

	wire [ADDR_W-1:0] jmp_addr   = target_src ? rd_data3[ADDR_W-1:0] : target_addr[ADDR_W-1:0];
	// Mailbox stalls come from the mailbox's registered counts (no path from the other core)
	wire              mbox_stall = mbox_send_stall || mbox_recv_stall;
	wire              waiting    = stall || serial_stall || mbox_stall || halt;
	// A stalled RECV or WAIT must not write yet; a RECV naming an invalid core never writes
	wire              wr_en_exec = wr_en && !halt && !stall && !serial_stall && !mbox_stall && !(is_recv && !mbox_recv_wr);

	// Mailbox requests (flags are already 0 in a bubble or while halted)
	assign mbox_send_req  = is_send;
	assign mbox_recv_req  = is_recv;
	assign mbox_core_sel  = mbox_core;
	assign mbox_send_data = rd_data1;          // SEND n, Rs: Rs in [7:5]
	assign send_stall     = mbox_send_stall;
	assign recv_stall     = mbox_recv_stall;

	// IMEM Fetch & Store Outputs
	// imem_ren: from the program counter (halt: the top level gives the port to the loader)
	assign imem_we    = store_we && !halt;
	assign imem_waddr = {dpage, rd_data3[ADDR_W-1:0]}; // STORE address in the data page

	// Data page: PAGE DATA, n sets it (flags are 0 in a bubble or while halted); restart -> START_PAGE
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n)                       dpage <= START_PAGE[0];
		else if (pc_restart)              dpage <= START_PAGE[0];
		else if (is_page && page_data)    dpage <= page_val;
	end
	assign imem_wdata = {rd_data1, rd_data2}; // Verify data registers for STORE

	// LOAD Rd, Ra, L|H (3 cycles, like STORE). Cycle 1 (execute): the memory reads {dpage, Ra}
	// instead of the next instruction (program_counter.v). Cycle 2: the word is on the memory
	// output; the chosen byte goes into ld_q (a flop, so the slow SRAM output only reaches it)
	// while the memory reads pc_e + 1. Cycle 3: ld_q is written to Rd (no instruction executes
	// in this bubble, so the write port is free) and the instruction register loads pc_e + 1.
	// The two steps run even if HALT rises meanwhile: the word was read before the halt.
	reg       ld_s2, ld_s3, ld_hi_q;
	reg [2:0] ld_rd;
	reg [7:0] ld_q;
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			ld_s2 <= 1'b0;
			ld_s3 <= 1'b0;
		end else begin
			ld_s2 <= is_load && !pc_restart;
			ld_s3 <= ld_s2 && !pc_restart;
		end
	end
	always @(posedge clk) begin
		if (is_load) begin
			ld_rd   <= instr_q[10:8];   // Rd (wr_addr is Ra here: LOAD Ra+ increments it now)
			ld_hi_q <= load_hi;
		end
		if (ld_s2) ld_q <= ld_hi_q ? instr[15:8] : instr[7:0];
	end
	wire [ADDR_W:0] load_addr = {dpage, rd_data1[ADDR_W-1:0]};   // LOAD: Ra in [7:5]

	// Pin & Ownership Request Outputs
	assign pin_update = is_out && !is_out_s && !halt;
	assign pin_mask   = is_out_i ? immediate    : rd_data2;
	assign pin_value  = is_out_i ? {8{out_val}} : rd_data1;
	assign pin_mode   = out_mode;

	assign owner_mask = rd_data1;
	assign owner_vals = rd_data2;

	// =========================================================================
	// Module Instantiations
	// =========================================================================
	// Stage 2 decode: the decoder runs on the memory output and its control flags are registered
	// with the instruction register; execute sees them straight from flops. The field outputs
	// (register numbers, immediates, targets) are plain bit slices, so they still come from the
	// instruction register through the second decoder instance below (its flag outputs are unused).
	wire wr_en_d;
	wire [1:0] wr_data_src_sel_d;
	wire [2:0] alu_op_d;
	wire jmp_en_d;
	wire call_en_d;
	wire con_jmp_en_d;
	wire ret_en_d;
	wire target_src_d;
	wire jmp_a_d;
	wire jmp_b_d;
	wire store_en_d;
	wire set_owner_d;
	wire is_wait_d;
	wire is_delay_d;
	wire is_rate_d;
	wire is_out_d;
	wire is_out_i_d;
	wire is_out_s_d;
	wire is_in_d;
	wire is_in_s_d;
	wire is_send_d;
	wire is_recv_d;
	wire is_mbox_d;
	wire is_page_d;
	wire is_load_d;
	reg  [27:0] ctl_q;
	always @(posedge clk) begin
		if (ir_load) ctl_q <= {wr_en_d, wr_data_src_sel_d, alu_op_d, jmp_en_d, call_en_d, con_jmp_en_d, ret_en_d, target_src_d, jmp_a_d, jmp_b_d, store_en_d, set_owner_d, is_wait_d, is_delay_d, is_rate_d, is_out_d, is_out_i_d, is_out_s_d, is_in_d, is_in_s_d, is_send_d, is_recv_d, is_mbox_d, is_page_d, is_load_d};
	end
	// Bubble: every flag reads 0, as the decoder gives for a NOP
	assign {wr_en, wr_data_src_sel, alu_op, jmp_en, call_en, con_jmp_en, ret_en, target_src, jmp_a, jmp_b, store_we, set_owner, is_wait, is_delay, is_rate, is_out, is_out_i, is_out_s, is_in, is_in_s, is_send, is_recv, is_mbox, is_page, is_load} = exec_valid ? ctl_q : 28'd0;

	instruction_decoder u_dec_s2 (
		.instr           (instr),
		.wr_en           (wr_en_d),
		.wr_data_src_sel (wr_data_src_sel_d),
		.alu_op          (alu_op_d),
		.jmp_en          (jmp_en_d),
		.call_en         (call_en_d),
		.con_jmp_en      (con_jmp_en_d),
		.ret_en          (ret_en_d),
		.target_src      (target_src_d),
		.jmp_a           (jmp_a_d),
		.jmp_b           (jmp_b_d),
		.store_en        (store_en_d),
		.set_owner       (set_owner_d),
		.is_wait         (is_wait_d),
		.is_delay        (is_delay_d),
		.is_rate         (is_rate_d),
		.is_out          (is_out_d),
		.is_out_i        (is_out_i_d),
		.is_out_s        (is_out_s_d),
		.is_in           (is_in_d),
		.is_in_s         (is_in_s_d),
		.is_send         (is_send_d),
		.is_recv         (is_recv_d),
		.is_mbox         (is_mbox_d),
		.mbox_core       (),
		.mbox_out        (),
		.is_page         (is_page_d),
		.is_load         (is_load_d),
		.load_hi         (),
		.wait_to         (),
		.page_data       (),
		.page_val        (),
		.wr_addr         (),
		.rd_addr1        (),
		.rd_addr2        (),
		.rd_addr3        (),
		.immediate       (),
		.target_addr     (),
		.jump_cond       (),
		.bit_index       (),
		.delay_count     (),
		.out_mode        (),
		.out_val         (),
		.target_pin      (),
		.bit_count       (),
		.serial_flags    ()
	);

	instruction_decoder u_i_dec (
		.instr           (instr_q),   // fields only: not gated, every use is guarded by a flag above
		.wr_en           (),
		.wr_addr         (wr_addr),
		.rd_addr1        (rd_addr1),
		.rd_addr2        (rd_addr2),
		.rd_addr3        (rd_addr3),
		.wr_data_src_sel (),
		.immediate       (immediate),
		.alu_op          (),
		.jmp_en          (),
		.call_en         (),
		.con_jmp_en      (),
		.ret_en          (),
		.target_addr     (target_addr),
		.target_src      (),
		.jmp_a           (),
		.jmp_b           (),
		.jump_cond       (jump_cond),
		.bit_index       (bit_index),
		.is_wait         (),
		.is_delay        (),
		.delay_count     (delay_count),
		.is_rate         (),
		.is_out          (),
		.is_out_i        (),
		.is_out_s        (),
		.out_mode        (out_mode),
		.out_val         (out_val),
		.is_in           (),
		.is_in_s         (),
		.target_pin      (target_pin),
		.bit_count       (bit_count),
		.serial_flags    (serial_flags),
		.store_en        (),
		.set_owner       (),
		.is_send         (),
		.is_recv         (),
		.is_mbox         (),
		.mbox_core       (mbox_core),
		.mbox_out        (mbox_out),
		.is_page         (),
		.is_load         (),
		.load_hi         (load_hi),
		.wait_to         (wait_to),
		.page_data       (page_data),
		.page_val        (page_val)
	);

	alu u_alu (
		.alu_op (alu_op),
		.sub    (instr_q[1:0]),
		.a      (rd_data1),
		.b      (rd_data2),
		.result (alu_result)
	);

	register_file u_reg_file (
		.clk         (clk),
		.rst_n       (rst_n),
		.wr_en       (wr_en_exec || ld_s3),
		.wr_addr     (ld_s3 ? ld_rd : wr_addr),
		.wr_data     (ld_s3 ? ld_q  : wr_data),
		.rd_addr1    (rd_addr1),
		.rd_addr2    (rd_addr2),
		.rd_addr3    (rd_addr3),
		.rd_data1    (rd_data1),
		.rd_data2    (rd_data2),
		.rd_data3    (rd_data3),
		.rd_addr_dbg (dbg_reg),
		.rd_data_dbg (dbg_reg_data)
	);

	jump_unit u_jump_unit (
		.jmp_a     (jmp_a),
		.jmp_b     (jmp_b),
		.cond      (jump_cond),
		.bit_index (bit_index),
		.a         (rd_data1),
		.b         (rd_data2),
		.take      (cond_take)
	);

	program_counter #(
		.ADDR_W     (ADDR_W),
		.START_ADDR (START_ADDR),
		.START_PAGE (START_PAGE)
	) u_pc (
		.clk         (clk),
		.rst_n       (rst_n),
		.waiting     (waiting),
		.jmp_a       (jmp_a),
		.jmp_b       (jmp_b),
		.jmp_en      (jmp_en),
		.call_en     (call_en),
		.ret_en      (ret_en),
		.cond_take   (cond_take),
		.jmp_addr    (jmp_addr),
		.pc_e        (pc_e),
		.fetch_addr  (pc_f[ADDR_W-1:0]),
		.fetch_page  (pc_f[ADDR_W]),
		.page_e      (page_e),
		.page_set    (is_page && !page_data),
		.page_val    (page_val),
		.fetch_en    (imem_ren),
		.ir_load     (ir_load),
		.stack_depth (stack_depth),
		.clk_counter (), // Unused
		.restart     (pc_restart),
		.resume      (pc_resume),
		.valid_e     (valid_e),
		.is_store    (store_we),
		.is_load     (is_load),
		.load_addr   (load_addr)
	);

	stall_unit u_stall (
		.clk         (clk),
		.rst_n       (rst_n),
		.halt        (halt),
		.is_delay    (is_delay),
		.is_wait     (is_wait),
		.delay_count (delay_count),
		.pins        (uio_pins),
		.pattern     (rd_data1),
		.mask        (rd_data2),
		.restart     (pc_restart),
		.timeout     (wait_to),
		.rt          (rd_data3),
		.rate_m1     (rate_m1),
		.wait_left   (wait_left),
		.stall       (stall),
		.delay_stall (delay_stall),
		.wait_stall  (wait_stall),
		.valid_e     (exec_valid)
	);

	serial_unit u_serial_unit (
		.clk        (clk),
		.rst_n      (rst_n),
		.restart    (pc_restart),
		.halt       (halt),
		.is_rate    (is_rate),
		.rate_val   (rate_val),
		.is_out_s   (is_out_s),
		.is_in_s    (is_in_s),
		.target_pin (target_pin),
		.bit_count  (bit_count),
		.flags      (serial_flags),
		.tx_data    (tx_data),
		.pins       (uio_pins),
		.stall      (serial_stall),
		.busy       (busy),
		.rate_m1_o  (rate_m1),
		.rx_data    (rx_data),
		.alt_sel    (alt_sel),
		.alt_out    (alt_out),
		.alt_oe     (alt_oe)
	);

`ifdef FORMAL
	assign f_instr    = instr_q;
	assign f_exec     = exec_valid;
	assign f_waiting  = waiting;
	assign f_take     = cond_take;
	assign f_jmp_addr = jmp_addr;
	assign f_ir_load  = ir_load;
`endif

	// Silence unused signal lint warnings
	wire _unused = &{ui_in_pins, con_jmp_en, is_in, 1'b0};

endmodule
