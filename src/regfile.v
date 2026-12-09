// Register file (v3): 16 x 16 bits, R0 reads 0. Three read ports (Ra, Rb, and the Rd field as a
// source; core.v shares the Rd port with the host's PEEK), one write port. Reset to 0 with the chip
// (RESTART keeps the registers).
//
// Registered write (timing, 2026-12-08): the write request is captured in w_en/w_a/w_d and written
// into the array one cycle later. Reads bypass the pending write, so a program sees exactly what it
// saw with a direct write: the value written at cycle t is read at t + 1. This cuts the slowest
// path in two: decode -> register read -> ALU/stall -> write enable used to end at the enables of all
// 240 register flops in the same cycle; now it ends at 21 flops, and the array write starts from a flop.
`default_nettype none

module regfile (
	input  wire        clk,
	input  wire        rst_n,
	input  wire [3:0]  ra_n, rb_n,    // Ra / Rb of the instruction in execute next cycle
	input  wire [3:0]  rc_i,
	output reg  [15:0] ra, rb,        // registered: Ra / Rb as they will be next cycle
	output wire [15:0] rc,
	input  wire        wr_en,
	input  wire [3:0]  wr_a,
	input  wire [15:0] wr_d
);
	reg [15:0] rf [0:15];       // rf[0] is never written; declared so every index is in range
	reg        w_en;            // a write waiting to go into the array (never to R0)
	reg [3:0]  w_a;
	reg [15:0] w_d;
	// (Written out three times: a function reading w_* and rf would not be re-evaluated by every
	// simulator when only those change.)
	// Ra / Rb are read a cycle early into flops (timing, 2026-12-09): the value of register n next
	// cycle is this cycle's write if it targets n, else the pending write, else the array. The late
	// write data (from the ALU) passes one 2:1 mux; the 16:1 read mux no longer sits in front of the
	// ALU.
	wire        wnow = wr_en && wr_a != 4'd0;
	wire [15:0] ra_next = (ra_n == 4'd0) ? 16'd0 : (wnow && wr_a == ra_n) ? wr_d
	                    : (w_en && w_a == ra_n) ? w_d : rf[ra_n];
	wire [15:0] rb_next = (rb_n == 4'd0) ? 16'd0 : (wnow && wr_a == rb_n) ? wr_d
	                    : (w_en && w_a == rb_n) ? w_d : rf[rb_n];
	assign rc = (rc_i == 4'd0) ? 16'd0 : (w_en && w_a == rc_i) ? w_d : rf[rc_i];
	integer i;
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			for (i = 0; i < 16; i = i + 1) rf[i] <= 16'd0;
			w_en <= 1'b0; w_a <= 4'd0; w_d <= 16'd0; ra <= 16'd0; rb <= 16'd0;
		end else begin
			ra <= ra_next;
			rb <= rb_next;
			if (w_en) rf[w_a] <= w_d;
			w_en <= wr_en && wr_a != 4'd0;
			w_a  <= wr_a;
			w_d  <= wr_d;
		end
	end
endmodule
