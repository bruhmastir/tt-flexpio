`timescale 1ns/1ps
`default_nettype none

// Loader test: the program arrives through the pins only (no program.hex), exactly like a real host.
// Every check looks at pins (uo_out, uio_out/uio_oe), so this test also works in gate-level simulation.
//
// Pins: ui_in[7] HALT, ui_in[6] STROBE (toggle per byte), ui_in[5] RESUME, ui_in[4] LOAD,
//       uio_in = byte from the host, uo_out = readback byte while halted.

module tb_loader;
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

	// What the outside world sees on the uio pads: driven, or high-Z when uio_oe = 0
	wire [7:0] pad;
	genvar i;
	generate
		for (i = 0; i < 8; i = i + 1) begin : g_pad
			assign pad[i] = uio_oe[i] ? uio_out[i] : 1'bz;
		end
	endgenerate

	always #5 clk = ~clk;   // 10 ns clock

	// ------------------------------------------------------------------------------------------
	// Programs (hand-assembled)
	// ------------------------------------------------------------------------------------------
	// Program A, loaded at address 0:
	//   0: LDI  R4, A5        84A5
	//   1: LDI  R1, 0F        810F
	//   2: OUT_P R4, R1 (00)  2884   pins 3:0 = 0101, others hold (released) -> zzzz0101
	//   3: DELAY 1023         4BFF   1024 cycles in total
	//   4: LDI  R4, 5A        845A
	//   5: OUT_P R4, R1 (00)  2884   -> zzzz1010
	//   6: JMP  6             D006   stop here
	localparam integer A_LEN = 7;
	reg [15:0] prog_a [0:A_LEN-1];

	// Program B, loaded at address 0x40 (never executed: only used to test a non-zero start address)
	localparam [7:0]   B_ADDR = 8'h40;
	localparam integer B_LEN  = 3;
	reg [15:0] prog_b [0:B_LEN-1];

	initial begin
		prog_a[0] = 16'h84A5; prog_a[1] = 16'h810F; prog_a[2] = 16'h2884; prog_a[3] = 16'h4BFF;
		prog_a[4] = 16'h845A; prog_a[5] = 16'h2884; prog_a[6] = 16'hD006;
		prog_b[0] = 16'h1234; prog_b[1] = 16'hABCD; prog_b[2] = 16'hBEEF;
	end

	// ------------------------------------------------------------------------------------------
	// Host-side helper tasks
	// ------------------------------------------------------------------------------------------
	// Wait n clocks, then move 1 ns past the edge so input changes never race the clock
	task wait_clks(input integer n);
		begin
			repeat (n) @(posedge clk);
			#1;
		end
	endtask

	// Inputs pass through 2 sync flops + 1 edge-detect flop, so give every change 4 clocks to land
	localparam integer SETTLE = 4;

	task set_halt(input v);   begin ui_in[7] = v; wait_clks(SETTLE); end endtask
	task set_load(input v);   begin ui_in[4] = v; wait_clks(SETTLE); end endtask
	task set_resume(input v); begin ui_in[5] = v; end endtask   // only sampled when HALT falls

	// Present a byte on uio_in and toggle STROBE once
	task send_byte(input [7:0] b);
		begin
			uio_in   = b;
			ui_in[6] = ~ui_in[6];
			wait_clks(SETTLE);
		end
	endtask

	task send_word(input [15:0] w);
		begin
			send_byte(w[15:8]);
			send_byte(w[7:0]);
		end
	endtask

	// uo_out already shows the CURRENT byte; sample it, then toggle STROBE to step to the next one
	task read_byte(output [7:0] b);
		begin
			b        = uo_out;
			ui_in[6] = ~ui_in[6];
			wait_clks(SETTLE);
		end
	endtask

	task read_word(output [15:0] w);
		reg [7:0] hi, lo;
		begin
			read_byte(hi);
			read_byte(lo);
			w = {hi, lo};
		end
	endtask

	// ------------------------------------------------------------------------------------------
	// Checking
	// ------------------------------------------------------------------------------------------
	integer errors = 0;
	integer checks = 0;

	task check16(input [8*48-1:0] name, input [15:0] got, input [15:0] expected);
		begin
			checks = checks + 1;
			if (got === expected) $display("PASS  %0s: %h", name, got);
			else begin
				$display("FAIL  %0s: got %h, expected %h", name, got, expected);
				errors = errors + 1;
			end
		end
	endtask

	task check_pad(input [8*48-1:0] name, input [7:0] expected);
		begin
			checks = checks + 1;
			if (pad === expected) $display("PASS  %0s: pad=%b", name, pad);
			else begin
				$display("FAIL  %0s: pad=%b, expected %b", name, pad, expected);
				errors = errors + 1;
			end
		end
	endtask

	// ------------------------------------------------------------------------------------------
	// Test sequence
	// ------------------------------------------------------------------------------------------
	integer k;
	reg [15:0] word;

	initial begin
		$dumpfile("tb_loader.vcd");
		$dumpvars(0, tb_loader);

		wait_clks(2);
		rst_n = 1;
		wait_clks(2);

		// 1. Load program A at address 0
		$display("--- 1. load program A at address 0");
		set_halt(1);
		set_load(1);
		send_byte(8'h00);                          // start address
		for (k = 0; k < A_LEN; k = k + 1) send_word(prog_a[k]);

		// 2. Read it back: LOAD falls, readback restarts at the start address
		$display("--- 2. read back program A");
		set_load(0);
		for (k = 0; k < A_LEN; k = k + 1) begin
			read_word(word);
			check16("readback A", word, prog_a[k]);
		end

		// 3. Load program B at a non-zero start address, read it back
		$display("--- 3. load program B at address 0x40, read back");
		set_load(1);
		send_byte(B_ADDR);
		for (k = 0; k < B_LEN; k = k + 1) send_word(prog_b[k]);
		set_load(0);
		for (k = 0; k < B_LEN; k = k + 1) begin
			read_word(word);
			check16("readback B", word, prog_b[k]);
		end

		// 4. Address-only load (no words): moves the readback pointer without writing anything.
		//    Read address 0 again: program A must be untouched by the program-B load.
		$display("--- 4. address-only load, re-read program A");
		set_load(1);
		send_byte(8'h00);
		set_load(0);
		for (k = 0; k < A_LEN; k = k + 1) begin
			read_word(word);
			check16("A still intact", word, prog_a[k]);
		end

		// 5. While halted the core must not drive any uio pin (the host owns them)
		check_pad("halted: all pins released", 8'bzzzzzzzz);

		// 6. Run it (RESUME = 0: start at address 0)
		$display("--- 6. run program A from address 0");
		uio_in = 8'h00;
		set_resume(0);
		set_halt(0);
		wait_clks(20);                             // past the first OUT_P, inside the DELAY
		check_pad("running, first OUT_P", 8'bzzzz0101);

		// 7. Pause near the end of the DELAY and continue (RESUME = 1).
		//    About 900 of its 1024 cycles have passed; continuing must finish it within ~150 cycles.
		$display("--- 7. halt late in the DELAY, RESUME = 1 (continue)");
		wait_clks(880);
		set_halt(1);
		check_pad("halted mid-run: pins released", 8'bzzzzzzzz);
		wait_clks(50);                             // stay halted a while
		set_resume(1);
		set_halt(0);
		check_pad("released: pins restored", 8'bzzzz0101);
		wait_clks(300);
		check_pad("continued: second OUT_P reached", 8'bzzzz1010);

		// 8. Halt again and release with RESUME = 0: the program restarts from address 0.
		//    It redoes the first OUT_P and then a full fresh DELAY, so 300 cycles later
		//    the pins must still show the FIRST value.
		$display("--- 8. halt, RESUME = 0 (restart from 0)");
		set_halt(1);
		set_resume(0);
		set_halt(0);
		wait_clks(300);
		check_pad("restarted: back at first OUT_P", 8'bzzzz0101);
		wait_clks(1000);
		check_pad("restarted: DELAY done again", 8'bzzzz1010);

		$display("--- %0d checks, %0d failed", checks, errors);
		if (errors == 0) $display("ALL PASS");
		else             $display("%0d CHECK(S) FAILED", errors);
		$finish;
	end

	// Watchdog: never hang
	initial begin
		#200000;
		$display("TIMEOUT: simulation ran too long");
		$finish;
	end
endmodule
