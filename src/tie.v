// One tie-low and one tie-high cell per macro, shared by all its unused pins (BIST, delay, unused
// port inputs). Without this, synthesis and the resizer put one tie cell next to every such pin:
// about 600 cells and wires crowding the macros' pin edges, where v3's global routing overflowed.
// The flow defines FLEXPIO_TIE_CELLS (config.json VERILOG_DEFINES) and turns off
// DESIGN_REPAIR_TIE_FANOUT so the shared nets are kept; simulation and formal see plain constants.
`default_nettype none

module tie (
	output wire lo,
	output wire hi
);
`ifdef FLEXPIO_TIE_CELLS
	(* keep *) sg13cmos5l_tielo u_lo (.L_LO(lo));
	(* keep *) sg13cmos5l_tiehi u_hi (.L_HI(hi));
`else
	assign lo = 1'b0;
	assign hi = 1'b1;
`endif
endmodule
