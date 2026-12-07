// Serial unit (v3): OUT_S / IN_S, 1-16 bits, LSB or MSB first, an optional clock on any pin, SPI
// modes 0-3 (CPOL, CPHA), at the core's RATE (bit period N clocks).
//
// Timing, as v2: a transfer takes bits * N + 2 cycles: 1 setup cycle, bits * N cycles of bits,
// 1 done cycle. Inside a bit period (count 0 .. N-1), input is sampled at mid = floor(N / 2).
//   clock (CPHA 0): low for count < mid, high from mid: data is set up at the start of the bit and
//                   sampled on the rising (leading) edge, SPI mode 0
//   clock (CPHA 1): high for count < mid, low from mid: data changes on the leading edge (bit start)
//                   and is sampled on the trailing edge
//   CPOL 1 inverts the clock. Between transfers the clock pin is not driven by this unit: set its
//   idle level (CPOL) with OUT_I / OUT_P first.
// Pins: data_pin / clk_pin are pin numbers 0-23. Outputs only reach pins 0-15 (uio, uo); the pin
// controller (pins.v) skips pins the core does not own and sets its pin-fault flag. Input is read
// from any of the 24 pins.
// Deferred hooks (helper 2, SERMODE): a line-coding stage between the shift register and the pins
// and a holding register for chaining go here; flags[4] (FIFO) is ignored in the base.
`default_nettype none

module serial_unit (
	input  wire        clk,
	input  wire        rst_n,
	input  wire        restart,
	input  wire        run,          // an instruction is in execute and the core runs
	input  wire        is_rate,      // RATE finishes
	input  wire [15:0] rate_val,     // N (0 = 65536)
	input  wire        is_out_s,
	input  wire        is_in_s,
	input  wire [4:0]  data_pin,
	input  wire [4:0]  clk_pin,
	input  wire [3:0]  bit_count,    // 0 = 16
	input  wire [3:0]  flags,        // [0] MSB first, [1] clock, [2] CPOL, [3] CPHA
	input  wire [15:0] tx_data,
	input  wire [23:0] pins,
	output wire        stall,
	output wire        busy,
	output wire [15:0] rate_m1_o,
	output wire [15:0] rx_data,
	output reg  [15:0] alt_sel,
	output reg  [15:0] alt_out
);
	wire msb_first = flags[0];
	wire clk_en    = flags[1];
	wire cpol      = flags[2];
	wire cpha      = flags[3];

	wire [4:0] eff_count = (bit_count == 4'd0) ? 5'd16 : {1'b0, bit_count};
	wire [4:0] align_sh  = 5'd16 - eff_count;

	reg [15:0] rate_m1;
	reg [15:0] period_cnt;
	reg [4:0]  bits_left;
	reg [15:0] tx_sh, rx_sh;
	reg        active, done;

	wire [16:0] n_full = {1'b0, rate_m1} + 17'd1;
	wire [15:0] mid    = n_full[16:1];
	wire        is_serial = run && (is_out_s || is_in_s);
	wire [31:0] pins32     = {8'd0, pins};        // pins 24-31 do not exist: read 0 (and no index out of range)
	wire        sample_bit = pins32[data_pin];

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			rate_m1 <= 16'd0; period_cnt <= 16'd0; bits_left <= 5'd0;
			tx_sh <= 16'd0; rx_sh <= 16'd0; active <= 1'b0; done <= 1'b0;
		end else if (restart) begin
			active <= 1'b0; done <= 1'b0;
		end else if (run) begin
			if (is_rate) begin
				rate_m1 <= rate_val - 16'd1;
			end else if (is_serial && !active && !done) begin
				active     <= 1'b1;
				period_cnt <= 16'd0;
				bits_left  <= eff_count;
				tx_sh      <= msb_first ? (tx_data << align_sh) : tx_data;
				rx_sh      <= 16'd0;
			end else if (active) begin
				if (period_cnt == mid)
					rx_sh <= msb_first ? {rx_sh[14:0], sample_bit} : {sample_bit, rx_sh[15:1]};
				if (period_cnt == rate_m1) begin
					period_cnt <= 16'd0;
					tx_sh <= msb_first ? {tx_sh[14:0], 1'b0} : {1'b0, tx_sh[15:1]};
					if (bits_left == 5'd1) begin active <= 1'b0; done <= 1'b1; end
					else bits_left <= bits_left - 5'd1;
				end else period_cnt <= period_cnt + 16'd1;
			end else if (done) begin
				done <= 1'b0;
			end
		end
	end

	assign stall     = is_serial && !done;
	assign busy      = active;
	assign rate_m1_o = rate_m1;
	assign rx_data   = msb_first ? rx_sh : (rx_sh >> align_sh);

	wire data_bit = msb_first ? tx_sh[15] : tx_sh[0];
	wire clk_bit  = ((period_cnt >= mid) ^ cpha) ^ cpol;

	always @(*) begin
		alt_sel = 16'd0;
		alt_out = 16'd0;
		if (active) begin
			if (is_out_s && !data_pin[4]) begin
				alt_sel[data_pin[3:0]] = 1'b1;
				alt_out[data_pin[3:0]] = data_bit;
			end
			if (clk_en && !clk_pin[4]) begin
				alt_sel[clk_pin[3:0]] = 1'b1;
				alt_out[clk_pin[3:0]] = clk_bit;
			end
		end
	end
endmodule
