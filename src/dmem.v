// Shared data memory (v3): 1 KB in one RM_IHPSG13_2P_512x16_c2_bm_bist (AW = 10) or 2 KB in one
// RM_IHPSG13_2P_1024x16_c2_bm_bist (AW = 11), 16-bit words.
// Port A = core 0, port B = core 1; the host uses a port whose core is idle in that cycle.
// Byte and 16-bit word access: a byte write uses the macro's bit mask, a word access ignores bit 0.
//
// The macro does not handle two ports touching one word in the same cycle. The rules (all compare
// word addresses, addr[AW-1:1]):
//   - Two core writes to one word: merged into one write on port A (both byte masks); if they
//     write the same byte, core 0's byte wins and both cores' collision flags are set.
//   - A core read of a word the other port writes in the same cycle: the read is done on the
//     WRITING port instead, with read and write together (the macro then returns the new word,
//     "write-through"). Source: the IHP behavioural model used by every simulation and formal
//     check (RM_IHPSG13_2P_core_behavioral_bm_bist_ideal.v: with WEN and REN both set, DOUT gets
//     the merged word); no datasheet statement was found, so this is an assumption about the
//     silicon. The reader gets the word including the other core's write.
//     This replaces the write buffers of the spec draft (docs/v3-overnight-log.md, decision N2).
//   - The host waits while either core touches the same word, or while its port's core is busy.
// No core ever waits for the memory, and no write is lost.
`default_nettype none

module dmem #(
	parameter AW = 10              // byte address bits: 10 = 1 KB (2P_512x16), 11 = 2 KB (2P_1024x16)
) (
	input  wire        clk,
	input  wire        rst_n,
	input  wire [1:0]  rd,             // per core
	input  wire [1:0]  wr_req,         // STORE, before the write-protect check
	input  wire [21:0] addr,           // 11-bit byte address per core (the low AW bits are used)
	input  wire [1:0]  word,
	input  wire [31:0] wdata,          // 16 bits per core (byte access: [7:0])
	output wire [31:0] rdata,          // the word read in the previous cycle, per core
	output wire [1:0]  collision,      // pulse, per core
	input  wire [7:0]  wprot,          // config 0x07: bit 4i + q = core i may write quarter q
	output wire [1:0]  wp_fault,       // pulse: a STORE into a protected quarter was dropped
	input  wire        host_rd,
	input  wire        host_wr,
	input  wire [10:0] host_addr,
	input  wire [7:0]  host_wdata,
	output wire        host_ack,       // the host's access happens this cycle
	output wire [7:0]  host_rdata      // the byte, in the cycle after a host_rd was acked
);
	localparam WA = AW - 1;            // word address bits
	// Write protection: a STORE into a quarter its core may not write is dropped (and flagged).
	// The quarter is the top 2 address bits; the mask comes from config flops.
	wire [1:0] q0 = addr[AW-1:AW-2], q1 = addr[11+AW-1:11+AW-2];
	wire       ok0 = wprot[{1'b0, q0}], ok1 = wprot[{1'b1, q1}];
	wire [1:0] wr = wr_req & {ok1, ok0};
	assign wp_fault = wr_req & ~{ok1, ok0};
	wire [WA-1:0] wa0 = addr[AW-1:1], wa1 = addr[11+AW-1:12];
	wire [15:0] bm0 = word[0] ? 16'hFFFF : addr[0]  ? 16'hFF00 : 16'h00FF;
	wire [15:0] bm1 = word[1] ? 16'hFFFF : addr[11] ? 16'hFF00 : 16'h00FF;
	wire [15:0] d0  = word[0] ? wdata[15:0]  : {wdata[7:0],   wdata[7:0]};
	wire [15:0] d1  = word[1] ? wdata[31:16] : {wdata[23:16], wdata[23:16]};

	wire same  = wa0 == wa1;
	wire merge = wr[0] && wr[1] && same;
	assign collision = {2{merge && |(bm0 & bm1)}};
	wire x0 = rd[0] && wr[1] && same;      // core 0 reads the word core 1 writes: read it on port B
	wire x1 = rd[1] && wr[0] && same;      // core 1 reads the word core 0 writes: read it on port A

	// Host: a port whose core is idle, and no core touching the same word
	wire       busy0 = rd[0] || wr[0], busy1 = rd[1] || wr[1];
	wire [WA-1:0] hwa = host_addr[AW-1:1];
	wire       hclash = (busy0 && wa0 == hwa) || (busy1 && wa1 == hwa);
	wire       h_req  = (host_rd || host_wr) && !hclash;
	wire       hA     = h_req && !busy0;
	wire       hB     = h_req && busy0 && !busy1;
	assign host_ack   = hA || hB;
	wire [15:0] hbm   = host_addr[0] ? 16'hFF00 : 16'h00FF;
	wire [15:0] hd    = {host_wdata, host_wdata};

	// Port A
	wire        a_wen  = wr[0] || merge || (hA && host_wr);
	wire        a_ren  = (rd[0] && !x0) || x1 || (hA && host_rd);
	wire [WA-1:0] a_addr = hA ? hwa : wa0;
	wire [15:0] a_bm   = hA ? hbm : merge ? (bm0 | bm1) : bm0;
	wire [15:0] a_din  = hA ? hd  : merge ? ((d0 & bm0) | (d1 & bm1 & ~bm0)) : d0;
	// Port B
	wire        b_wen  = (wr[1] && !merge) || (hB && host_wr);
	wire        b_ren  = (rd[1] && !x1) || x0 || (hB && host_rd);
	wire [WA-1:0] b_addr = hB ? hwa : wa1;
	wire [15:0] b_bm   = hB ? hbm : bm1;
	wire [15:0] b_din  = hB ? hd  : d1;

	// Who gets which port's output in the next cycle
	reg s0, s1, sh, hhi;
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin s0 <= 1'b0; s1 <= 1'b1; sh <= 1'b0; hhi <= 1'b0; end
		else begin
			if (rd[0]) s0 <= x0;               // 0: port A, 1: port B
			if (rd[1]) s1 <= !x1;
			if (hA || hB) begin sh <= hB; hhi <= host_addr[0]; end
		end
	end
	wire [15:0] qa, qb;
	assign rdata[15:0]  = s0 ? qb : qa;
	assign rdata[31:16] = s1 ? qb : qa;
	wire [15:0] hq = sh ? qb : qa;
	assign host_rdata = hhi ? hq[15:8] : hq[7:0];

	wire lo, hi;     // shared tie cells for the unused macro pins (tie.v)
	tie u_tie (.lo(lo), .hi(hi));
	generate if (AW == 11) begin : g_2k
		RM_IHPSG13_2P_1024x16_c2_bm_bist u_sram (
			.A_CLK(clk), .A_MEN(hi), .A_WEN(a_wen), .A_REN(a_ren), .A_ADDR(a_addr),
			.A_DIN(a_din), .A_DLY(hi), .A_DOUT(qa), .A_BM(a_bm),
			.A_BIST_CLK(lo), .A_BIST_EN(lo), .A_BIST_MEN(lo), .A_BIST_WEN(lo),
			.A_BIST_REN(lo), .A_BIST_ADDR({WA{lo}}), .A_BIST_DIN({16{lo}}), .A_BIST_BM({16{lo}}),
			.B_CLK(clk), .B_MEN(hi), .B_WEN(b_wen), .B_REN(b_ren), .B_ADDR(b_addr),
			.B_DIN(b_din), .B_DLY(hi), .B_DOUT(qb), .B_BM(b_bm),
			.B_BIST_CLK(lo), .B_BIST_EN(lo), .B_BIST_MEN(lo), .B_BIST_WEN(lo),
			.B_BIST_REN(lo), .B_BIST_ADDR({WA{lo}}), .B_BIST_DIN({16{lo}}), .B_BIST_BM({16{lo}})
		);
	end else begin : g_1k
		RM_IHPSG13_2P_512x16_c2_bm_bist u_sram (
			.A_CLK(clk), .A_MEN(hi), .A_WEN(a_wen), .A_REN(a_ren), .A_ADDR(a_addr),
			.A_DIN(a_din), .A_DLY(hi), .A_DOUT(qa), .A_BM(a_bm),
			.A_BIST_CLK(lo), .A_BIST_EN(lo), .A_BIST_MEN(lo), .A_BIST_WEN(lo),
			.A_BIST_REN(lo), .A_BIST_ADDR({WA{lo}}), .A_BIST_DIN({16{lo}}), .A_BIST_BM({16{lo}}),
			.B_CLK(clk), .B_MEN(hi), .B_WEN(b_wen), .B_REN(b_ren), .B_ADDR(b_addr),
			.B_DIN(b_din), .B_DLY(hi), .B_DOUT(qb), .B_BM(b_bm),
			.B_BIST_CLK(lo), .B_BIST_EN(lo), .B_BIST_MEN(lo), .B_BIST_WEN(lo),
			.B_BIST_REN(lo), .B_BIST_ADDR({WA{lo}}), .B_BIST_DIN({16{lo}}), .B_BIST_BM({16{lo}})
		);
	end endgenerate
endmodule
