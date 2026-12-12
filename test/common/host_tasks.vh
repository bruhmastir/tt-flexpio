// Shared host-side helpers for the pin-level testbenches.
// `include this INSIDE the testbench module, after declaring: clk, ui_in, uio_in, uo_out, pad.
//
// Pins (v2): ui_in[7] HALT; ui_in[6] STROBE while halted (toggle per byte), halt mode when HALT rises;
//       ui_in[5] LOAD and ui_in[4] CONFIG while halted, debug view [5:4] while running;
//       ui_in[3] RESUME (read when HALT falls), debug core select while running;
//       ui_in[2:0] register number while running, core number when HALT rises (one-core mode).

// Inputs pass through 2 sync flops + 1 edge-detect flop, so give every change 4 clocks to land
localparam integer SETTLE = 5;

// Wait n clocks, then move 1 ns past the edge so input changes never race the clock
task wait_clks(input integer n);
	begin
		repeat (n) @(posedge clk);
		#1;
	end
endtask

// HALT rising samples the halt mode (ui_in[6], shared with STROBE): these benches halt every core
task set_halt(input v);   begin if (v) begin ui_in[6] = 0; wait_clks(SETTLE); end ui_in[7] = v; wait_clks(SETTLE); end endtask
// LOAD rising latches CONFIG (ui_in[4]); it is also a debug-view bit, so clear it first (program memory)
task set_load(input v);   begin if (v) begin ui_in[4] = 0; wait_clks(SETTLE); end ui_in[5] = v; wait_clks(SETTLE); end endtask
task set_resume(input v); begin ui_in[3] = v; end endtask   // only sampled when HALT falls

// Debug view while running: ui_in[5:4] = view, ui_in[2:0] = register number
task set_view(input [1:0] view, input [2:0] r);
	begin
		ui_in[5:4] = view;
		ui_in[2:0] = r;
		wait_clks(SETTLE);
	end
endtask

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

// ---- Checking ----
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

task check8(input [8*48-1:0] name, input [7:0] got, input [7:0] expected);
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

task summary;
	begin
		$display("--- %0d checks, %0d failed", checks, errors);
		if (errors == 0) $display("ALL PASS");
		else             $display("%0d CHECK(S) FAILED", errors);
	end
endtask
