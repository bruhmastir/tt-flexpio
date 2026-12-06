`default_nettype none

module stall_unit (
	input  wire clk,
	input  wire rst_n,
	input  wire halt,
	input  wire is_delay,
	input  wire is_wait,
	input  wire [10:0] delay_count,
	input  wire [7:0] pins,
	input  wire [7:0] pattern,
	input  wire [7:0] mask,
	input  wire restart,
	input  wire valid_e,
	input  wire timeout,            // WAIT with timeout ([1])
	input  wire [7:0] rt,           // its Rt: timeout in periods of N clocks
	input  wire [15:0] rate_m1,     // N - 1 (the core's RATE, serial_unit.v)
	output wire [7:0] wait_left,    // periods left when the WAIT ends (0 = timed out, no match)
	output wire stall,
	output wire delay_stall,
	output wire wait_stall
);

	// Internal signals
	reg [10:0] delay_cnt;
	reg delay_active;

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			delay_cnt <= 11'd0;
			delay_active <= 1'b0;
		end else if (restart) begin
			delay_cnt <= 11'd0;
			delay_active <= 1'b0;
		end else if (!halt && valid_e) begin
		// end else if (!halt) begin
			if (is_delay) begin
				if (!delay_active) begin
					if (delay_count != 11'd0) begin      // K=0 is a NOP: don't start anything
						delay_cnt <= delay_count - 1'b1;
						delay_active <= 1'b1;
					end
				end else begin           // count down
					if (delay_cnt != 11'd0)
						delay_cnt <= delay_cnt - 1'b1;
					else
						delay_active <= 1'b0;          // finished counting down
				end
			end else begin
				delay_active <= 1'b0;                  // not a DELAY instruction, reset active flag
			end
		end
	end

	// Stall while a DELAY is on the decoder, except on the cycle its count has run out
	assign delay_stall = is_delay && (delay_active ? (delay_cnt != 11'd0)
												 : (delay_count != 11'd0));
	
	// WAIT: stall while the condition is not met. With a timeout, also stop once Rt periods of
	// N clocks have passed: the first stalled cycle loads the count from Rt, then it counts down
	// once every N cycles (w_pre counts the cycles of a period). A timed-out WAIT takes Rt * N + 1
	// cycles. wait_left is written back to Rt: the periods left, at least 1 after a match, and 0 only
	// after a timeout. Halt freezes the count; restart clears it.
	reg        w_active;
	reg [7:0]  w_cnt;
	reg [15:0] w_pre;
	wire       w_match   = (pins & mask) == (pattern & mask);
	wire [7:0] w_now     = w_active ? w_cnt : rt;
	wire       w_expired = timeout && (w_now == 8'd0);
	assign wait_stall = is_wait && !w_match && !w_expired;
	assign wait_left  = (w_match && w_now == 8'd0) ? 8'd1 : w_now;

	wire [15:0] w_pre_now = w_active ? w_pre : 16'd0;
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			w_active <= 1'b0;
			w_cnt    <= 8'd0;
			w_pre    <= 16'd0;
		end else if (restart) begin
			w_active <= 1'b0;
		end else if (!halt && valid_e) begin
			if (wait_stall && timeout) begin
				w_active <= 1'b1;
				if (w_pre_now == rate_m1) begin
					w_pre <= 16'd0;
					w_cnt <= w_now - 1'b1;
				end else begin
					w_pre <= w_pre_now + 1'b1;
					w_cnt <= w_now;
				end
			end else begin
				w_active <= 1'b0;
			end
		end
	end

	assign stall = delay_stall || wait_stall;
endmodule