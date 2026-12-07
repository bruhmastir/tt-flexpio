// Formal stub for serial_unit (formal/core.sby): an OUT_S or IN_S stalls for any number of
// cycles, nothing else ever stalls on it, and the received byte and pin overrides are any value.
// That allows every timing the real unit has (and more), so the control-flow checks still hold
// for the real one; it removes the 16-bit counters the solver would otherwise track.
`default_nettype none
module serial_unit (
	input  wire        clk,
	input  wire        rst_n,
	input  wire        halt,
	input  wire        restart,
	input  wire        is_rate,
	input  wire [15:0] rate_val,
	input  wire        is_out_s,
	input  wire        is_in_s,
	input  wire [2:0]  target_pin,
	input  wire [2:0]  bit_count,
	input  wire [1:0]  flags,
	input  wire [7:0]  tx_data,
	input  wire [7:0]  pins,
	output wire        stall,
	output wire        busy,
	output wire [15:0] rate_m1_o,
	output wire [7:0]  rx_data,
	output wire [7:0]  alt_sel,
	output wire [7:0]  alt_out,
	output wire [7:0]  alt_oe
);
	(* anyseq *) reg       st;
	(* anyseq *) reg [7:0] rx, sel, out, oe;
	(* anyconst *) reg [15:0] rate;
	assign rate_m1_o = rate;
	assign stall   = (is_out_s || is_in_s) && st;
	assign busy    = 1'b0;
	assign rx_data = rx;
	assign alt_sel = sel;
	assign alt_out = out;
	assign alt_oe  = oe;
endmodule
