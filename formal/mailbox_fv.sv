// Formal check of mailbox.v (2 cores, 2-deep queues) against a reference FIFO model.
// Inputs are unconstrained apart from reset in the first cycle: any mix of SEND, RECV, core
// numbers (valid or not), data and restarts. Checked every cycle, for both queues:
//   - the count never exceeds 2, and equals the reference FIFO's (status page counts)
//   - SEND stalls exactly when its (valid) queue is full, RECV exactly when it is empty;
//     an invalid core number never stalls and never writes (recv_wr = 0)
//   - the byte a RECV gets is the oldest byte sent and not yet received: no loss, no
//     duplication, no reordering; a restart of either core empties the queue
//   - the MBOX IN / OUT bitmaps match
// Run: sby -f mailbox.sby (prove mode: holds for every reachable state, not just a bounded depth)
`default_nettype none

module mailbox_fv (
	input wire       clk,
	input wire       rst_n,
	input wire [1:0] clear,
	input wire [1:0] send_req,
	input wire [1:0] recv_req,
	input wire [5:0] core_sel,
	input wire [15:0] send_data
);
	wire [1:0]  send_stall, recv_stall, recv_wr;
	wire [15:0] recv_data, mbox_in, mbox_out;
	wire [3:0]  in_cnt, out_cnt;
	wire [7:0]  f_cnt;
	wire [31:0] f_head, f_tail;   // box b = to * 2 + from

	mailbox #(.NUM_CORES(2), .MBOX_DEPTH(2), .W(8)) dut (   // the queue logic does not depend on the width
		.clk(clk), .rst_n(rst_n), .clear(clear), .send_req(send_req), .recv_req(recv_req),
		.core_sel(core_sel), .send_data(send_data), .send_stall(send_stall),
		.recv_stall(recv_stall), .recv_wr(recv_wr), .recv_data(recv_data),
		.mbox_in(mbox_in), .mbox_out(mbox_out), .in_cnt(in_cnt), .out_cnt(out_cnt),
		.f_cnt(f_cnt), .f_head(f_head), .f_tail(f_tail)
	);

	reg init = 1'b1;
	always @(posedge clk) init <= 1'b0;
	always @(*) if (init) assume (!rst_n);

	// Reference FIFO q[t]: messages to core t from core 1 - t

	genvar t;
	generate
		for (t = 0; t < 2; t = t + 1) begin : g
			localparam F = 1 - t;
			reg [1:0] rc;
			reg [7:0] r0 = 0, r1 = 0;
			wire push = send_req[F] && core_sel[F*3 +: 3] == t && rc != 2;
			wire pop  = recv_req[t] && core_sel[t*3 +: 3] == F && rc != 0;
			wire [7:0] din = send_data[F*8 +: 8];
			// After this cycle's pop the queue moves up; a push goes into the first free slot
			wire [7:0] a0 = pop ? r1 : r0;
			wire [1:0] n  = rc - pop;
			wire [7:0] n0 = (push && n == 0) ? din : a0;
			wire [7:0] n1 = (push && n == 1) ? din : r1;
			always @(posedge clk or negedge rst_n) begin
				if (!rst_n) begin
					rc <= 0;
				end else if (clear[t] || clear[F]) begin
					rc <= 0;
				end else begin
					rc <= rc + push - pop;
				end
			end
			always @(posedge clk) begin   // data needs no reset (only meaningful below the count)
				r0 <= n0;
				r1 <= n1;
			end
		end
	endgenerate

	wire [1:0] rc [0:1];
	wire [7:0] r0 [0:1];
	assign rc[0] = g[0].rc;
	assign rc[1] = g[1].rc;
	assign r0[0] = g[0].r0;
	assign r0[1] = g[1].r0;
	integer i;
	always @(*) begin
		if (rst_n && !init) begin
			for (i = 0; i < 2; i = i + 1) begin : chk
				// core i talks to core 1 - i when core_sel names it
				assert (rc[i] <= 2);
				assert (in_cnt[i*2 +: 2]  == rc[i]);         // queue to me from the other core
				assert (out_cnt[i*2 +: 2] == rc[1 - i]);     // my queue to the other core
				assert (mbox_in[i*8 +: 8]  == ((rc[i] != 0) << (1 - i)));
				assert (mbox_out[i*8 +: 8] == ((rc[1 - i] == 2) << (1 - i)));
				if (core_sel[i*3 +: 3] == 1 - i) begin
					assert (recv_wr[i]);
					assert (send_stall[i] == (send_req[i] && rc[1 - i] == 2));
					assert (recv_stall[i] == (recv_req[i] && rc[i] == 0));
					if (rc[i] != 0) assert (recv_data[i*8 +: 8] == r0[i]);
				end else begin
					assert (!recv_wr[i] && !send_stall[i] && !recv_stall[i]);
				end
			end
		end
	end

	// The queues' internal state equals the reference (this also makes the proof inductive)
	always @(*) begin
		if (rst_n && !init) begin
			assert (f_cnt[2*2 +: 2] == g[1].rc);          // box 2: to core 1 from core 0
			assert (f_cnt[1*2 +: 2] == g[0].rc);          // box 1: to core 0 from core 1
			if (g[1].rc != 0) assert (f_head[2*8 +: 8] == g[1].r0);
			if (g[0].rc != 0) assert (f_head[1*8 +: 8] == g[0].r0);
			if (g[1].rc == 2) assert (f_tail[2*8 +: 8] == g[1].r1);
			if (g[0].rc == 2) assert (f_tail[1*8 +: 8] == g[0].r1);
		end
	end

	// Reachability: a full queue, and a SEND and a RECV completing together on a full queue
	always @(*) begin
		cover (rst_n && g[1].rc == 2);
		cover (rst_n && g[1].rc == 2 && recv_req[1] && core_sel[5:3] == 0 && send_req[0] && core_sel[2:0] == 1);
	end
endmodule
