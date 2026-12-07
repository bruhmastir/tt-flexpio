// One core's instruction memory (v3): RM_IHPSG13_2P_512x32_c2_bm_bist.
//   Port A: the core's fetch only (reads every cycle).
//   Port B: CSTORE from either core and the host's WRITE_IMEM. Cores win, core 0 first; the host
//           waits (host_wr stays pending until host_ack). Two CSTOREs into this memory in one
//           cycle: core 0's lands, core 1's is dropped and both collision flags are set.
//   A port A fetch of the word port B writes in the same cycle gets the new word (forwarded), as in
//   v2: the macro does not handle that cross-port case.
// Deferred hook (READ_IMEM): port B read data, rd_data, is wired out for the host's read mux.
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
	output wire [31:0] rd_data
);
	wire c0 = cs_we[0] && cs_core[2:0] == ID;
	wire c1 = cs_we[1] && cs_core[5:3] == ID;
	assign collision = {c0 && c1, c0 && c1};
	assign host_ack  = host_wr && !c0 && !c1;
	wire        b_we   = c0 || c1 || host_wr;
	wire [8:0]  b_addr = c0 ? cs_addr[8:0]  : c1 ? cs_addr[17:9]  : host_addr;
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

	RM_IHPSG13_2P_512x32_c2_bm_bist u_sram (
		.A_CLK(clk), .A_MEN(1'b1), .A_WEN(1'b0), .A_REN(1'b1), .A_ADDR(fetch_addr),
		.A_DIN(32'd0), .A_DLY(1'b1), .A_DOUT(dout_a), .A_BM(32'd0),
		.A_BIST_CLK(1'b0), .A_BIST_EN(1'b0), .A_BIST_MEN(1'b0), .A_BIST_WEN(1'b0),
		.A_BIST_REN(1'b0), .A_BIST_ADDR(9'd0), .A_BIST_DIN(32'd0), .A_BIST_BM(32'd0),
		.B_CLK(clk), .B_MEN(1'b1), .B_WEN(b_we), .B_REN(1'b0), .B_ADDR(b_addr),
		.B_DIN(b_din), .B_DLY(1'b1), .B_DOUT(rd_data), .B_BM(32'hFFFFFFFF),
		.B_BIST_CLK(1'b0), .B_BIST_EN(1'b0), .B_BIST_MEN(1'b0), .B_BIST_WEN(1'b0),
		.B_BIST_REN(1'b0), .B_BIST_ADDR(9'd0), .B_BIST_DIN(32'd0), .B_BIST_BM(32'd0)
	);
endmodule
