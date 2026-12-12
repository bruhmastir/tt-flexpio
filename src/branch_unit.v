// Branch decision (v3): BR (register or immediate, unsigned EQ/NE/LT/GE), BRBIT, DJNZ.
`default_nettype none

module branch_unit (
	input  wire [31:0] ir,
	input  wire        o_bri, o_brbit, o_djnz,
	input  wire [15:0] ra, rb,
	output reg         cond,     // the branch is taken (for BR/BRI/BRBIT/DJNZ)
	output wire [15:0] dec       // Ra - 1 (DJNZ writes it back)
);
	`include "flexpio_isa.vh"
	wire [15:0] cmp_b = o_bri ? {8'd0, ir[16:9]} : rb;
	assign dec = ra - 16'd1;
	always @(*) begin
		if (o_brbit)     cond = ra[ir[16:13]] == ir[21];
		else if (o_djnz) cond = dec != 16'd0;
		else case (ir[22:21])
			COND_EQ: cond = ra == cmp_b;
			COND_NE: cond = ra != cmp_b;
			COND_LT: cond = ra <  cmp_b;
			default: cond = ra >= cmp_b;
		endcase
	end
endmodule
