// Register file (v3): 16 x 16 bits, R0 reads 0. Three read ports for the instruction (Ra, Rb, and
// the Rd field as a source), one for the host's PEEK, one write port. Reset to 0 with the chip
// (RESTART keeps the registers).
`default_nettype none

module regfile (
	input  wire        clk,
	input  wire        rst_n,
	input  wire [3:0]  ra_i, rb_i, rc_i, dbg_i,
	output wire [15:0] ra, rb, rc, dbg,
	input  wire        wr_en,
	input  wire [3:0]  wr_a,
	input  wire [15:0] wr_d
);
	reg [15:0] rf [0:15];       // rf[0] is never written; declared so every index is in range
	assign ra  = (ra_i  == 4'd0) ? 16'd0 : rf[ra_i];
	assign rb  = (rb_i  == 4'd0) ? 16'd0 : rf[rb_i];
	assign rc  = (rc_i  == 4'd0) ? 16'd0 : rf[rc_i];
	assign dbg = (dbg_i == 4'd0) ? 16'd0 : rf[dbg_i];
	integer i;
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			for (i = 0; i < 16; i = i + 1) rf[i] <= 16'd0;
		end else if (wr_en && wr_a != 4'd0) rf[wr_a] <= wr_d;
	end
endmodule
