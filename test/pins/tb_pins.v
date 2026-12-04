`timescale 1ns/1ps
`default_nettype none

module tb_pins;
	// ---- Signals to drive the DUT ----
	reg        clk = 0;
	reg        rst_n = 0;
	reg  [7:0] ui_in = 8'd0;     // halt = 0, everything else 0
	reg  [7:0] uio_in = 8'd0;
	wire [7:0] uo_out, uio_out, uio_oe;

	// ---- The design under test ----
	tt_um_bruhmastir_flexpio dut (
		.ui_in(ui_in), .uo_out(uo_out),
		.uio_in(uio_in), .uio_out(uio_out), .uio_oe(uio_oe),
		.ena(1'b1), .clk(clk), .rst_n(rst_n)
	);

	// Pad for the outside world: driven by uio_out/uio_oe, or high-Z if uio_oe=0
	wire [7:0] pad;   // what the outside world sees
	genvar i;
	generate
		for (i = 0; i < 8; i = i + 1) begin : g_pad
			assign pad[i] = uio_oe[i] ? uio_out[i] : 1'bz;
		end
	endgenerate

	// ---- Clock: 10 ns period ----
	always #5 clk = ~clk;

	// ---- Print one line per clock: cycle number, PC, R5, pins ----
	integer cycle = 0;
	always @(posedge clk) begin
		$display("cycle %0d  pc=%0d  instr=%h  r5=%h  uio_out=%b uio_oe=%b  pad=%b  halt=%b",
		         cycle, dut.gen_cores[0].u_core.pc_e, dut.instr0, dut.gen_cores[0].u_core.u_reg_file.regs[5], dut.uio_out, dut.uio_oe, pad, dut.halt);
		cycle = cycle + 1;
	end

	// ---- Stimulus ----
	// Address 4 holds ADD R5, R5, R1 (A5A4): R5 = R5 + 0F, once per lap.
	// Lap 2 halts on it for 3 cycles. If halt let the ADD keep executing, R5 would gain
	// 0F on every halted cycle, so R5 must be exactly lap-1 value + 0F afterwards.
	reg [7:0] r5_no_halt;
	integer errors = 0;
	initial begin
		$dumpfile("tb_pins.vcd");
		$dumpvars(0, tb_pins);

		#12 rst_n = 1;

		// The core starts halted after reset: pulse HALT once to let it run (program comes from program.hex)
		repeat (2) @(posedge clk);
		#1 ui_in[7] = 1'b1;
		repeat (4) @(posedge clk);
		#1 ui_in[7] = 1'b0;

		// Lap 1: let ADD R5, R1, R2 run normally, record R5
		wait (dut.gen_cores[0].u_core.pc_e == 4);
		@(posedge clk);
		#1 r5_no_halt = dut.gen_cores[0].u_core.u_reg_file.regs[5];

		// Lap 2: halt while the ADD is on the decoder, then release
		wait (dut.gen_cores[0].u_core.pc_e == 4);
		#1 ui_in[7] = 1'b1;
		repeat (3) @(posedge clk);
		#1 ui_in[7] = 1'b0;
		@(posedge clk);
		#1;

		check("R5 after lap 1 (no halt)", r5_no_halt, 8'h0F);
		check("R5 after lap 2 (halted 3 cycles)", dut.gen_cores[0].u_core.u_reg_file.regs[5], r5_no_halt + 8'h0F);

		if (errors == 0) $display("ALL PASS");
		else             $display("%0d CHECK(S) FAILED", errors);
		$finish;
	end

	task check(input [8*40-1:0] name, input [7:0] got, input [7:0] expected);
		if (got === expected) $display("PASS  %0s: %h", name, got);
		else begin
			$display("FAIL  %0s: got %h, expected %h", name, got, expected);
			errors = errors + 1;
		end
	endtask

	initial begin
		#5000;
		$display("TIMEOUT: simulation ran too long");
		$finish;
	end
endmodule