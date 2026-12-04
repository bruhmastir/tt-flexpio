`default_nettype none

// Pin driver: the ONE place that decides what the 8 core pins (uio) drive.
//
// Each pin has an owner (0 = core 0, 1 = core 1), reset to core 0 and changed by PINOWN.
// A core's OUT_P / OUT_I, including the ZERO / Z modes, and its serial unit only change the pins
// it owns. Every core can still read every pin.
//
// Instruction path (OUT_P / OUT_I), applied on `update` from each core:
//   - Pins selected by `mask` become outputs and drive `value`.
//   - Pins NOT selected follow `mode`:
//       00 = hold (keep previous level and direction)
//       01 = TODO: not yet defined (currently behaves like 00, hold)
//       10 = drive 0
//       11 = high-Z (release: becomes an input)
//
// Expansion hook: `alt_sel` hands individual pins to another source (`alt_out`/`alt_oe`),
// e.g. a future hardware serializer. Tie alt_sel to 0 until such a unit exists.

module pin_driver (
	input  wire       clk,
	input  wire       rst_n,

	// For PINOWN
	input  wire       set_owner0,   // PINOWN executed by core 0
	input  wire [7:0] Rmask0,
	input  wire [7:0] Rowner0,
	input  wire       set_owner1,   // PINOWN executed by core 1
	input  wire [7:0] Rmask1,
	input  wire [7:0] Rowner1,

	// From each core (decoded OUT_P / OUT_I)
	input  wire       update0,      // High for one cycle when an OUT_P / OUT_I executes, core 0
	input  wire       update1,      // High for one cycle when an OUT_P / OUT_I executes, core 1
	input  wire [7:0] mask0,        // Selected pins, core 0
	input  wire [7:0] mask1,        // Selected pins, core 1
	input  wire [7:0] value0,       // Level for selected pins (OUT_I: {8{out_val}}, OUT_P: data reg), core 0
	input  wire [7:0] value1,       // Level for selected pins (OUT_I: {8{out_val}}, OUT_P: data reg), core 1
	input  wire [1:0] mode0,        // Behaviour of unselected pins, core 0
	input  wire [1:0] mode1,        // Behaviour of unselected pins, core 1

	// Expansion hook: per-pin override by core 0 serial unit
	input  wire [7:0] alt_sel0,     // 1 = this pin is driven by the alternate source
	input  wire [7:0] alt_out0,
	input  wire [7:0] alt_oe0,

	// Expansion hook: per-pin override by core 1 serial unit
	input  wire [7:0] alt_sel1,     // 1 = this pin is driven by the alternate source
	input  wire [7:0] alt_out1,
	input  wire [7:0] alt_oe1,

	// Host config write (register 0x01): sets every pin's owner. Only while all cores are halted,
	// so it never meets a core's PINOWN; it still wins if it did.
	input  wire       host_owner_we,  // one-cycle pulse: config write to register 0x01
	input  wire [7:0] host_owner,     // new owner for every pin

	// To the pads
	output wire [7:0] pin_out,
	output wire [7:0] pin_oe,      // 1 = output, 0 = input / high-Z
	output wire [7:0] pin_owner    // current owner of each pin (top level releases a halted core's pins)
);

	reg [7:0] out_r;   // Levels set by instructions
	reg [7:0] oe_r;    // Directions set by instructions

	reg [7:0] owner;   // pin ownership decider, 0 = core0, 1 = core1
	wire [7:0] apply0 = {8{update0}} & ~owner;     // pins core 0 may change this cycle
	wire [7:0] apply1 = {8{update1}} & owner;     // pins core 1 may change this cycle

	// Unselected-pin behaviour per core
	reg [7:0] unsel_out0, unsel_oe0, unsel_out1, unsel_oe1;
	always @(*) begin
		unsel_out0 = out_r; unsel_oe0 = oe_r;   // defaults: hold
		unsel_out1 = out_r; unsel_oe1 = oe_r;
		case (mode0)
			2'b10:   begin unsel_out0 = 8'h00;  unsel_oe0 = 8'hFF; end // drive 0
			2'b11:   begin unsel_out0 = out_r;  unsel_oe0 = 8'h00; end // release (high-Z)
			default: begin unsel_out0 = out_r;  unsel_oe0 = oe_r;  end // 00 hold, 01 TODO
		endcase
		case (mode1)
			2'b10:   begin unsel_out1 = 8'h00;  unsel_oe1 = 8'hFF; end // drive 0
			2'b11:   begin unsel_out1 = out_r;  unsel_oe1 = 8'h00; end // release (high-Z)
			default: begin unsel_out1 = out_r;  unsel_oe1 = oe_r;  end // 00 hold, 01 TODO
		endcase
	end

	// What each core WOULD set all 8 pins to
	wire [7:0] next_out0 = (mask0 & value0) | (~mask0 & unsel_out0);
	wire [7:0] next_oe0  =  mask0           | (~mask0 & unsel_oe0);
	wire [7:0] next_out1 = (mask1 & value1) | (~mask1 & unsel_out1);
	wire [7:0] next_oe1  =  mask1           | (~mask1 & unsel_oe1);

	// Both PINOWNs in one cycle both apply; on a pin both name, core 0 wins
	wire [7:0] own0 = {8{set_owner0}} & Rmask0;   // pins core 0's PINOWN moves
	wire [7:0] own1 = {8{set_owner1}} & Rmask1;   // pins core 1's PINOWN moves
	wire [7:0] owner_pinown = (own0 & {8{Rowner0[0]}})
	                        | (~own0 & own1 & {8{Rowner1[0]}})
	                        | (~own0 & ~own1 & owner);
	wire [7:0] owner_next   = host_owner_we ? host_owner : owner_pinown;

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			out_r <= 8'h00;
			oe_r  <= 8'h00;    // All pins start as inputs (safe)
			owner <= 8'b0;
		end else begin
			// Owner and pin state update independently: an OUT in the same cycle as a PINOWN
			// still applies, using the old owner (apply0/apply1 read owner before the edge)
			owner <= owner_next;
			out_r <= (apply0 & next_out0) | (apply1 & next_out1) | (~(apply0 | apply1) & out_r);
			oe_r  <= (apply0 & next_oe0)  | (apply1 & next_oe1)  | (~(apply0 | apply1) & oe_r);
		end
	end
	// A serial unit may only take over pins its own core owns
	wire [7:0] alt_sel_eff = (alt_sel0 & ~owner) | (alt_sel1 & owner);
	wire [7:0] alt_out_eff = (alt_out0 & ~owner) | (alt_out1 & owner);
	wire [7:0] alt_oe_eff  = (alt_oe0  & ~owner) | (alt_oe1  & owner);

	assign pin_out = (alt_sel_eff & alt_out_eff) | (~alt_sel_eff & out_r);
	assign pin_oe  = (alt_sel_eff & alt_oe_eff)  | (~alt_sel_eff & oe_r);
	assign pin_owner = owner;

endmodule
