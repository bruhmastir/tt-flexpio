`timescale 1ns/1ps
`default_nettype none

// Mailbox bench (step 7 part 2): drives mailbox.v directly, 2 cores.
//   ./run.sh mbox                       depth 2
//   IVFLAGS=-DMBOX_D1 ./run.sh mbox     depth 1
// Requests are set after a negative edge and the outputs checked before the next positive edge,
// so each check sees the registered counts the hardware sees in that cycle.
module tb_mbox;
`ifdef MBOX_D1
	localparam DEPTH = 1;
`else
	localparam DEPTH = 2;
`endif
	reg        clk = 0, rst_n = 0;
	reg  [1:0] clear = 0, send_req = 0, recv_req = 0;
	reg  [5:0] core_sel = 0;
	reg  [15:0] send_data = 0;
	wire [1:0] send_stall, recv_stall, recv_wr;
	wire [15:0] recv_data, mbox_in, mbox_out;
	wire [3:0] in_cnt, out_cnt;
	integer errors = 0;

	always #5 clk = ~clk;

	mailbox #(.NUM_CORES(2), .MBOX_DEPTH(DEPTH)) dut (
		.clk(clk), .rst_n(rst_n), .clear(clear), .send_req(send_req), .recv_req(recv_req),
		.core_sel(core_sel), .send_data(send_data), .send_stall(send_stall), .recv_stall(recv_stall),
		.recv_wr(recv_wr), .recv_data(recv_data), .mbox_in(mbox_in), .mbox_out(mbox_out),
		.in_cnt(in_cnt), .out_cnt(out_cnt)
	);

	task check(input [15:0] got, input [15:0] exp, input [8*48-1:0] what);
		if (got !== exp) begin
			$display("FAIL %0s: got %h, expected %h", what, got, exp);
			errors = errors + 1;
		end
	endtask

	// Set up one cycle's requests: core 0 and core 1 each may SEND (s) or RECV (r) naming core n
	task cyc(input s0, input r0, input [2:0] n0, input [7:0] v0,
	         input s1, input r1, input [2:0] n1, input [7:0] v1);
		begin
			@(negedge clk);
			send_req = {s1, s0}; recv_req = {r1, r0};
			core_sel = {n1, n0}; send_data = {v1, v0};
			#1;
		end
	endtask
	task idle; begin @(negedge clk); send_req = 0; recv_req = 0; #1; end endtask

	initial begin
		#12 rst_n = 1;
		idle;
		check(mbox_in, 0, "reset: nothing waiting");
		check({in_cnt, out_cnt}, 0, "reset: counts 0");

		// 1. 0 -> 1, a message of 0 is a message; RECV with nothing stalls
		cyc(0,0,0,0, 0,1,0,0);
		check(recv_stall, 2'b10, "RECV on empty stalls");
		cyc(1,0,1,8'h00, 0,1,0,0);        // same cycle, empty: SEND completes, RECV still stalls
		check(send_stall, 0, "SEND to empty completes");
		check(recv_stall, 2'b10, "same cycle, empty: RECV stalls");
		cyc(0,0,0,0, 0,1,0,0);
		check(recv_stall, 0, "RECV completes the next cycle");
		check(recv_data[15:8], 8'h00, "message of 0");
		check(mbox_in[15:8], 16'h01, "MBOX IN at core 1: bit 0");
		check(in_cnt[3:2], 1, "core 1 page 1: 1 waiting");
		check(out_cnt[1:0], 1, "core 0 page 1: 1 queued");
		check(mbox_out[7:0], (DEPTH == 1) ? 8'h02 : 8'h00, "MBOX OUT: set only when full");
		idle;
		check(mbox_in[15:8], 0, "message taken");

		// 2. order kept; full queue stalls SEND
		cyc(1,0,1,8'hA1, 0,0,0,0);
		if (DEPTH == 2) begin
			cyc(1,0,1,8'hA2, 0,0,0,0);
			check(send_stall, 0, "second SEND does not stall");
		end
		cyc(1,0,1,8'hA3, 0,0,0,0);
		check(send_stall, 2'b01, "SEND into a full queue stalls");
		check(mbox_out[7:0], 8'h02, "MBOX OUT at core 0: bit 1 (full)");
		cyc(0,0,0,0, 0,1,0,0);
		check(recv_data[15:8], 8'hA1, "oldest first");
		if (DEPTH == 2) begin
			cyc(0,0,0,0, 0,1,0,0);
			check(recv_data[15:8], 8'hA2, "then the next");
		end
		idle;
		check(mbox_in[15:8], 0, "queue empty again");

		// 3. same cycle at full: RECV completes, SEND stalls, then completes
		cyc(1,0,1,8'hB1, 0,0,0,0);
		if (DEPTH == 2) cyc(1,0,1,8'hB2, 0,0,0,0);
		cyc(1,0,1,8'hB3, 0,1,0,0);
		check(send_stall, 2'b01, "full: SEND stalls");
		check(recv_stall, 2'b00, "full: RECV completes");
		check(recv_data[15:8], 8'hB1, "full: RECV gets the oldest");
		cyc(1,0,1,8'hB3, 0,0,0,0);
		check(send_stall, 0, "SEND completes after the RECV");
		if (DEPTH == 2) begin
			// 4. count 1: SEND and RECV both complete, one message per cycle
			cyc(0,0,0,0, 0,1,0,0);
			check(recv_data[15:8], 8'hB2, "B2");
			cyc(1,0,1,8'hC1, 0,1,0,0);                   // queue holds B3 only
			check({send_stall, recv_stall}, 0, "count 1: both complete");
			check(recv_data[15:8], 8'hB3, "B3");
			cyc(1,0,1,8'hC2, 0,1,0,0);
			check({send_stall, recv_stall}, 0, "streaming: both complete");
			check(recv_data[15:8], 8'hC1, "C1");
			cyc(0,0,0,0, 0,1,0,0);
			check(recv_data[15:8], 8'hC2, "C2");
		end else begin
			cyc(0,0,0,0, 0,1,0,0);
			check(recv_data[15:8], 8'hB3, "B3");
		end
		idle;
		check({in_cnt, out_cnt}, 0, "all taken");

		// 5. both directions at once, independent
		cyc(1,0,1,8'h10, 1,0,0,8'h01);
		check(send_stall, 0, "both send");
		cyc(0,1,1,0, 0,1,0,0);
		check(recv_stall, 0, "both receive");
		check(recv_data, 16'h1001, "crossed messages");
		idle;

		// 6. invalid core numbers: no stall, no write, no queue change
		cyc(1,1,0,8'hEE, 1,1,1,8'hEE);                // each names itself
		check({send_stall, recv_stall}, 0, "self: no stall");
		check(recv_wr, 0, "self: no write");
		cyc(1,1,5,8'hEE, 1,1,7,8'hEE);                // beyond NUM_CORES
		check({send_stall, recv_stall}, 0, ">= NUM_CORES: no stall");
		check(recv_wr, 0, ">= NUM_CORES: no write");
		cyc(0,1,1,0, 0,1,0,0);
		check(recv_wr, 2'b11, "valid: write");
		check(recv_stall, 2'b11, "nothing was queued by invalid SENDs");
		idle;

		// 7. clear (restart of a core) empties queues to and from it; other queue untouched? (2 cores: both)
		cyc(1,0,1,8'h55, 1,0,0,8'h66);
		@(negedge clk); send_req = 0; clear = 2'b10; #1;
		@(negedge clk); clear = 0; #1;
		check({in_cnt, out_cnt}, 0, "restart of core 1 clears both queues");
		cyc(1,0,1,8'h77, 0,0,0,0);
		@(negedge clk); send_req = 0; clear = 2'b01; #1;
		@(negedge clk); clear = 0; #1;
		check(in_cnt[3:2], 0, "restart of core 0 clears its queue to core 1");

		if (errors == 0) $display("ALL PASS");
		else             $display("%0d FAILURES", errors);
		$finish;
	end
endmodule
