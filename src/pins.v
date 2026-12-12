// Pin controller (v3): the one place that decides what uio[7:0] and uo[6:0] drive.
// Spec: docs/design-notes.md, v3 "Pins" (decisions 7, 13 and 14).
//
// Owners: every pin of group 0 (uio, 8 pins) and group 1 (uo[6:0], 7 pins) is FREE or owned by one
// core (owner bit + free bit; 2 cores). Reset: all free.
//   - PINOWN CLAIM takes the masked pins that were free (or already the core's) at the start of the
//     cycle; both cores claiming one free pin in one cycle: core 0 gets it. FREE releases only the
//     core's own pins. own_held = the pins of the group the core holds afterwards (PINOWN's Rd).
//   - The host writes the owner and free registers (config 0x00-0x03) directly; it wins over a
//     PINOWN in the same cycle.
//   - A free uio pin is high-Z; a free uo pin holds its level.
// Writes: OUT_P / OUT_I set the masked pins the core owns; a masked pin it does not own (free, the
// other core's, uo[7]) is skipped and sets the core's pin-fault flag. The mode acts on the core's
// own unselected pins of that group and never faults. Side-set (2 pins from the core's base) and
// the serial unit's pins follow the same rule as masked pins. Side-set wins over OUT_P/OUT_I on the
// same pin in the same cycle; the serial unit's drive wins at the pad while it runs.
// Halted core: its uio pins are released at the pads (state kept); its uo pins keep their level.
`default_nettype none

module pins (
	input  wire        clk,
	input  wire        rst_n,
	input  wire [1:0]  halted,

	// Per core c: [c*W +: W]
	input  wire [1:0]  out_we,
	input  wire [3:0]  out_g,
	input  wire [15:0] out_val,
	input  wire [15:0] out_mask,
	input  wire [3:0]  out_mode,
	input  wire [1:0]  ss_we,
	input  wire [3:0]  ss_val,
	input  wire [9:0]  ss_base,      // 5-bit pin number per core (config 0x04 / 0x05)
	input  wire [1:0]  own_we,
	input  wire [3:0]  own_g,
	input  wire [15:0] own_mask,
	input  wire [1:0]  own_free,
	output wire [15:0] own_held,
	input  wire [31:0] alt_sel,      // pins 0-15 per core
	input  wire [31:0] alt_out,
	output wire [1:0]  fault,        // pulse: a write to a pin the core does not own

	// Host config writes
	input  wire        cfg_we,
	input  wire [1:0]  cfg_reg,      // 0 uio owners, 1 uio free, 2 uo owners, 3 uo free
	input  wire [7:0]  cfg_data,
	output wire [7:0]  uio_owner_q, uio_free_q,
	output wire [6:0]  uo_owner_q,  uo_free_q,

	// Pads
	output wire [7:0]  uio_out,
	output wire [7:0]  uio_oe,
	output wire [6:0]  uo_out,
	output wire [6:0]  uo_level      // uo as programs read it (the level, before the serial override)
);
	`include "flexpio_isa.vh"

	reg [7:0] o0, f0;        // uio owner / free
	reg [6:0] o1, f1;        // uo owner / free
	reg [7:0] uio_r, oe_r;
	reg [6:0] uo_r;
	assign uio_owner_q = o0; assign uio_free_q = f0;
	assign uo_owner_q  = o1; assign uo_free_q  = f1;

	// Pins core c owns now, as a 16-bit vector (bits 0-7 uio, 8-14 uo, 15 = uo[7]: never)
	wire [15:0] owned0 = {1'b0, ~f1 & ~o1, ~f0 & ~o0};
	wire [15:0] owned1 = {1'b0, ~f1 &  o1, ~f0 &  o0};

	// ---- PINOWN ----
	function [7:0] grp_vec(input [1:0] g, input [15:0] v);
		grp_vec = g == G_UIO ? v[7:0] : g == G_UO ? {1'b0, v[14:8]} : 8'd0;
	endfunction
	// Per group, the pins each core claims / frees this cycle (owners at the start of the cycle)
	wire [7:0] m0 = own_mask[7:0], m1 = own_mask[15:8];
	wire [7:0] free_now0 = f0, free_now1 = {1'b1, f1};     // uo[7] counts as not free and not owned
	wire c0_uio = own_we[0] && own_g[1:0] == G_UIO, c0_uo = own_we[0] && own_g[1:0] == G_UO;
	wire c1_uio = own_we[1] && own_g[3:2] == G_UIO, c1_uo = own_we[1] && own_g[3:2] == G_UO;
	// core 0
	wire [7:0] k0_claim_uio = (c0_uio && !own_free[0]) ? m0 & (f0 | (~f0 & ~o0)) : 8'd0;
	wire [7:0] k0_free_uio  = (c0_uio &&  own_free[0]) ? m0 & ~f0 & ~o0 : 8'd0;
	wire [6:0] k0_claim_uo  = (c0_uo  && !own_free[0]) ? m0[6:0] & (f1 | (~f1 & ~o1)) : 7'd0;
	wire [6:0] k0_free_uo   = (c0_uo  &&  own_free[0]) ? m0[6:0] & ~f1 & ~o1 : 7'd0;
	// core 1: a free pin core 0 claims in the same cycle is core 0's
	wire [7:0] k1_claim_uio = (c1_uio && !own_free[1]) ? m1 & ((f0 & ~k0_claim_uio) | (~f0 & o0)) : 8'd0;
	wire [7:0] k1_free_uio  = (c1_uio &&  own_free[1]) ? m1 & ~f0 & o0 : 8'd0;
	wire [6:0] k1_claim_uo  = (c1_uo  && !own_free[1]) ? m1[6:0] & ((f1 & ~k0_claim_uo) | (~f1 & o1)) : 7'd0;
	wire [6:0] k1_free_uo   = (c1_uo  &&  own_free[1]) ? m1[6:0] & ~f1 & o1 : 7'd0;

	wire [7:0] o0_n = (o0 & ~k0_claim_uio) | k1_claim_uio;
	wire [7:0] f0_n = (f0 & ~k0_claim_uio & ~k1_claim_uio) | k0_free_uio | k1_free_uio;
	wire [6:0] o1_n = (o1 & ~k0_claim_uo) | k1_claim_uo;
	wire [6:0] f1_n = (f1 & ~k0_claim_uo & ~k1_claim_uo) | k0_free_uo | k1_free_uo;

	wire [15:0] held0_n = {1'b0, ~f1_n & ~o1_n, ~f0_n & ~o0_n};
	wire [15:0] held1_n = {1'b0, ~f1_n &  o1_n, ~f0_n &  o0_n};
	assign own_held[7:0]  = grp_vec(own_g[1:0], held0_n);
	assign own_held[15:8] = grp_vec(own_g[3:2], held1_n);

	// ---- writes: per core, which of the 16 pins it sets this cycle and to what ----
	function [15:0] place(input [1:0] g, input [7:0] v);
		place = g == G_UIO ? {8'd0, v} : g == G_UO ? {v, 8'd0} : 16'd0;
	endfunction
	function [15:0] two_pins(input [4:0] base);   // side-set pins base, base + 1 (only 0-15 exist)
		two_pins = (base < 5'd16 ? 16'd1 << base[3:0] : 16'd0) | (base < 5'd15 ? 16'd2 << base[3:0] : 16'd0);
	endfunction
	function [15:0] two_vals(input [4:0] base, input [1:0] v);
		two_vals = (base < 5'd16 ? {15'd0, v[0]} << base[3:0] : 16'd0) | (base < 5'd15 ? {15'd0, v[1]} << (base[3:0] + 4'd1) : 16'd0);
	endfunction

	// The pins of the group an OUT names, as a 16-bit vector
	function [15:0] grp_pins(input [1:0] g);
		grp_pins = g == G_UIO ? 16'h00FF : g == G_UO ? 16'h7F00 : 16'h0000;
	endfunction

	wire [15:0] sel0  = out_we[0] ? place(out_g[1:0], out_mask[7:0])  : 16'd0;
	wire [15:0] sel1  = out_we[1] ? place(out_g[3:2], out_mask[15:8]) : 16'd0;
	wire [15:0] val0  = place(out_g[1:0], out_val[7:0]);
	wire [15:0] val1  = place(out_g[3:2], out_val[15:8]);
	wire [15:0] ssm0  = ss_we[0] ? two_pins(ss_base[4:0]) : 16'd0;
	wire [15:0] ssm1  = ss_we[1] ? two_pins(ss_base[9:5]) : 16'd0;
	wire [15:0] ssv0  = two_vals(ss_base[4:0], ss_val[1:0]);
	wire [15:0] ssv1  = two_vals(ss_base[9:5], ss_val[3:2]);
	// Side-set pins named beyond pin 15 (ui) also fault: they cannot be driven
	wire        ss_bad0 = ss_we[0] && (ss_base[4:0] > 5'd14);
	wire        ss_bad1 = ss_we[1] && (ss_base[9:5] > 5'd14);
	// Unselected own pins of the OUT's group: mode
	wire [15:0] un0 = out_we[0] ? grp_pins(out_g[1:0]) & ~sel0 & owned0 : 16'd0;
	wire [15:0] un1 = out_we[1] ? grp_pins(out_g[3:2]) & ~sel1 & owned1 : 16'd0;
	wire [1:0]  md0 = out_mode[1:0], md1 = out_mode[3:2];

	assign fault[0] = |((sel0 | ssm0 | alt_sel[15:0])  & ~owned0) || ss_bad0;
	assign fault[1] = |((sel1 | ssm1 | alt_sel[31:16]) & ~owned1) || ss_bad1;

	// Levels: masked pins (owned), then side-set over them; mode ZERO drives 0 on unselected own pins
	wire [15:0] lv_set0 = (sel0 & owned0) | (un0 & {16{md0 == MODE_ZERO}}) | (ssm0 & owned0);
	wire [15:0] lv_set1 = (sel1 & owned1) | (un1 & {16{md1 == MODE_ZERO}}) | (ssm1 & owned1);
	wire [15:0] lv_new0 = ((ssm0 & owned0) & ssv0) | (~(ssm0 & owned0) & sel0 & val0);
	wire [15:0] lv_new1 = ((ssm1 & owned1) & ssv1) | (~(ssm1 & owned1) & sel1 & val1);
	// Direction (uio only): set pins drive; mode Z releases unselected own pins
	wire [15:0] z0 = un0 & {16{md0 == MODE_Z}};
	wire [15:0] z1 = un1 & {16{md1 == MODE_Z}};

	wire [15:0] lv_cur  = {1'b0, uo_r, uio_r};
	wire [15:0] lv_next = (lv_set0 & lv_new0) | (lv_set1 & lv_new1) | (~(lv_set0 | lv_set1) & lv_cur);
	wire [7:0]  oe_next = ((oe_r | lv_set0[7:0] | lv_set1[7:0]) & ~z0[7:0] & ~z1[7:0])
	                    & ~(f0_n & ~f0);                  // a pin freed this cycle goes high-Z

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			o0 <= 8'h00; f0 <= 8'hFF; o1 <= 7'h00; f1 <= 7'h7F;
			uio_r <= 8'h00; oe_r <= 8'h00; uo_r <= 7'h00;
		end else begin
			uio_r <= lv_next[7:0];
			uo_r  <= lv_next[14:8];
			oe_r  <= oe_next;
			o0 <= o0_n; f0 <= f0_n; o1 <= o1_n; f1 <= f1_n;
			if (cfg_we) case (cfg_reg)
				2'd0: o0 <= cfg_data;
				2'd1: begin f0 <= cfg_data; oe_r <= oe_next & ~(cfg_data & ~f0); end
				2'd2: o1 <= cfg_data[6:0];
				default: f1 <= cfg_data[6:0];
			endcase
		end
	end

	// ---- pads: the serial unit's drive wins on pins its core owns; halted cores release uio ----
	wire [15:0] as0 = alt_sel[15:0] & owned0, as1 = alt_sel[31:16] & owned1;
	wire [15:0] alt_any = as0 | as1;
	wire [15:0] alt_lv  = (as0 & alt_out[15:0]) | (as1 & alt_out[31:16]);
	wire [7:0]  rel = (halted[0] ? owned0[7:0] : 8'd0) | (halted[1] ? owned1[7:0] : 8'd0) | f0;
	assign uio_out  = (alt_any[7:0] & alt_lv[7:0]) | (~alt_any[7:0] & uio_r);
	assign uio_oe   = (alt_any[7:0] | oe_r) & ~rel;
	assign uo_out   = (alt_any[14:8] & alt_lv[14:8]) | (~alt_any[14:8] & uo_r);
	assign uo_level = uo_r;
endmodule
