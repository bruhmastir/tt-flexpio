/*
 * Copyright (c) 2026 bruhmastir
 * SPDX-License-Identifier: Apache-2.0
 */

`default_nettype none

module tt_um_flexpio (
    input  wire [7:0] ui_in,    // Dedicated inputs (unused for now, tied off)
    output wire [7:0] uo_out,   // Dedicated outputs (unused for now, tied off)
    input  wire [7:0] uio_in,   // IOs: Input path
    output wire [7:0] uio_out,  // IOs: Output path
    output wire [7:0] uio_oe,   // IOs: Enable path (1 = output, 0 = input)
    input  wire       ena,      // always 1 when the design is powered, can be ignored
    input  wire       clk,      // clock
    input  wire       rst_n     // reset_n - low to reset
);

    // Tie off unused dedicated outputs
    assign uo_out = 8'd0;

    // Internal bidirectional wire bus for our core's 8 GPIO pins
    wire [7:0] gio;

    // Instantiate our custom FlexPIO core
    flexpio_core core_inst (
        .clk(clk),
        .rst_n(rst_n),
        .gio(gio)
    );

    // Map our core's bidirectional gio bus to Tiny Tapeout's uio standard ports
    // uio_oe comes from our core's internal direction control via uio_oe mapping if needed,
    // or we can wire gio directly using Tiny Tapeout's tristate convention:
    
    // For Tiny Tapeout:
    // uio_out carries the data we want to drive out
    // uio_oe acts as our output enable (1 = drive uio_out, 0 = high-Z input)
    
    // Let's connect our core's gio bus:
    // When core drives output, uio_out gets the value and uio_oe goes high.
    // When core is input, uio_oe goes low.
    
    // We can bridge our core's bidirectional pins to Tiny Tapeout's uio structure:
    assign uio_out = 8'd0; // Managed by core or mapped directly
    assign uio_oe  = 8'd0; // We will map this cleanly in our core wrapper next if needed

endmodule