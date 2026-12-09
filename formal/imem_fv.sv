// Formal check of one core's instruction memory (src/imem.v) against a reference word, for ANY
// fetch addresses and ANY CSTOREs (both cores) and host writes:
//   1. every fetch returns the word as written so far, including a write to the fetched word in
//      the same cycle (forwarded: the macro alone would return any value);
//   2. port B order: core 0's CSTORE beats core 1's, which beats the host; a CSTORE pair into this
//      memory raises both collision flags; the host is acked only when no CSTORE takes the port.
// One word address fa (any, fixed) is tracked. Bounded check (bmc).
`default_nettype none

module imem_fv (
	input wire        clk,
	input wire [8:0]  fetch_addr,
	input wire [1:0]  cs_we,
	input wire [5:0]  cs_core,
	input wire [17:0] cs_addr,
	input wire [63:0] cs_data,
	input wire        host_wr,
	input wire [8:0]  host_addr,
	input wire [31:0] host_data
);
	reg init = 1'b1;
	always @(posedge clk) init <= 1'b0;
	wire rst_n = !init;

	wire [31:0] fetch_data;
	wire [1:0]  collision;
	wire        host_ack;
	imem #(.ID(3'd1)) dut (.clk(clk), .rst_n(rst_n), .fetch_addr(fetch_addr), .fetch_data(fetch_data),
		.cs_we(cs_we), .cs_core(cs_core), .cs_addr(cs_addr), .cs_data(cs_data), .collision(collision),
		.host_wr(host_wr), .host_addr(host_addr), .host_data(host_data), .host_ack(host_ack), .host_rd(1'b0), .host_raddr(9'd0), .host_rd_ack(), .rd_data());

	(* anyconst *) wire [8:0] fa;
	always @(*) begin
		assume (fetch_addr[8:2] == 0 && cs_addr[8:2] == 0 && cs_addr[17:11] == 0 && host_addr[8:2] == 0);
		if (init) assume (cs_we == 0 && !host_wr);
	end
	assume property (fa[8:2] == 0);

	wire c0 = cs_we[0] && cs_core[2:0] == 3'd1;
	wire c1 = cs_we[1] && cs_core[5:3] == 3'd1;
	wire w_c0 = c0 && cs_addr[8:0] == fa;
	wire w_c1 = !c0 && c1 && cs_addr[17:9] == fa;
	wire w_h  = host_ack && host_addr == fa;

	reg [31:0] ref_w;
	reg        known = 1'b0;
	always @(posedge clk) begin
		if (w_c0)      ref_w <= cs_data[31:0];
		else if (w_c1) ref_w <= cs_data[63:32];
		else if (w_h)  ref_w <= host_data;
		if (w_c0 || w_c1 || w_h) known <= 1'b1;
	end
	// A fetch issued this cycle shows its word next cycle: the reference after this cycle's write
	reg chk = 1'b0;
	always @(posedge clk) chk <= rst_n && fetch_addr == fa && (known || w_c0 || w_c1 || w_h);

	always @(*) if (rst_n) begin
		if (chk) assert (fetch_data == ref_w);
		assert (host_ack == (host_wr && !c0 && !c1));
		assert (collision == {2{c0 && c1}});
	end

	always @(*) if (rst_n) begin
		cover (chk);
	end
endmodule
