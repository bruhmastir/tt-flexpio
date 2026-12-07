// ALU (v3): 16 bits, op [3:0] of ALU / ALUI (src/flexpio_isa.vh). Shifts and rotates by the low
// 4 bits of b. Unary ops ignore b. Ops E-F are reserved: wr = 0 (no register write).
`default_nettype none

module alu (
	input  wire [3:0]  op,
	input  wire [15:0] a,
	input  wire [15:0] b,
	output reg  [15:0] y,
	output wire        wr
);
	`include "flexpio_isa.vh"
	wire [3:0] sh = b[3:0];
	integer k;
	always @(*) begin
		y = 16'd0;
		case (op)
			ALU_ADD:   y = a + b;
			ALU_SUB:   y = a - b;
			ALU_AND:   y = a & b;
			ALU_OR:    y = a | b;
			ALU_XOR:   y = a ^ b;
			ALU_SHL:   y = a << sh;
			ALU_SHR:   y = a >> sh;
			ALU_ROL:   y = (a << sh) | (a >> (5'd16 - {1'b0, sh}));
			ALU_ROR:   y = (a >> sh) | (a << (5'd16 - {1'b0, sh}));
			ALU_NOT:   y = ~a;
			ALU_SWAP:  y = {a[7:0], a[15:8]};
			ALU_BREV:  for (k = 0; k < 16; k = k + 1) y[k] = a[15 - k];
			ALU_PAR:   y = {15'd0, ^a};
			ALU_BREVB: for (k = 0; k < 16; k = k + 1) y[k] = a[(k & 8) | (7 - (k & 7))];
			default:   y = 16'd0;
		endcase
	end
	assign wr = op <= ALU_BREVB;
endmodule
