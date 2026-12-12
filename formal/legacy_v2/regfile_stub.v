// Formal stub for register_file (formal/core.sby): every read returns any value, every cycle.
// The core checks are about control flow and timing, so they must hold for any register values;
// this removes 64 bits of state the solver would otherwise track.
`default_nettype none
module register_file (
	input  wire       clk,
	input  wire       rst_n,
	input  wire       wr_en,
	input  wire [2:0] wr_addr,
	input  wire [7:0] wr_data,
	input  wire [2:0] rd_addr1,
	input  wire [2:0] rd_addr2,
	input  wire [2:0] rd_addr3,
	output wire [7:0] rd_data1,
	output wire [7:0] rd_data2,
	output wire [7:0] rd_data3,
	input  wire [2:0] rd_addr_dbg,
	output wire [7:0] rd_data_dbg
);
	(* anyseq *) reg [7:0] a, b, c;
	assign rd_data1 = a;
	assign rd_data2 = b;
	assign rd_data3 = c;
	assign rd_data_dbg = 8'd0;
endmodule
