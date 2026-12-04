`timescale 1ns/1ps
`default_nettype none

// Two-core pin_driver bench (step 6b part 2): drives both cores' inputs directly.
// Checks: two PINOWNs in one cycle (different pins: both apply; same pin: core 0 wins),
// OUT in the same cycle as PINOWN uses the old owner, each core's OUT and ZERO/Z modes
// only touch its own pins, and each serial override (alt) only reaches its own pins.
module tb_pindrv;
	reg        clk = 0, rst_n = 0;
	reg        so0 = 0, so1 = 0, up0 = 0, up1 = 0;
	reg  [7:0] rm0 = 0, ro0 = 0, rm1 = 0, ro1 = 0;
	reg  [7:0] mask0 = 0, value0 = 0, mask1 = 0, value1 = 0;
	reg  [1:0] mode0 = 0, mode1 = 0;
	reg  [7:0] as0 = 0, ao0 = 0, ae0 = 0, as1 = 0, ao1 = 0, ae1 = 0;
	wire [7:0] pin_out, pin_oe;
	integer    errors = 0;

	always #5 clk = ~clk;

	pin_driver dut (
		.host_owner_we(1'b0), .host_owner(8'h00),
		.clk(clk), .rst_n(rst_n),
		.set_owner0(so0), .Rmask0(rm0), .Rowner0(ro0),
		.set_owner1(so1), .Rmask1(rm1), .Rowner1(ro1),
		.update0(up0), .mask0(mask0), .value0(value0), .mode0(mode0),
		.update1(up1), .mask1(mask1), .value1(value1), .mode1(mode1),
		.alt_sel0(as0), .alt_out0(ao0), .alt_oe0(ae0),
		.alt_sel1(as1), .alt_out1(ao1), .alt_oe1(ae1),
		.pin_out(pin_out), .pin_oe(pin_oe)
	);

	task check(input [7:0] got, input [7:0] exp, input [8*48-1:0] what);
		if (got !== exp) begin
			$display("FAIL %0s: got %b, expected %b", what, got, exp);
			errors = errors + 1;
		end
	endtask

	// One clock with the given inputs, then everything back to idle
	task tick;
		begin
			@(negedge clk);
			so0 = 0; so1 = 0; up0 = 0; up1 = 0;
		end
	endtask

	initial begin
		@(negedge clk); rst_n = 1;
		check(dut.owner, 8'h00, "reset: core 0 owns every pin");

		// 1. Two PINOWNs in one cycle, different pins: both apply
		//    core 0 gives pins 3-0 to core 1, core 1 takes pins 5-4
		so0 = 1; rm0 = 8'b0000_1111; ro0 = 8'd1;
		so1 = 1; rm1 = 8'b0011_0000; ro1 = 8'd1;
		tick;
		check(dut.owner, 8'b0011_1111, "two PINOWNs, different pins, both apply");

		// 2. Same pin from both cores: core 0 wins (pin 0: core 0 says 0, core 1 says 1;
		//    pin 5: core 0 says 0, core 1 says 1)
		so0 = 1; rm0 = 8'b0010_0001; ro0 = 8'd0;
		so1 = 1; rm1 = 8'b0010_0001; ro1 = 8'd1;
		tick;
		check(dut.owner, 8'b0001_1110, "same pin from both cores: core 0 wins");
		//    and the other way round (core 0 says 1, core 1 says 0) on pin 7
		so0 = 1; rm0 = 8'b1000_0000; ro0 = 8'd1;
		so1 = 1; rm1 = 8'b1000_0000; ro1 = 8'd0;
		tick;
		check(dut.owner, 8'b1001_1110, "same pin, core 0 gives to core 1: core 0 wins");
		//    different pins, different owners in one cycle: each uses its own Rowner
		so0 = 1; rm0 = 8'b0100_0000; ro0 = 8'd1;   // pin 6 -> core 1
		so1 = 1; rm1 = 8'b0000_0010; ro1 = 8'd0;   // pin 1 -> core 0
		tick;
		check(dut.owner, 8'b1101_1100, "each PINOWN uses its own Rowner");
		so0 = 1; rm0 = 8'b0100_0000; ro0 = 8'd0;   // and back
		so1 = 1; rm1 = 8'b0000_0010; ro1 = 8'd1;
		tick;
		check(dut.owner, 8'b1001_1110, "each PINOWN uses its own Rowner (back)");
		//    owner = 1001_1110: core 1 owns 7,4,3,2,1; core 0 owns 6,5,0

		// 3. Each core's OUT only drives its own pins (both all-ones mask, same cycle)
		up0 = 1; mask0 = 8'hFF; value0 = 8'h00; mode0 = 2'b00;
		up1 = 1; mask1 = 8'hFF; value1 = 8'hFF; mode1 = 2'b00;
		tick;
		check(pin_out, 8'b1001_1110, "OUT from both: each drives only its pins");
		check(pin_oe,  8'hFF,        "OUT from both: all pins outputs");

		// 4. Z mode on core 0 (empty mask) only releases core 0's pins
		up0 = 1; mask0 = 8'h00; mode0 = 2'b11;
		tick;
		check(pin_oe, 8'b1001_1110, "core 0 Z releases only core 0's pins");
		//    ZERO mode on core 1 (empty mask) only zeroes core 1's pins
		up1 = 1; mask1 = 8'h00; mode1 = 2'b10;
		tick;
		check(pin_out & dut.owner, 8'h00, "core 1 ZERO drives core 1's pins low");
		check(pin_oe, 8'b1001_1110, "core 1 ZERO leaves core 0's pins released");

		// 5. OUT in the same cycle as a PINOWN uses the OLD owner:
		//    core 0 gives pin 0 (its own) to core 1 and drives pin 0 high in the same cycle
		so0 = 1; rm0 = 8'b0000_0001; ro0 = 8'd1;
		up0 = 1; mask0 = 8'b0000_0001; value0 = 8'hFF; mode0 = 2'b00;
		tick;
		check(dut.owner, 8'b1001_1111, "PINOWN applied");
		check(pin_out[0] & pin_oe[0], 1'b1, "same-cycle OUT used the old owner");
		//    now core 0 can no longer move pin 0
		up0 = 1; mask0 = 8'b0000_0001; value0 = 8'h00;
		tick;
		check(pin_out[0], 1'b1, "core 0 OUT ignored on a pin it gave away");

		// 6. Serial overrides: each alt only reaches its own core's pins
		//    owner = 1001_1111; core 0 owns 6,5
		as0 = 8'hFF; ao0 = 8'h00; ae0 = 8'hFF;
		as1 = 8'hFF; ao1 = 8'hFF; ae1 = 8'hFF;
		#1;
		check(pin_out, 8'b1001_1111, "alt: each core's serial only on its pins");
		check(pin_oe,  8'hFF,        "alt: oe from each owner");
		ae0 = 8'h00;                       // core 0's serial makes its pins inputs
		#1;
		check(pin_oe,  8'b1001_1111, "alt: oe from each owner (core 0 inputs)");
		ae0 = 8'hFF; ae1 = 8'h00;
		#1;
		check(pin_oe,  8'b0110_0000, "alt: oe from each owner (core 1 inputs)");
		ae1 = 8'hFF;
		as0 = 8'h00; as1 = 8'b0110_0000;   // core 1 tries to take core 0's pins 6,5
		#1;
		check(pin_out[6:5], dut.out_r[6:5], "core 1 alt cannot take core 0's pins");
		as1 = 8'h00; as0 = 8'b1000_0001;   // core 0 tries to take core 1's pins 7,0
		ao0 = 8'h00;
		#1;
		check({pin_out[7], pin_out[0]}, {dut.out_r[7], dut.out_r[0]}, "core 0 alt cannot take core 1's pins");
		as0 = 0;

		if (errors == 0) $display("ALL PASS");
		else             $display("%0d FAILURES", errors);
		$finish;
	end
endmodule
