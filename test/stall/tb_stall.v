`timescale 1ns/1ps
`default_nettype none

module tb_stall;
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

	// ---- Clock: 10 ns period ----
	always #5 clk = ~clk;

	// ---- Print one line per clock: cycle number, PC, stall signals ----
	integer cycle = 0;
	always @(posedge clk) begin
		$display("cycle %0d  pc=%0d  instr=%h  delay_stall=%b  delay_cnt=%0d  active=%b  halt=%b",
		         cycle, dut.gen_cores[0].u_core.pc_e, dut.instr0, dut.gen_cores[0].u_core.u_stall.delay_stall, dut.gen_cores[0].u_core.u_stall.delay_cnt, dut.gen_cores[0].u_core.u_stall.delay_active, dut.halt);
		cycle = cycle + 1;
	end

	// ---- Stimulus ----
	initial begin
		$dumpfile("tb_stall.vcd");
		$dumpvars(0, tb_stall);

		#12 rst_n = 1;

		// The core starts halted after reset: pulse HALT once to let it run (program comes from program.hex)
		repeat (2) @(posedge clk);
		#1 ui_in[7] = 1'b1;
		repeat (4) @(posedge clk);
		#1 ui_in[7] = 1'b0;

		wait (dut.gen_cores[0].u_core.is_delay && dut.gen_cores[0].u_core.u_stall.delay_active);              // the DELAY 3 has arrived
		repeat (2) @(posedge clk);       // let it count down a bit
		#1 ui_in[5] = 1;                 // RESUME = 1: continue (not restart) after the halt
		   ui_in[7] = 1;                 // HALT
		repeat (3) @(posedge clk);       // stay halted for 3 cycles
		#1 ui_in[7] = 0;                 // release

		#300 $finish;
	end
endmodule