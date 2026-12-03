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
	
	// Stall while a WAIT is on the decoder and the condition is not met
	assign wait_stall = is_wait && ((pins & mask) != (pattern & mask));

	assign stall = delay_stall || wait_stall;
endmodule