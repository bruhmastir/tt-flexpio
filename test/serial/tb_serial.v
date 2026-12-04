`timescale 1ns/1ps
`default_nettype none

// Serial unit test (OUT_S / IN_S / RATE), pins only, so it also works in gate-level simulation.
// The transfer start is found through the status view: uo_out[5] = serial busy (one cycle after the unit).
//
// Part A, N = 8 clocks per bit:
//   UART-style TX (LSB first, no clock), SPI mode 0 TX (MSB first + clock, 8 and 5 bits),
//   UART-style RX (LSB first, 8 bits), SPI mode 0 RX (MSB first + clock on pin 1, 5 bits).
// Part B, N = 0 (65536 clocks per bit): one-bit OUT_S, halted for 200 cycles in the middle,
//   continued with RESUME = 1. Checks the busy time = 65536 + 200 and pads released while halted.

module tb_serial;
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

	// Watchdog: a missing edge must fail the test, not hang it (whole bench needs about 7 ms)
	initial begin
		#50_000_000;
		$display("FAIL  watchdog: test did not finish in 50 ms (waiting for an edge that never came?)");
		$finish;
	end

	integer cyc = 0;
	always @(posedge clk) cyc <= cyc + 1;

	`include "host_tasks.vh"

	localparam [1:0] V_PC = 2'b00, V_REG = 2'b01, V_STATUS = 2'b11;

	// ------------------------------------------------------------------------------------------
	// Program A (hand-assembled)
	// ------------------------------------------------------------------------------------------
	//  0: LDI   R6, 00              8600
	//  1: LDI   R7, 08              8708
	//  2: RATE  R6, R7              60DC   N = 0x0008
	//  3: LDI   R1, A5              81A5
	//  4: OUT_I pins 0,1,3 = 0      380B   data and clock pins idle low
	//  5: OUT_S R1, pin0, 8, LSB    2100   UART-style
	//  6: OUT_S R1, pin0, 8, MSB+C  2103   SPI mode 0, clock on pin 1
	//  7: LDI   R2, 16              8216
	//  8: OUT_S R2, pin0, 5, MSB+C  2217   5 bits: 10110
	//  9: IN_S  R3, pin2, 8, LSB    1B40   host sends 3C
	// 10: IN_S  R4, pin2, 5, MSB+C  1C57   clock on pin 1, host sends 01101 (0D)
	// 11: JMP   11                  D00B
	localparam integer A_LEN = 12;
	reg [15:0] prog_a [0:A_LEN-1];
	initial begin
		prog_a[0] = 16'h8600; prog_a[1] = 16'h8708; prog_a[2]  = 16'h60DC; prog_a[3]  = 16'h81A5;
		prog_a[4] = 16'h380B; prog_a[5] = 16'h2100; prog_a[6]  = 16'h2103; prog_a[7]  = 16'h8216;
		prog_a[8] = 16'h2217; prog_a[9] = 16'h1B40; prog_a[10] = 16'h1C57; prog_a[11] = 16'hD00B;
	end

	// Program B: N = 0 (65536), one bit
	//  0: LDI R6,00  8600   1: LDI R7,00  8700   2: RATE R6,R7  60DC   3: OUT_I pin0 = 0  3801
	//  4: LDI R1,01  8101   5: OUT_S R1, pin0, 1, LSB  2104            6: JMP 6  D006
	localparam integer B_LEN = 7;
	reg [15:0] prog_b [0:B_LEN-1];
	initial begin
		prog_b[0] = 16'h8600; prog_b[1] = 16'h8700; prog_b[2] = 16'h60DC; prog_b[3] = 16'h3801;
		prog_b[4] = 16'h8101; prog_b[5] = 16'h2104; prog_b[6] = 16'hD006;
	end

	localparam integer N = 8;

	integer k, t_rise, t_fall, n_clk;
	reg [15:0] word;
	reg [7:0]  cap;
	reg [7:0]  rx_a = 8'h3C;     // LSB first
	reg [4:0]  rx_b = 5'b01101;  // MSB first

	task load_prog_a;
		begin
			set_load(1);
			send_byte(8'h00);
			for (k = 0; k < A_LEN; k = k + 1) send_word(prog_a[k]);
			set_load(0);
			for (k = 0; k < A_LEN; k = k + 1) begin
				read_word(word);
				check16("readback A", word, prog_a[k]);
			end
		end
	endtask

	initial begin
		$dumpfile("tb_serial.vcd");
		$dumpvars(0, tb_serial);

		wait_clks(2);
		rst_n = 1;
		wait_clks(2);

		$display("--- load program A");
		set_halt(1);
		load_prog_a;

		set_view(V_STATUS, 3'd0);
		set_resume(0);
		set_halt(0);

		// ---- 5: OUT_S LSB first, no clock: sample pad[0] mid-bit, timed from busy rising ----
		$display("--- OUT_S A5, LSB first, no clock (UART-style)");
		@(posedge uo_out[5]); t_rise = cyc;
		wait_clks(3);                         // busy view lags 1 cycle: rise + 3 = mid of bit 0
		cap = 8'd0;
		for (k = 0; k < 8; k = k + 1) begin
			cap[k] = pad[0];
			check8("clock pin idle low during unclocked TX", {7'd0, pad[1]}, 8'h00);
			if (k < 7) wait_clks(N);
		end
		check8("UART TX byte", cap, 8'hA5);
		@(negedge uo_out[5]); t_fall = cyc;
		check16("busy cycles = 8 x N", t_fall - t_rise, 8 * N);

		// ---- 6: OUT_S MSB first + clock: sample pad[0] on each rising clock edge ----
		$display("--- OUT_S A5, MSB first, SPI clock on pin 1");
		cap = 8'd0;
		for (k = 0; k < 8; k = k + 1) begin
			@(posedge pad[1]);
			cap = {cap[6:0], pad[0]};
		end
		check8("SPI TX byte", cap, 8'hA5);
		@(negedge uo_out[5]);
		wait_clks(1);
		check8("clock back to idle low", {7'd0, pad[1]}, 8'h00);

		// ---- 8: OUT_S 5 bits MSB first + clock ----
		$display("--- OUT_S 5 bits (10110), MSB first, clock");
		cap = 8'd0;
		for (k = 0; k < 5; k = k + 1) begin
			@(posedge pad[1]);
			cap = {cap[6:0], pad[0]};
		end
		check8("SPI TX 5 bits", cap, 8'h16);
		n_clk = 0;

		// ---- 9: IN_S 8 bits LSB first: host drives pin 2, changing 2 cycles before each bit boundary ----
		$display("--- IN_S 8 bits LSB first, no clock (host sends 3C)");
		uio_in[2] = rx_a[0];
		@(negedge uo_out[5]);                 // end of the 5-bit transfer
		@(posedge uo_out[5]);                 // IN_S starts
		wait_clks(N - 2);
		for (k = 1; k < 8; k = k + 1) begin
			uio_in[2] = rx_a[k];
			if (k < 7) wait_clks(N);
		end

		// ---- 10: IN_S 5 bits MSB first + clock on pin 1 (IN_S clocks pin - 1): host is an SPI mode 0 slave ----
		$display("--- IN_S 5 bits MSB first, clock on pin 1 (host sends 01101)");
		@(negedge uo_out[5]);                 // end of IN_S 8
		uio_in[2] = rx_b[4];
		@(posedge uo_out[5]);
		for (k = 3; k >= 0; k = k - 1) begin
			@(negedge pad[1]);                // slave shifts on the falling edge
			#1 uio_in[2] = rx_b[k];
		end
		@(negedge uo_out[5]);
		wait_clks(4);

		$display("--- received registers");
		set_view(V_REG, 3'd3);
		check8("R3 = IN_S LSB 8 bits", uo_out, 8'h3C);
		set_view(V_REG, 3'd4);
		check8("R4 = IN_S MSB 5 bits", uo_out, 8'h0D);
		set_view(V_PC, 3'd0);
		check8("parked at 11", uo_out, {1'b0, 7'd11});

		// ---- Part B: N = 0 and halt in the middle ----
		$display("--- program B: N = 0 (65536 clocks), halt 200 cycles mid-bit, RESUME = 1");
		set_halt(1);
		set_load(1);
		send_byte(8'h00);
		for (k = 0; k < B_LEN; k = k + 1) send_word(prog_b[k]);
		set_load(0);
		set_view(V_STATUS, 3'd0);
		set_resume(0);
		set_halt(0);

		@(posedge uo_out[5]); t_rise = cyc;
		wait_clks(1000);
		check8("pin 0 drives the 1 bit", {7'd0, pad[0]}, 8'h01);
		set_resume(1);
		ui_in[6] = 0;                         // all-core halt mode (sampled when HALT rises)
		wait_clks(SETTLE);
		ui_in[7] = 1;                         // halt for exactly 200 cycles (both edges see the same sync delay)
		wait_clks(100);
		checks = checks + 1;
		if (pad[0] === 1'bz) $display("PASS  pad 0 released while halted");
		else begin $display("FAIL  pad 0 = %b while halted, expected z", pad[0]); errors = errors + 1; end
		wait_clks(100);
		ui_in[7] = 0;
		wait_clks(1);
		ui_in[3] = 0;                         // RESUME (synced in step with HALT) back to debug core 0
		wait_clks(7);
		check8("still busy after resume", {7'd0, uo_out[5]}, 8'h01);
		check8("pin 0 still drives 1", {7'd0, pad[0]}, 8'h01);
		@(negedge uo_out[5]); t_fall = cyc;
		check16("busy cycles = 65536 + 200 halted", t_fall - t_rise, 16'd0 + 200);   // 65736 mod 65536
		$display("      (busy for %0d cycles)", t_fall - t_rise);
		wait_clks(1);
		check8("pin 0 back to OUT_I level 0", {7'd0, pad[0]}, 8'h00);

		summary;
		$finish;
	end

	initial begin
		#3000000;
		$display("TIMEOUT: simulation ran too long");
		$finish;
	end
endmodule
