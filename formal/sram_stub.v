// Formal model of the IHP 2-port SRAM macro (RM_IHPSG13_2P_512x16_c2_bm_bist), as used by imem.v:
// registered read, write with every mask bit set, a read on a writing port returns the new word
// (as the PDK behavioural model does). One difference on purpose: if one port reads the word the
// other port writes at the same edge, the read data is ANY value (a real SRAM does not promise
// one), so the forwarding in imem.v must cover that case.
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
	reg [15:0] mem [0:511];
	(* anyseq *) wire [15:0] junk_a, junk_b;

	always @(posedge A_CLK) begin
		if (A_MEN && A_WEN) mem[A_ADDR] <= A_DIN;
		if (B_MEN && B_WEN) mem[B_ADDR] <= B_DIN;

		if (A_MEN && A_REN)
			A_DOUT <= A_WEN ? A_DIN
			        : (B_MEN && B_WEN && B_ADDR == A_ADDR) ? junk_a : mem[A_ADDR];
		if (B_MEN && B_REN)
			B_DOUT <= B_WEN ? B_DIN
			        : (A_MEN && A_WEN && A_ADDR == B_ADDR) ? junk_b : mem[B_ADDR];
	end
endmodule
