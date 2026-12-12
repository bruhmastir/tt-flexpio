// Stall unit (v3): DELAY and WAIT, which hold the instruction in execute.
//   DELAY N (field = N - 1): counts down from the field; done when the count reaches 0 (N cycles).
//   WAIT: until (pins of group G & mask) == (pattern & mask), or, with a timeout, until Rt periods
//   of the core's RATE clock pass (a timed-out WAIT takes Rt * N + 1 cycles). w_left is written back
//   to Rt: the periods left, at least 1 after a match, 0 only after a timeout.
// Halt (exec = 0) freezes both counts; restart clears them.
`default_nettype none

module stall_unit (
	input  wire        clk,
	input  wire        rst_n,
	input  wire        restart,
	input  wire        exec,        // the instruction is in execute and the core runs
	input  wire [31:0] ir,
	input  wire        o_delay, o_wt, o_waiti,
	input  wire [7:0]  gpins,       // the pins of group G
	input  wire [15:0] ra, rb, rc,  // pattern, mask, Rt (register forms)
	input  wire [15:0] rate_m1,     // N - 1 of the serial unit
	output wire        d_stall,
	output wire        w_stall,
	output wire        w_to,        // WAIT with a timeout: Rt is written back
	output wire [15:0] w_left
);
	reg         d_active;
	reg  [15:0] d_cnt;
	wire [15:0] d_now = d_active ? d_cnt : ir[15:0];
	assign d_stall = o_delay && d_now != 16'd0;

	wire [7:0]  w_pat  = o_waiti ? ir[18:11] : ra[7:0];
	wire [7:0]  w_mask = o_waiti ? ir[10:3]  : rb[7:0];
	assign      w_to   = ir[2];
	reg         w_active;
	reg  [15:0] w_cnt, w_pre;
	wire        w_match   = (gpins & w_mask) == (w_pat & w_mask);
	wire [15:0] w_now     = w_active ? w_cnt : rc;
	wire        w_expired = w_to && w_now == 16'd0;
	assign      w_stall   = o_wt && !w_match && !w_expired;
	assign      w_left    = (w_match && w_now == 16'd0) ? 16'd1 : w_now;
	wire [15:0] w_pre_now = w_active ? w_pre : 16'd0;

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			d_active <= 1'b0; d_cnt <= 16'd0;
			w_active <= 1'b0; w_cnt <= 16'd0; w_pre <= 16'd0;
		end else if (restart) begin
			d_active <= 1'b0;
			w_active <= 1'b0;
		end else if (exec) begin
			if (d_stall) begin d_active <= 1'b1; d_cnt <= d_now - 16'd1; end
			else d_active <= 1'b0;
			if (w_stall && w_to) begin
				w_active <= 1'b1;
				if (w_pre_now == rate_m1) begin w_pre <= 16'd0; w_cnt <= w_now - 16'd1; end
				else begin w_pre <= w_pre_now + 16'd1; w_cnt <= w_now; end
			end else w_active <= 1'b0;
		end
	end
endmodule
