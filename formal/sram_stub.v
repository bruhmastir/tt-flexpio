// Formal model of the IHP 2-port SRAM macro RM_IHPSG13_2P_512x16_c2_bm_bist, as dmem.v uses it:
// registered read, bit-masked write, and a read on a writing port returns the new word
// (write-through: old bits outside the mask, new bits inside), as the PDK behavioural model does.
// Where the macro promises nothing, the model gives ANY value:
//   - a read of the word the OTHER port writes at the same edge;
//   - two ports writing one word at the same edge (the memory word becomes any value).
// dmem.v must avoid or cover both.
// Size: the model keeps 4 words (addresses 0-3). dmem.v only compares addresses for equality and
// uses bit 0 for the byte, so the harness (dmem_fv.sv) restricts every address to that range
// without losing a case; it keeps the solver fast.
`default_nettype none

module RM_IHPSG13_2P_512x16_c2_bm_bist (
	input  wire        A_CLK, A_MEN, A_WEN, A_REN, A_DLY,
	input  wire [8:0]  A_ADDR,
	input  wire [15:0] A_DIN, A_BM,
	output reg  [15:0] A_DOUT,
	input  wire        A_BIST_CLK, A_BIST_EN, A_BIST_MEN, A_BIST_WEN, A_BIST_REN,
	input  wire [8:0]  A_BIST_ADDR,
	input  wire [15:0] A_BIST_DIN, A_BIST_BM,
	input  wire        B_CLK, B_MEN, B_WEN, B_REN, B_DLY,
	input  wire [8:0]  B_ADDR,
	input  wire [15:0] B_DIN, B_BM,
	output reg  [15:0] B_DOUT,
	input  wire        B_BIST_CLK, B_BIST_EN, B_BIST_MEN, B_BIST_WEN, B_BIST_REN,
	input  wire [8:0]  B_BIST_ADDR,
	input  wire [15:0] B_BIST_DIN, B_BIST_BM
);
	reg [15:0] mem [0:3];
	(* anyseq *) wire [15:0] junk_a, junk_b, junk_m;
	wire wa = A_MEN && A_WEN, wb = B_MEN && B_WEN;
	wire [1:0] aa = A_ADDR[1:0], ab = B_ADDR[1:0];
	wire [15:0] new_a = (mem[aa] & ~A_BM) | (A_DIN & A_BM);
	wire [15:0] new_b = (mem[ab] & ~B_BM) | (B_DIN & B_BM);

	always @(posedge A_CLK) begin
		if (wa && wb && aa == ab) mem[aa] <= junk_m;
		else begin
			if (wa) mem[aa] <= new_a;
			if (wb) mem[ab] <= new_b;
		end
		if (A_MEN && A_REN)
			A_DOUT <= (wb && ab == aa) ? junk_a : wa ? new_a : mem[aa];
		if (B_MEN && B_REN)
			B_DOUT <= (wa && aa == ab) ? junk_b : wb ? new_b : mem[ab];
	end
endmodule
