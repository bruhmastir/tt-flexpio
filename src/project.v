/*
 * Copyright (c) 2024 Your Name
 * SPDX-License-Identifier: Apache-2.0
 */

`default_nettype none

module tt_um_bruhmastir_flexpio (
		input  wire [7:0] ui_in,    // Dedicated inputs
		output wire [7:0] uo_out,   // Dedicated outputs
		input  wire [7:0] uio_in,   // IOs: Input path
		output wire [7:0] uio_out,  // IOs: Output path
		output wire [7:0] uio_oe,   // IOs: Enable path (active high: 0=input, 1=output)
		input  wire       ena,      // always 1 when the design is powered, so you can ignore it
		input  wire       clk,      // clock
		input  wire       rst_n     // reset_n - low to reset
);
	`include "flexpio_isa.vh"

	// Set up the size of IMem to pass to the rest of the project
	localparam ADDR_W = 8;


	// ============================================================================================================
	// Wires for instantiating components
	// ============================================================================================================

	// ------------------------------------------------------------------------------------------------------------
	// Wires from decoder outputs
	// ------------------------------------------------------------------------------------------------------------

	// Control outputs to Register File
	wire        wr_en;           // Write enable for destination register
	wire [2:0]  wr_addr;         // Write register address
	wire [2:0]  rd_addr1;        // Read register 1 address  ([7:5])
	wire [2:0]  rd_addr2;        // Read register 2 address  ([4:2])
	wire [2:0]  rd_addr3;        // Read register 3 address  ([10:8]): JMPA/JMPB target reg, OUT_S data reg
	// Not directly to Register File but relates to register file
	wire [1:0]  wr_data_src_sel; // Selector for the write data source (immediate, I/O unit, another register, ALU)

	// Immediate field [7:0]: LDI value, and OUT_I pin mask
	wire [7:0]  immediate;
	
	// Control outputs to ALU & Datapath
	wire [2:0]  alu_op;          // ALU operation select (only meaningful for ALU ops, all 10XXX)
	
	// Control outputs to Program Counter & Control Flow
	wire        jmp_en;            // Unconditional jump (JMP)
	wire        call_en;           // CALL: push return address, then jump
	wire        con_jmp_en;        // Conditional jump (JMPA or JMPB)
	wire        ret_en;            // Return from call
	wire [7:0]  target_addr;       // JMP / CALL target address ([7:0]); top level slices to ADDR_W
	wire        target_src;        // 0 = target_addr from instruction, 1 = from register (rd_data3)
	wire        jmp_a;             // JMPA: single-register test
	wire        jmp_b;             // JMPB: two-register compare
	wire [1:0]  jump_cond;         // Condition bits [1:0]
	wire [2:0]  bit_index;         // JMPA bit-test index ([4:2])
	
	// Control outputs to Pin I/O / Wait / Delay Logic
	wire        is_wait;        // WAIT instruction
	wire        is_delay;       // DELAY instruction
	wire [10:0] delay_count;    // DELAY cycle count ([10:0], up to 2047)
	wire        is_rate;        // RATE: load serial bit period from {rd_data1, rd_data2}
	wire        is_out;         // Any OUT instruction (OUT_I, OUT_S, OUT_P)
	wire        is_out_i;       // OUT_I: value comes from out_val, mask from immediate
	wire        is_out_s;       // OUT_S: serial output
	wire [1:0]  out_mode;       // OUT_P / OUT_I: what happens to pins NOT selected by the mask ([10:9])
	wire        out_val;        // OUT_I: value driven on selected pins ([8])
	wire        is_in;          // Any IN instruction (IN_P, IN_S)
	wire        is_in_s;        // IN_S: serial input (I/O unit shifts instead of sampling in parallel)
	wire [2:0]  target_pin;     // IN_S / OUT_S target pin ([7:5])
	wire [2:0]  bit_count;      // IN_S / OUT_S bit count ([4:2])
	wire		valid_e;		// 0 = bubble, 1 = normal
	wire    	store_we;		// Enable write for store instructions
	wire   		set_owner;		// Enable changing the owner register by PINOWN

	// ------------------------------------------------------------------------------------------------------------
	// Wires from the instruction memory
	// ------------------------------------------------------------------------------------------------------------
	wire [15:0] instr; // 16-bit instruction from IMEM

	// ------------------------------------------------------------------------------------------------------------
	// Wires from the register file
	// ------------------------------------------------------------------------------------------------------------
	wire [7:0] rd_data1; // Data read from register file, port 1
	wire [7:0] rd_data2; // Data read from register file, port 2
	wire [7:0] rd_data3; // Data read from register file, port 3

	// ------------------------------------------------------------------------------------------------------------
	// Wires from the ALU
	// ------------------------------------------------------------------------------------------------------------
	wire [7:0] alu_result; // Result from ALU

	// ------------------------------------------------------------------------------------------------------------
	// Wires from the jump unit
	// ------------------------------------------------------------------------------------------------------------
	wire cond_take; // 1 = conditional jump taken

	// ------------------------------------------------------------------------------------------------------------
	// Wires from the program counter
	// ------------------------------------------------------------------------------------------------------------
	wire [ADDR_W-1:0] pc_f, pc_e;          // Current instruction address

	// ------------------------------------------------------------------------------------------------------------
	// Wire from the stall unit
	// ------------------------------------------------------------------------------------------------------------
	wire stall, delay_stall, wait_stall, serial_stall;

	


	// ============================================================================================================
	// ============================================================================================================
	// Helper wires and logic
	// ============================================================================================================
	// ============================================================================================================

	// Bubble: the decoder sees 16'h0000 (opcode 00000 = NOP), so nothing has a side effect
	wire exec_valid = valid_e && !halt_fall && !halt;
	wire [15:0] instr_exec = exec_valid ? instr : 16'h0000;

	// ------------------------------------------------------------------------------------------------------------
	// Input synchronization: the uio_in and ui_in pins are asynchronous to clk,
	// so we need to synchronize them before using them in the core.
	// ------------------------------------------------------------------------------------------------------------
	
	// Synchronizer and edge-detection registers
	reg [7:0] uio_sync1, uio_sync2;
	reg [7:0] ui_in_sync1, ui_in_sync2, ui_in_prev;

	// Synchronize inputs to clk domain and capture previous state for edge detection
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			uio_sync1   <= 8'd0;
			uio_sync2   <= 8'd0;
			ui_in_sync1 <= 8'd0;
			ui_in_sync2 <= 8'd0;
			ui_in_prev  <= 8'd0;
		end else begin
			uio_sync1   <= uio_in;
			uio_sync2   <= uio_sync1;

			ui_in_sync1 <= ui_in;
			ui_in_sync2 <= ui_in_sync1;
			ui_in_prev  <= ui_in_sync2;
		end
	end

	// Individual control signals and safe edge detectors, mainly used by the loader module
	wire halt_pin    =  ui_in_sync2[7];
	wire halt_rise   =  ui_in_sync2[7] & ~ui_in_prev[7]; // Rising edge
	wire halt_fall   = ~ui_in_sync2[7] &  ui_in_prev[7]; // Falling edge

	// Starting the core safely
	reg started;

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			started <= 1'b0;
		end else if (halt_fall) begin
			started <= 1'b1; // Start the core after the host has released HALT once
		end
	end

	// Dedicated HALT replica flop for imem_raddr mux (reduces fanout/buffer chain)
	wire halt_next = ui_in_sync1[7] || (!started && !halt_fall);

	(* keep = "true" *) reg halt_imem_q;

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			halt_imem_q <= 1'b1; // Matches reset state: halt_pin || !started (since !0 == 1)
		end else begin
			halt_imem_q <= halt_next;
		end
	end


	wire halt 		 =  halt_pin || !started;

	wire strobe      =  ui_in_sync2[6];
	wire strobe_edge =  ui_in_sync2[6] ^  ui_in_prev[6]; // Both edges (safe)

	wire resume      =  ui_in_sync2[5];
	wire pc_restart  =  halt_fall && !resume;
	wire pc_resume	 =  halt_fall && resume;

	wire [2:0] stack_depth;

	wire load        = ui_in_sync2[4];
	wire load_rise   =  ui_in_sync2[4] & ~ui_in_prev[4]; // Rising edge
	wire load_fall   = ~ui_in_sync2[4] &  ui_in_prev[4]; // Falling edge

	wire [1:0] dbg_sel = ui_in_sync2[4:3];
	wire [2:0] dbg_reg = ui_in_sync2[2:0];

	// lOader outputs
	wire load_we;
	wire [ADDR_W-1:0] load_raddr;
	wire [ADDR_W-1:0] load_waddr;
	wire [15:0] load_wdata;
	wire [7:0] readback_byte;


	// Its helpers
	wire pin_update = is_out && !is_out_s; // OUT_I or OUT_P instructions update the pin driver, OUT_S doesn't
	wire [7:0] out_mask = is_out_i ? immediate : rd_data2; // OUT_I: mask from immediate, OUT_P: mask from reg 2 [4:2]
	wire [7:0] out_value = is_out_i ? {8{out_val}} : rd_data1; // OUT_I: value from out_val, OUT_P: value from reg 1 [7:5]
	wire [7:0] pin_out;
	wire [7:0] pin_oe; // These are the outputs from the pin


	// Serial unit
	wire [7:0] rx_data, alt_sel, alt_out, alt_oe; // Alternate outputs from the serial unit
	wire [1:0] serial_flags; // Flags from the instruction decoder for the serial unit (bit order, clock enable)
	wire busy; // Serial unit busy flag
	wire [15:0] rate_val = {rd_data1, rd_data2}; // Serial unit rate value from registers 1 and 2
	wire [7:0] tx_data = rd_data3; // Serial unit transmit data from register read port 3


	wire [7:0] in_data = is_in_s ? rx_data : (uio_sync2 & rd_data1);
	
	reg [7:0] wr_data;
	always @(*) begin
		case (wr_data_src_sel)
			2'b00:   wr_data = immediate;
			2'b01:   wr_data = in_data;      // IN_P: masked pins (in_data)
			2'b10:   wr_data = rd_data1;     // MOV: origin reg [7:5]
			default: wr_data = alu_result;   // 2'b11: ALU
		endcase
	end

	wire [ADDR_W-1:0] jmp_addr = target_src ? rd_data3[ADDR_W-1:0] : target_addr[ADDR_W-1:0];

	// Helper for the stall unit
	wire waiting = stall || serial_stall || halt; // Stall the PC if waiting for a WAIT, DELAY, or HALT condition

	// Only write to the register file if not halted and no serial transfer in progress
	wire wr_en_exec   = wr_en && !halt && !serial_stall;
	wire pin_upd_exec = pin_update && !halt;   // Only update the pin driver if not halted

	// Instruction memory
	wire [ADDR_W-1:0] imem_raddr = halt_imem_q ? load_raddr : pc_f;

	wire imem_we = load_we | store_we;
	wire [ADDR_W-1:0] imem_waddr = store_we ? rd_data3[ADDR_W-1:0] : load_waddr;
	wire [15:0] imem_wdata = store_we ? {rd_data1, rd_data2} : load_wdata;

	`ifndef SYNTHESIS
	always @(posedge clk) if (rst_n && halt_imem_q !== halt) $display("ERROR fetch_halt mismatch at %t", $time);
	`endif


	// ------------------------------------------------------------------------------------------------------------
	// Debug views
	// ------------------------------------------------------------------------------------------------------------
	wire [7:0] dbg_reg_data;
	wire [7:0] core_status_view = {delay_stall, wait_stall, busy, stack_depth, 2'b00};

	// PC view: the full 8-bit PC of the instruction in execute (256 words). The stall flags are in the
	// status view. With a 7-bit PC (128 words) there is room for the stall flag in bit 7, as in v1.
	wire [7:0] dbg_pc_view;

	generate
		if (ADDR_W >= 8) begin : gen_pc_8bit
			assign dbg_pc_view = pc_e[7:0];
		end else begin : gen_pc_7bit
			assign dbg_pc_view = {stall, pc_e[6:0]};
		end
	endgenerate

	reg [7:0] dbg_view;
	always @(*) begin
		case (dbg_sel)
			2'b00:   dbg_view = dbg_pc_view;      // PC being executed
			2'b01:   dbg_view = dbg_reg_data;     // Register file data
			2'b10:   dbg_view = uio_sync2;        // Synchronized input pins as the core sees them
			default: dbg_view = core_status_view; // Core status view
		endcase
	end


	// ============================================================================================================
	// ============================================================================================================
	// Instantiating modules
	// ============================================================================================================
	// ============================================================================================================
	
	// Decoder instantiation
	instruction_decoder u_i_dec (
		// inputs
		.instr(instr_exec),
		// outputs
		.wr_en(wr_en),
		.wr_addr(wr_addr),
		.rd_addr1(rd_addr1),
		.rd_addr2(rd_addr2),
		.rd_addr3(rd_addr3),
		.wr_data_src_sel(wr_data_src_sel),
		.immediate(immediate),
		.alu_op(alu_op),
		.jmp_en(jmp_en),
		.call_en(call_en),
		.con_jmp_en(con_jmp_en),
		.ret_en(ret_en),
		.target_addr(target_addr),
		.target_src(target_src),
		.jmp_a(jmp_a),
		.jmp_b(jmp_b),
		.jump_cond(jump_cond),
		.bit_index(bit_index),
		.is_wait(is_wait),
		.is_delay(is_delay),
		.delay_count(delay_count),
		.is_rate(is_rate),
		.is_out(is_out),
		.is_out_i(is_out_i),
		.is_out_s(is_out_s),
		.out_mode(out_mode),
		.out_val(out_val),
		.is_in(is_in),
		.is_in_s(is_in_s),
		.target_pin(target_pin),
		.bit_count(bit_count),
		.serial_flags(serial_flags),
		.store_en(store_we),
		.set_owner(set_owner)
	);

	// ALU instantiation
	alu u_alu (
		.alu_op(alu_op),
		.a(rd_data1),
		.b(rd_data2),
		.result(alu_result)
	);

	// Register file instantiation
	register_file u_reg_file (
		.clk(clk),
		.rst_n(rst_n),
		.wr_en(wr_en_exec),
		.wr_addr(wr_addr),
		.wr_data(wr_data),
		.rd_addr1(rd_addr1),
		.rd_addr2(rd_addr2),
		.rd_addr3(rd_addr3),
		.rd_data1(rd_data1),
		.rd_data2(rd_data2),
		.rd_data3(rd_data3),
		.rd_addr_dbg(dbg_reg),
		.rd_data_dbg(dbg_reg_data)
	);

	// Jump unit instantiation
	jump_unit u_jump_unit (
		.jmp_a(jmp_a),
		.jmp_b(jmp_b),
		.cond(jump_cond),
		.bit_index(bit_index),
		.a(rd_data1),
		.b(rd_data2),
		.take(cond_take)
	);

	// Program counter instantiation
	program_counter #(
		.ADDR_W(ADDR_W)
	) u_pc (
		.clk(clk),
		.rst_n(rst_n),
		.waiting(waiting),
		.jmp_a(jmp_a),
		.jmp_b(jmp_b),
		.jmp_en(jmp_en),
		.call_en(call_en),
		.ret_en(ret_en),
		.cond_take(cond_take),
		.jmp_addr(jmp_addr),
		.pc_e(pc_e),
		.pc_f(pc_f),
		.stack_depth(stack_depth),
		.clk_counter(), // Not used in this top-level module
		.restart(pc_restart),
		.resume(pc_resume),
		.valid_e(valid_e),
		.is_store(store_we)
	);

	// Instruction memory instantiation
	imem #(
		.ADDR_W(ADDR_W)
	) u_instr_mem (
		.clk(clk),
		.waddr(imem_waddr),
		.wdata(imem_wdata),
		.we(imem_we),
		.raddr(imem_raddr),
		.ren(halt || !(stall || serial_stall)),
		.instr(instr)
	);

	// Pin driver instantiation
	pin_driver u_pin_driver (
		.clk(clk),
		.rst_n(rst_n),
		.set_owner(set_owner),
		.Rmask(rd_data1),
		.Rowner(rd_data2),
		.update0(pin_upd_exec),
		.mask0(out_mask),
		.value0(out_value),
		.mode0(out_mode),
		.update1(1'b0),
		.mask1(8'h00),
		.value1(8'h00),
		.mode1(2'b00),
		.alt_sel0(alt_sel),
		.alt_out0(alt_out),
		.alt_oe0(alt_oe),
		.alt_sel1(8'h00),
		.alt_out1(8'h00),
		.alt_oe1(8'h00),
		.pin_out(pin_out),
		.pin_oe(pin_oe)
	);

	loader #(.ADDR_W(ADDR_W)) u_loader (
		.clk(clk),
		.rst_n(rst_n),
		.halt(halt),
		.halt_rise(halt_rise),
		.load(load),
		.load_rise(load_rise),
		.load_fall(load_fall),
		.strobe_edge(strobe_edge),
		.data_in(uio_sync2),
		.instr(instr),
		.load_we(load_we),
		.load_waddr(load_waddr),
		.load_wdata(load_wdata),
		.load_raddr(load_raddr),
		.readback_byte(readback_byte)
	);

	stall_unit u_stall (
		.clk(clk),
		.rst_n(rst_n),
		.halt(halt),
		.is_delay(is_delay),
		.is_wait(is_wait),
		.delay_count(delay_count),
		.pins(uio_sync2),
		.pattern(rd_data1),
		.mask(rd_data2),
		.restart(pc_restart),
		.stall(stall),
		.delay_stall(delay_stall),
		.wait_stall(wait_stall),
		.valid_e(exec_valid)
	);

	serial_unit u_serial_unit (
		.clk(clk),
		.rst_n(rst_n),
		.restart(pc_restart),
		.halt(halt),
		.is_rate(is_rate),
		.rate_val(rate_val),
		.is_out_s(is_out_s),
		.is_in_s(is_in_s),
		.target_pin(target_pin),
		.bit_count(bit_count),
		.flags(serial_flags),
		.tx_data(tx_data),
		.pins(uio_sync2),
		.stall(serial_stall),
		.busy(busy),
		.rx_data(rx_data),
		.alt_sel(alt_sel),
		.alt_out(alt_out),
		.alt_oe(alt_oe)
	);





	// All output pins must be assigned. If not used, assign to 0.
	reg [7:0] uo_out_r;
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) uo_out_r <= 8'd0;
		else        uo_out_r <= halt ? readback_byte : dbg_view;
	end
	assign uo_out = uo_out_r;

	// UIO outputs as flip-flops to help with timing issues
	reg [7:0] uio_out_r, uio_oe_r;

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			uio_out_r <= 8'd0;
			uio_oe_r  <= 8'd0;
		end else begin
			uio_out_r <= pin_out;
			uio_oe_r <= halt ? 8'd0 : pin_oe;
		end
	end

	assign uio_out = uio_out_r;
	assign uio_oe = uio_oe_r;

	// List all unused inputs to prevent warnings
	wire _unused = &{ena, 1'b0};

endmodule