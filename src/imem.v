// One core's instruction memory (v3): RM_IHPSG13_2P_512x32_c2_bm_bist.
//   Port A: the core's fetch only (reads every cycle).
//   Port B: CSTORE from either core and the host's WRITE_IMEM. Cores win, core 0 first; the host
//           waits (host_wr stays pending until host_ack). Two CSTOREs into this memory in one
//           cycle: core 0's lands, core 1's is dropped and both collision flags are set.
//   A port A fetch of the word port B writes in the same cycle gets the new word (forwarded), as in
//   v2: the macro does not handle that cross-port case.
// READ_IMEM: the host reads through port B when no core or host write uses it (host_rd_ack); the
// word is on rd_data the cycle after the ack.
`default_nettype none

module imem #(
	parameter [2:0] ID = 3'd0
) (
	input  wire        clk,
	input  wire        rst_n,
	input  wire [8:0]  fetch_addr,
	output wire [31:0] fetch_data,
	input  wire [1:0]  cs_we,         // CSTORE from core 0 / core 1
	input  wire [5:0]  cs_core,
	input  wire [17:0] cs_addr,
	input  wire [63:0] cs_data,
	output wire [1:0]  collision,     // pulse, per core
	input  wire        host_wr,
	input  wire [8:0]  host_addr,
	input  wire [31:0] host_data,
	output wire        host_ack,
	input  wire        host_rd,
	input  wire [8:0]  host_raddr,
	output wire        host_rd_ack,
	output wire [31:0] rd_data
);
	wire c0 = cs_we[0] && cs_core[2:0] == ID;
	wire c1 = cs_we[1] && cs_core[5:3] == ID;
	assign collision = {c0 && c1, c0 && c1};
	assign host_ack  = host_wr && !c0 && !c1;
	assign host_rd_ack = host_rd && !c0 && !c1 && !host_wr;
	wire        b_we   = c0 || c1 || host_wr;
	wire [8:0]  b_addr = c0 ? cs_addr[8:0]  : c1 ? cs_addr[17:9]  : host_wr ? host_addr : host_raddr;
	wire [31:0] b_din  = c0 ? cs_data[31:0] : c1 ? cs_data[63:32] : host_data;

	reg        fwd_q;
	reg [31:0] fwd_d;
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin fwd_q <= 1'b0; fwd_d <= 32'd0; end
		else begin
			fwd_q <= b_we && b_addr == fetch_addr;
			fwd_d <= b_din;
		end
	end
	wire [31:0] dout_a;
	assign fetch_data = fwd_q ? fwd_d : dout_a;

	wire lo, hi;     // shared tie cells for the unused macro pins (tie.v)
	tie u_tie (.lo(lo), .hi(hi));
	RM_IHPSG13_2P_512x32_c2_bm_bist u_sram (
		.A_CLK(clk), .A_MEN(hi), .A_WEN(lo), .A_REN(hi), .A_ADDR(fetch_addr),
		.A_DIN({32{lo}}), .A_DLY(hi), .A_DOUT(dout_a), .A_BM({32{lo}}),
		.A_BIST_CLK(lo), .A_BIST_EN(lo), .A_BIST_MEN(lo), .A_BIST_WEN(lo),
		.A_BIST_REN(lo), .A_BIST_ADDR({9{lo}}), .A_BIST_DIN({32{lo}}), .A_BIST_BM({32{lo}}),
		.B_CLK(clk), .B_MEN(hi), .B_WEN(b_we), .B_REN(host_rd_ack), .B_ADDR(b_addr),
		.B_DIN(b_din), .B_DLY(hi), .B_DOUT(rd_data), .B_BM({32{hi}}),
		.B_BIST_CLK(lo), .B_BIST_EN(lo), .B_BIST_MEN(lo), .B_BIST_WEN(lo),
		.B_BIST_REN(lo), .B_BIST_ADDR({9{lo}}), .B_BIST_DIN({32{lo}}), .B_BIST_BM({32{lo}})
	);
endmodule
