`timescale 1ns/1ps
`default_nettype none

// Debug-view test: load a program through the pins, run it, and check registers, PC, stack depth,
// stall flags and input pins through uo_out only (ui_in[4:3] = view, ui_in[2:0] = register).
// Uses no internal signal names, so it also works in gate-level simulation.
//
//   view 00: {stalled, PC[6:0]}   01: register R[ui_in[2:0]]   10: uio pins as the core sees them
//   view 11: {delay_stall, wait_stall, serial_busy(0), stack_depth[2:0], 2'b00}

module tb_debug;
	reg        clk = 0;
	reg        rst_n = 0;
	reg  [7:0] ui_in = 8'd0;
	reg  [7:0] uio_in = 8'd0;
	wire [7:0] uo_out, uio_out, uio_oe;

	tt_um_bruhmastir_flexpio dut (
		.ui_in(ui_in), .uo_out(uo_out),
		.uio_in(uio_in), .uio_out(uio_out), .uio_oe(uio_oe),
		.ena(1'b1), .clk(clk), .rst_n(rst_n)
	);

	wire [7:0] pad;
	genvar i;
	generate
		for (i = 0; i < 8; i = i + 1) begin : g_pad
			assign pad[i] = uio_oe[i] ? uio_out[i] : 1'bz;
		end
	endgenerate

	always #5 clk = ~clk;

	`include "host_tasks.vh"

	localparam [1:0] V_PC = 2'b00, V_REG = 2'b01, V_PINS = 2'b10, V_STATUS = 2'b11;

	// ------------------------------------------------------------------------------------------
	// Program (hand-assembled). R1 = 05, R2 = 03, then every ALU op, then nested CALLs.
	// ------------------------------------------------------------------------------------------
	//  0: LDI  R1, 05        8105
	//  1: LDI  R2, 03        8203
	//  2: ADD  R3, R1, R2    A328   R3 = 08
	//  3: SUB  R4, R1, R2    AC28   R4 = 02
	//  4: AND  R5, R1, R2    B528   R5 = 01
	//  5: OR   R6, R1, R2    BE28   R6 = 07
	//  6: XOR  R7, R1, R2    9728   R7 = 06
	//  7: CALL 10            C00A   depth 1, returns to 8
	//  8: JMP  8             D008   end: park here
	//  9: NOT  R7, R1        9720   (never reached: if it runs, R7 becomes FA)
	// 10: CALL 12            C00C   depth 2, returns to 11
	// 11: RET                C800   back to 8, depth 0
	// 12: DELAY 1023         4BFF   long stall: sample PC / status here (depth 2)
	// 13: RET                C800   back to 11, depth 1
	localparam integer P_LEN = 14;
	reg [15:0] prog [0:P_LEN-1];
	initial begin
		prog[0]  = 16'h8105; prog[1]  = 16'h8203; prog[2]  = 16'hA328; prog[3]  = 16'hAC28;
		prog[4]  = 16'hB528; prog[5]  = 16'hBE28; prog[6]  = 16'h9728; prog[7]  = 16'hC00A;
		prog[8]  = 16'hD008; prog[9]  = 16'h9720; prog[10] = 16'hC00C; prog[11] = 16'hC800;
		prog[12] = 16'h4BFF; prog[13] = 16'hC800;
	end

	integer k;
	reg [15:0] word;
	reg [7:0]  expected_reg [0:7];
	initial begin
		expected_reg[0] = 8'h00; expected_reg[1] = 8'h05; expected_reg[2] = 8'h03; expected_reg[3] = 8'h08;
		expected_reg[4] = 8'h02; expected_reg[5] = 8'h01; expected_reg[6] = 8'h07; expected_reg[7] = 8'h06;
	end

	initial begin
		$dumpfile("tb_debug.vcd");
		$dumpvars(0, tb_debug);

		wait_clks(2);
		rst_n = 1;
		wait_clks(2);

		// Load and verify the program
		$display("--- load program, read back");
		set_halt(1);
		set_load(1);
		send_byte(8'h00);
		for (k = 0; k < P_LEN; k = k + 1) send_word(prog[k]);
		set_load(0);
		for (k = 0; k < P_LEN; k = k + 1) begin
			read_word(word);
			check16("readback", word, prog[k]);
		end

		// Run from 0. Leave LOAD (= view bit 1) at 0 when releasing, pick the PC view.
		$display("--- run; inside the DELAY at address 12 (two CALLs deep)");
		set_view(V_PC, 3'd0);
		set_resume(0);
		set_halt(0);
		wait_clks(100);                                   // well inside the 1024-cycle DELAY
		check8("PC view: stalled at 12",     uo_out, {1'b1, 7'd12});
		set_view(V_STATUS, 3'd0);
		check8("status: DELAY stall, depth 2", uo_out, {1'b1, 1'b0, 1'b0, 3'd2, 2'b00});

		$display("--- after the DELAY and both RETs: parked at JMP 8");
		wait_clks(1100);
		check8("status: no stall, depth 0",  uo_out, 8'h00);
		set_view(V_PC, 3'd0);
		check8("PC view: running at 8",      uo_out, {1'b0, 7'd8});

		$display("--- register view: ALU results, R0 reads 0");
		for (k = 0; k < 8; k = k + 1) begin
			set_view(V_REG, k[2:0]);
			check8("register", uo_out, expected_reg[k]);
		end

		$display("--- pin view: the core sees what the host drives (core drives no pins here)");
		uio_in = 8'h3C;
		set_view(V_PINS, 3'd0);
		check8("pin view 3C", uo_out, 8'h3C);
		uio_in = 8'hA5;
		wait_clks(SETTLE);
		check8("pin view A5", uo_out, 8'hA5);

		$display("--- halting switches uo_out back to readback");
		// ui_in[4] (LOAD) is already 1 from the pin view, so halting goes straight into load mode:
		// send address 12 and uo_out must show the high byte of mem[12] (4B), not the debug view.
		set_halt(1);
		send_byte(8'd12);
		check8("halted: readback mem[12] high", uo_out, 8'h4B);

		summary;
		$finish;
	end

	initial begin
		#100000;
		$display("TIMEOUT: simulation ran too long");
		$finish;
	end
endmodule
