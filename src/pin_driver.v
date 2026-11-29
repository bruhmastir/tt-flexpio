`default_nettype none

// Pin driver: the ONE place that decides what the 8 core pins (uio) drive.
//
// Instruction path (OUT_P / OUT_I), applied on `update`:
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

    // From the core (decoded OUT_P / OUT_I)
    input  wire       update,      // High for one cycle when an OUT_P / OUT_I executes
    input  wire [7:0] mask,        // Selected pins
    input  wire [7:0] value,       // Level for selected pins (OUT_I: {8{out_val}}, OUT_P: data reg)
    input  wire [1:0] mode,        // Behaviour of unselected pins

    // Expansion hook: per-pin override by another unit
    input  wire [7:0] alt_sel,     // 1 = this pin is driven by the alternate source
    input  wire [7:0] alt_out,
    input  wire [7:0] alt_oe,

    // To the pads
    output wire [7:0] pin_out,
    output wire [7:0] pin_oe       // 1 = output, 0 = input / high-Z
);

    reg [7:0] out_r;   // Levels set by instructions
    reg [7:0] oe_r;    // Directions set by instructions

    // Next state for unselected pins, by mode
    reg [7:0] unsel_out, unsel_oe;
    always @(*) begin
        case (mode)
            2'b10:   begin unsel_out = 8'h00;  unsel_oe = 8'hFF; end // drive 0
            2'b11:   begin unsel_out = out_r;  unsel_oe = 8'h00; end // release (high-Z)
            default: begin unsel_out = out_r;  unsel_oe = oe_r;  end // 00 hold, 01 TODO
        endcase
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out_r <= 8'h00;
            oe_r  <= 8'h00;    // All pins start as inputs (safe)
        end else if (update) begin
            out_r <= (mask & value) | (~mask & unsel_out);
            oe_r  <=  mask          | (~mask & unsel_oe);
        end
    end

    assign pin_out = (alt_sel & alt_out) | (~alt_sel & out_r);
    assign pin_oe  = (alt_sel & alt_oe)  | (~alt_sel & oe_r);

endmodule
