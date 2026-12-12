// 8-byte FIFO (v3 host FIFOs: one per core and direction, design-notes "Host port").
// A write and a read in the same cycle both happen (a write to a full FIFO is ignored, the writer
// checks full first; a read of an empty one is ignored). Every status output comes from the
// registered count, and the head byte from the registered read pointer, so the cores' stall logic
// only sees flops through one compare.
`default_nettype none

module fifo8 (
	input  wire       clk,
	input  wire       rst_n,
	input  wire       clear,
	input  wire       wr,
	input  wire [7:0] wdata,
	input  wire       rd,
	output wire [7:0] head,     // the oldest byte (valid when !empty)
	output wire       empty,
	output wire       full,
	output wire [3:0] level     // 0-8 bytes
);
	reg [7:0] mem [0:7];
	reg [2:0] wp, rp;
	reg [3:0] cnt;
	assign head  = mem[rp];
	assign empty = cnt == 4'd0;
	assign full  = cnt[3];
	assign level = cnt;
	wire do_wr = wr && !full;
	wire do_rd = rd && !empty;
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			wp <= 3'd0; rp <= 3'd0; cnt <= 4'd0;
		end else if (clear) begin
			wp <= 3'd0; rp <= 3'd0; cnt <= 4'd0;
		end else begin
			if (do_wr) wp <= wp + 3'd1;
			if (do_rd) rp <= rp + 3'd1;
			cnt <= cnt + {3'd0, do_wr} - {3'd0, do_rd};
		end
	end
	// storage has no reset (no async reset on 64 flops): unread entries are never visible
	always @(posedge clk)
		if (do_wr && !clear) mem[wp] <= wdata;
endmodule
