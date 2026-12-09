// Formal check of the shared data memory (src/dmem.v) against a reference byte, for ANY
// sequence of core and host requests:
//   1. no write is ever lost and 2. every read (core 0, core 1, host) returns the reference value of the byte after the writes
//      of the cycle it was issued in (a read of a byte the other core writes in that cycle sees
//      the new value);
//   3. the collision flag is raised exactly when both cores write the same byte in one cycle,
//      and then core 0's byte wins.
// The SRAM model (sram_stub.v) returns ANY value where the real macro promises nothing.
// One byte address fa is tracked (any, fixed); every byte is covered because fa is arbitrary.
// A lost write shows up as a later read of fa returning something else, so (1) is checked through
// the reads. Bounded check (bmc, depth in dmem.sby): yosys cannot reach into the SRAM model for
// the invariant an unbounded proof would need.
`default_nettype none

module dmem_fv (
	input wire        clk,
	input wire [1:0]  rd, wr, word,
	input wire [21:0] addr,
	input wire [31:0] wdata,
	input wire        host_rd, host_wr,
	input wire [10:0] host_addr,
	input wire [7:0]  host_wdata
);
	reg init = 1'b1;
	always @(posedge clk) init <= 1'b0;
	wire rst_n = !init;

	wire [31:0] rdata;
	wire [1:0]  collision;
	wire        host_ack;
	wire [7:0]  host_rdata;
	dmem dut (.clk(clk), .rst_n(rst_n), .rd(rd), .wr_req(wr), .wprot(8'hFF), .wp_fault(), .addr(addr), .word(word), .wdata(wdata),
		.rdata(rdata), .collision(collision), .host_rd(host_rd), .host_wr(host_wr),
		.host_addr(host_addr), .host_wdata(host_wdata), .host_ack(host_ack), .host_rdata(host_rdata));

	(* anyconst *) wire [9:0] fa;
	always @(*) begin
		assume (!(rd[0] && wr[0]) && !(rd[1] && wr[1]));   // a core reads or writes, never both
		assume (!(host_rd && host_wr));
		// 8 bytes (4 words) are enough: see sram_stub.v
		assume (addr[10:3] == 0 && addr[21:14] == 0 && host_addr[10:3] == 0);
		if (init) assume (rd == 0 && wr == 0 && !host_rd && !host_wr);
	end

	// Does access c cover fa, and which byte of its data is fa's?
	function covers(input [9:0] a, input w);
		covers = w ? (a[9:1] == fa[9:1]) : (a == fa);
	endfunction
	function [7:0] lane(input [15:0] d, input [9:0] a, input w);
		lane = w ? (fa[0] ? d[15:8] : d[7:0]) : d[7:0];
	endfunction
	wire [9:0] a0 = addr[9:0], a1 = addr[20:11];
	wire w0 = wr[0] && covers(a0, word[0]);
	wire w1 = wr[1] && covers(a1, word[1]);
	wire hw = host_ack && host_wr && host_addr[9:0] == fa;
	wire [7:0] v0 = lane(wdata[15:0], a0, word[0]);
	wire [7:0] v1 = lane(wdata[31:16], a1, word[1]);

	reg [7:0] ref_b;
	reg       known = 1'b0;          // the byte has been written at least once (before: any value)
	wire [7:0] ref_next = w0 ? v0 : w1 ? v1 : hw ? host_wdata : ref_b;
	always @(posedge clk) begin
		if (w0 || w1 || hw) known <= 1'b1;
		ref_b <= ref_next;
	end

	// Reads issued this cycle, checked next cycle
	reg r0_q = 0, r1_q = 0, rh_q = 0, r0_hi, r1_hi, r0_w, r1_w;
	always @(posedge clk) begin
		r0_q <= rd[0] && covers(a0, word[0]) && (known || w0 || w1 || hw);
		r1_q <= rd[1] && covers(a1, word[1]) && (known || w0 || w1 || hw);
		rh_q <= host_ack && host_rd && host_addr[9:0] == fa && (known || w0 || w1 || hw);
		r0_hi <= fa[0]; r1_hi <= fa[0]; r0_w <= word[0]; r1_w <= word[1];
	end
	// dmem returns, for a byte read, the word containing it (the core picks the byte): check that
	// byte lane of the word
	wire [7:0] got0_b = r0_hi ? rdata[15:8]  : rdata[7:0];
	wire [7:0] got1_b = r1_hi ? rdata[31:24] : rdata[23:16];

	always @(*) begin
		if (rst_n) begin
			if (r0_q) assert (got0_b == ref_b);
			if (r1_q) assert (got1_b == ref_b);
			if (rh_q) assert (host_rdata == ref_b);
			assert (collision[0] == collision[1]);
			if (wr[0] && wr[1] && covers(a0, word[0]) && covers(a1, word[1])) assert (collision[0]);
		end
	end

	// Reachability: the redirected read, a merge, a host read while core 0 reads
	reg x1_q = 0, rd0_q = 0;
	always @(posedge clk) begin
		x1_q  <= rd[1] && wr[0] && a0[9:1] == a1[9:1];
		rd0_q <= rd[0];
	end
	always @(*) if (rst_n) begin
		cover (r1_q && x1_q);
		cover (wr[0] && wr[1] && a0[9:1] == a1[9:1] && a0[0] != a1[0] && !word[0] && !word[1]);
		cover (rh_q && rd0_q);
	end
endmodule
