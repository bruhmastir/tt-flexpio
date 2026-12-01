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
	localparam ADDR_W = 7;

	// Name the control input pins as needed
	wire halt = ui_in[7];
	wire strobe = ui_in[6];
	wire resume = ui_in[5];
	wire [1:0] dbg_sel = ui_in[4:3];
	wire [2:0] dbg_reg = ui_in[2:0];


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
	wire        is_wait;         // WAIT instruction
	wire        is_delay;        // DELAY instruction
	wire [10:0] delay_count;     // DELAY cycle count ([10:0], up to 2047)
	wire        is_rate;         // RATE: load serial bit period from {rd_data1, rd_data2}
	wire        is_out;          // Any OUT instruction (OUT_I, OUT_S, OUT_P)
	wire        is_out_i;        // OUT_I: value comes from out_val, mask from immediate
	wire        is_out_s;        // OUT_S: serial output
	wire [1:0]  out_mode;        // OUT_P / OUT_I: what happens to pins NOT selected by the mask ([10:9])
	wire        out_val;         // OUT_I: value driven on selected pins ([8])
	wire        is_in;           // Any IN instruction (IN_P, IN_S)
	wire        is_in_s;         // IN_S: serial input (I/O unit shifts instead of sampling in parallel)
	wire [2:0]  target_pin;      // IN_S / OUT_S target pin ([7:5])
	wire [2:0]  bit_count;        // IN_S / OUT_S bit count ([4:2])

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
	wire [ADDR_W-1:0] pc;          // Current instruction address
	


	// ============================================================================================================
	// ============================================================================================================
	// Helper wires and logic
	// ============================================================================================================
	// ============================================================================================================

		// ------------------------------------------------------------------------------------------------------------
	// Input synchronization: the uio pins are asynchronous to clk, so we need to synchronize them before using them in the core.
	// ------------------------------------------------------------------------------------------------------------
    reg [7:0] uio_sync1, uio_sync2;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            uio_sync1 <= 8'h00;
            uio_sync2 <= 8'h00;
        end else begin
            uio_sync1 <= uio_in;
            uio_sync2 <= uio_sync1;
        end
    end

	// Its helpers
	wire pin_update = is_out && !is_out_s; // OUT_I or OUT_P instructions update the pin driver, OUT_S doesn't
	wire [7:0] out_mask = is_out_i ? immediate : rd_data2; // OUT_I: mask from immediate, OUT_P: mask from reg 2 [4:2]
	wire [7:0] out_value = is_out_i ? {8{out_val}} : rd_data1; // OUT_I: value from out_val, OUT_P: value from reg 1 [7:5]
	wire [7:0] pin_out;
	wire [7:0] pin_oe; // These are the outputs from the pin


	wire [7:0] in_data = uio_sync2 & rd_data1;   // TODO serial unit: IN_S result
	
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

	// For stall logic
	reg [10:0] delay_cnt;
	reg delay_active;
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			delay_cnt <= 11'd0;
			delay_active <= 1'b0;
		end else begin
			if (is_delay) begin
				if (!delay_active) begin
					if (delay_count != 11'd0) begin      // K=0 is a NOP: don't start anything
						delay_cnt    <= delay_count - 1'b1;
						delay_active <= 1'b1;
					end
				end else if (!halt) begin           // not paused: count down
					if (delay_cnt != 11'd0)
						delay_cnt <= delay_cnt - 1'b1;
					else
						delay_active <= 1'b0;       // finished
				end
			end else begin
				delay_active <= 1'b0;               // not a DELAY instruction, so not active
			end
		end
	end
	// Stall while a DELAY is on the decoder, except on the cycle its count has run out
	// wire delay_stall = is_delay && !(delay_active && delay_cnt == 11'd0);
	wire delay_stall = is_delay && (delay_active ? (delay_cnt != 11'd0)
	                                             : (delay_count != 11'd0));
	wire wait_stall = is_wait && ((uio_sync2 & rd_data2) != (rd_data1 & rd_data2));

	wire waiting = wait_stall || delay_stall || halt; // Stall the PC if waiting for a WAIT, DELAY, or HALT condition

	wire wr_en_exec   = wr_en      && !halt; // Only write to the register file if not halted
	wire pin_upd_exec = pin_update && !halt;   // Only update the pin driver if not halted


	// ============================================================================================================
	// ============================================================================================================
	// Instantiating modules
	// ============================================================================================================
	// ============================================================================================================
	
	// Decoder instantiation
	instruction_decoder u_i_dec (
		// inputs
		.instr(instr),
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
		.bit_count(bit_count)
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
		.rd_data3(rd_data3)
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
		.jmp_en(jmp_en),
		.call_en(call_en),
		.ret_en(ret_en),
		.cond_take(cond_take),
		.jmp_addr(jmp_addr),
		.pc(pc),
		.clk_counter() // Not used in this top-level module
	);

	// Instruction memory instantiation
	instruction_memory #(
		.ADDR_W(ADDR_W)
	) u_instr_mem (
		.addr(pc),
		.instr(instr)
	);

	// Pin driver instantiation
	pin_driver u_pin_driver (
		.clk(clk),
		.rst_n(rst_n),
		.update(pin_upd_exec),
		.mask(out_mask),
		.value(out_value),
		.mode(out_mode),
		.alt_sel(8'd0), // No alternate source for now
		.alt_out(8'd0),
		.alt_oe(8'd0),
		.pin_out(pin_out),
		.pin_oe(pin_oe)
	);





	// All output pins must be assigned. If not used, assign to 0.
	assign uo_out  = 0;
	assign uio_out = pin_out;
	assign uio_oe  = halt ? 8'd0 : pin_oe; // If halted, force all pins to input (high-Z)

	// List all unused inputs to prevent warnings
	wire _unused = &{ena, strobe, resume, dbg_sel, dbg_reg, 1'b0};

endmodule