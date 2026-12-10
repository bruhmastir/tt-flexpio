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
// Line coding (helper 2): SERMODE #mode sets the core's serial mode register:
//   [1:0] code: 0 plain, 1 NRZI (a 0 toggles the line, a 1 keeps it, USB), 2 NRZI with bit stuffing
//         (after six 1s a 0 is inserted when sending and dropped when receiving), 3 Manchester
//         when sending (first half of the bit inverted, second half the bit: 802.3); receive
//         samples the plain level at mid-bit
//   [2]   differential: when the clock is off, the clock pin carries the complement of the data line;
//         an OUT_S with the CPOL flag then sends SE0 (both low) for its bits and resets the line to J
//   [3]   CRC feed: every data bit sent or received (not stuff bits) also goes into the CRC unit
//   [4]   SE0 ends IN_S: data pin and clock pin both low at a sample ends the transfer at once, and
//         bit 15 of the result is set (USB end of packet; use 15 bits or fewer)
//   [5]   chaining: an OUT_S completes as soon as the unit takes it (at once when idle, or into a
//         one-deep holding register while a transfer runs), and a held transfer starts in the
//         clock after the previous one ends: back-to-back bytes with no gap. IN_S is not chained.
//   [6]   resync (receive): every change of the data pin starts a new bit period, so IN_S follows
//         the sender's clock (an edge in the second half of a bit ends that bit at once). With
//         NRZI and stuffing there is an edge at least every 7 bits (USB)
//   [7]   reserved
// NRZI and stuffing state (line level, ones count, a stuff bit still due) carry over between
// transfers, so a packet can be sent byte by byte; RESTART and a SERMODE that changes the line code
// reset them (line level 1).
// flags[4] (FIFO) is ignored.
`default_nettype none

module serial_unit (
	input  wire        clk,
	input  wire        rst_n,
	input  wire        restart,
	input  wire        run,          // an instruction is in execute and the core runs
	input  wire        is_rate,      // RATE finishes
	input  wire        is_mode,      // SERMODE finishes
	input  wire [7:0]  mode_val,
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
	output reg  [15:0] alt_out,
	output wire        crc_feed,     // a data bit for the CRC unit (mode[3])
	output wire        crc_bit,
	output wire        crc_lsb       // the transfer is LSB-first (the CRC shifts right)
);
	// The transfer in progress keeps its own copy of the instruction fields (c_*), so a chained
	// OUT_S can finish and the next instruction run while it is still shifting.
	reg [4:0]  c_dp, c_cp;
	reg [3:0]  c_fl;
	reg        c_out, c_in, c_chain;
	// holding register: the next chained OUT_S
	reg        h_valid;
	reg [15:0] h_data;
	reg [4:0]  h_cnt, h_dp, h_cp;
	reg [3:0]  h_fl;

	wire msb_first = c_fl[0];
	wire clk_en    = c_fl[1];
	wire cpol      = c_fl[2];
	wire cpha      = c_fl[3];

	wire [4:0] eff_count = (bit_count == 4'd0) ? 5'd16 : {1'b0, bit_count};
	wire [4:0] align_sh  = 5'd16 - eff_count;
	wire [15:0] tx_al    = flags[0] ? (tx_data << align_sh) : tx_data;   // this instruction's data

	reg [15:0] rate_m1;
	reg [15:0] period_cnt;
	reg [4:0]  bits_left;
	reg [4:0]  c_align;      // the transfer's 16 - bits (for the result)
	reg [15:0] tx_sh, rx_sh;
	reg        active, done;
	reg [7:0]  mode;
	reg        lvl;          // NRZI: the line level of the last bit sent
	reg        prev;         // NRZI: the line level of the last bit sampled
	reg [2:0]  ones_tx, ones_rx;
	reg        stuff_due;    // the next bit period sends a stuff bit (0)
	reg        skip;         // the bit sampled in this period is a stuff bit: dropped
	reg        se0;          // the last IN_S ended on SE0
	reg        last_in;      // resync: the data pin in the previous clock

	wire [1:0] code     = mode[1:0];
	wire       nrzi     = code == 2'd1 || code == 2'd2;
	wire       stuffing = code == 2'd2;
`ifdef FLEXPIO_NO_CHAIN
	wire       chain    = 1'b0;          // measurement build: no transmit chaining
`else
	wire       chain    = mode[5];
`endif

	wire [16:0] n_full = {1'b0, rate_m1} + 17'd1;
	wire [15:0] mid    = n_full[16:1];
	wire        is_serial = run && (is_out_s || is_in_s);
	wire [31:0] pins32     = {8'd0, pins};        // pins 24-31 do not exist: read 0 (and no index out of range)
	wire        sample_bit = pins32[c_dp];
	wire        sample_clk = pins32[c_cp];

	// An instruction's transfer starts when the unit is idle; a chained OUT_S may instead go into
	// the holding register while a transfer runs, and then completes at once.
	wire idle      = !active && !done && !h_valid;
	wire chain_out = chain && is_out_s;
	wire take_now  = is_serial && idle;                       // start this instruction's transfer
	wire take_hold = run && chain_out && active && !h_valid;  // queue it behind the running one

	// sending: the data bit (0 while a stuff bit is due), then the line code
	wire raw   = stuff_due ? 1'b0 : (msb_first ? tx_sh[15] : tx_sh[0]);
	wire nz    = raw ? lvl : !lvl;
	// SE0 (differential, clock off, CPOL flag): both lines low for the transfer's bits (USB end of
	// packet); afterwards the line code restarts from idle (J)
	wire se0_tx = c_out && mode[2] && !clk_en && c_fl[2];
	wire line  = se0_tx ? 1'b0 : nrzi ? nz : (code == 2'd3) ? ((period_cnt < mid) ? !raw : raw) : raw;
	// receiving: decode at the sample point
	wire dec   = nrzi ? (sample_bit == prev) : sample_bit;
	wire rs_edge = mode[6] && c_in && active && sample_bit != last_in;
	wire at_mid = active && period_cnt == mid && !(rs_edge && period_cnt != 16'd0);
	wire at_end = active && (period_cnt == rate_m1 || (rs_edge && period_cnt > mid));
	wire rx_stuff = stuffing && ones_rx == 3'd6;              // six 1s received: this bit is a stuff bit
	wire tx_stuff_next = stuffing && raw && ones_tx == 3'd5;   // this 1 is the sixth: a stuff bit follows
	wire se0_now = mode[4] && c_in && at_mid && !sample_bit && !sample_clk;

	assign crc_feed = mode[3] && ((c_out && at_end && !stuff_due) || (c_in && at_mid && !rx_stuff && !se0_now));
	assign crc_bit  = c_out ? raw : dec;
	assign crc_lsb  = !msb_first;

	// the last data bit (and any stuff bit after it) has gone out
	wire last_bit = se0_tx ? bits_left == 5'd1
	              : c_out && stuff_due ? bits_left == 5'd0
	              : (bits_left == 5'd1 && !(c_out && tx_stuff_next));
	wire rx_skip  = c_in && (skip || (at_mid && rx_stuff));  // (at_mid: N <= 2, sample and end share a cycle)

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			rate_m1 <= 16'd0; period_cnt <= 16'd0; bits_left <= 5'd0; c_align <= 5'd0;
			tx_sh <= 16'd0; rx_sh <= 16'd0; active <= 1'b0; done <= 1'b0;
			mode <= 8'd0; lvl <= 1'b1; prev <= 1'b1; ones_tx <= 3'd0; ones_rx <= 3'd0;
			stuff_due <= 1'b0; skip <= 1'b0; se0 <= 1'b0; last_in <= 1'b1;
			c_dp <= 5'd0; c_cp <= 5'd0; c_fl <= 4'd0; c_out <= 1'b0; c_in <= 1'b0; c_chain <= 1'b0;
			h_valid <= 1'b0; h_data <= 16'd0; h_cnt <= 5'd0; h_dp <= 5'd0; h_cp <= 5'd0; h_fl <= 4'd0;
		end else if (restart) begin
			active <= 1'b0; done <= 1'b0; h_valid <= 1'b0;
			mode <= 8'd0; lvl <= 1'b1; prev <= 1'b1; ones_tx <= 3'd0; ones_rx <= 3'd0;
			stuff_due <= 1'b0; skip <= 1'b0;
		end else begin
			last_in <= sample_bit;
			if (run && is_rate) rate_m1 <= rate_val - 16'd1;
			if (run && is_mode) begin
`ifdef FLEXPIO_NO_LINECODE
				mode <= mode_val & 8'h20;        // measurement build: only the chaining bit
`else
				mode <= mode_val;
`endif
				if (mode_val[1:0] != code) begin      // a new line code starts from idle
					lvl <= 1'b1; prev <= 1'b1; ones_tx <= 3'd0; ones_rx <= 3'd0; stuff_due <= 1'b0;
				end
			end
			if (done && run) done <= 1'b0;             // the waiting instruction completed in the done cycle

			if (take_hold) begin
				h_valid <= 1'b1; h_data <= tx_al; h_cnt <= eff_count;
				h_dp <= data_pin; h_cp <= clk_pin; h_fl <= flags;
			end

			if (take_now) begin
				active     <= 1'b1;
				period_cnt <= 16'd0;
				bits_left  <= eff_count;
				c_align    <= align_sh;
				tx_sh      <= tx_al;
				rx_sh      <= 16'd0;
				skip       <= 1'b0;
				se0        <= 1'b0;
				c_dp <= data_pin; c_cp <= clk_pin; c_fl <= flags;
				c_out <= is_out_s; c_in <= is_in_s; c_chain <= chain_out;
			end else if (active) begin
				if (at_mid && c_in) begin
					if (se0_now) begin
						se0 <= 1'b1; active <= 1'b0; done <= 1'b1;
					end else begin
						if (nrzi) prev <= sample_bit;
						if (rx_stuff) begin
							skip <= 1'b1; ones_rx <= 3'd0;
						end else begin
							rx_sh <= msb_first ? {rx_sh[14:0], dec} : {dec, rx_sh[15:1]};
							ones_rx <= dec ? ones_rx + 3'd1 : 3'd0;
						end
					end
				end
				if (at_end && !se0_now) begin
					period_cnt <= rs_edge ? 16'd1 : 16'd0;   // resync: the edge clock was the new bit's first
					if (c_out && nrzi) lvl <= se0_tx ? 1'b1 : nz;
					if (se0_tx) begin
						stuff_due <= 1'b0; ones_tx <= 3'd0;
						tx_sh <= 16'd0; bits_left <= bits_left - 5'd1;
					end else if (c_out && stuff_due) begin
						stuff_due <= 1'b0; ones_tx <= 3'd0;
					end else if (rx_skip) begin
						skip <= 1'b0;
					end else begin
						tx_sh <= msb_first ? {tx_sh[14:0], 1'b0} : {1'b0, tx_sh[15:1]};
						bits_left <= bits_left - 5'd1;
						if (c_out) begin
							ones_tx   <= raw ? ones_tx + 3'd1 : 3'd0;
							stuff_due <= tx_stuff_next;
						end
					end
					if (!rx_skip && last_bit) begin
						if (h_valid) begin
							// chained: the next byte starts in the very next clock, no gap
							h_valid <= 1'b0;
							bits_left <= h_cnt; c_align <= 5'd16 - h_cnt; tx_sh <= h_data;
							c_dp <= h_dp; c_cp <= h_cp; c_fl <= h_fl; c_out <= 1'b1; c_in <= 1'b0; c_chain <= 1'b1;
						end else begin
							active <= 1'b0;
							done   <= !c_chain;      // a chained OUT_S already completed
						end
					end
				end else if (rs_edge) period_cnt <= 16'd1;   // resync: an edge in the first half starts the bit again
				else if (!at_end) period_cnt <= period_cnt + 16'd1;
			end
		end
	end

	// A chained OUT_S completes when it is taken (now or into the holding register); every other
	// transfer holds its instruction until the done cycle, as before.
	assign stall     = is_serial && !(chain_out && (take_now || take_hold)) && !done;
	assign busy      = active || h_valid;
	assign rate_m1_o = rate_m1;
	wire [15:0] rx_al = c_fl[0] ? rx_sh : (rx_sh >> c_align);
	assign rx_data   = {rx_al[15] | se0, rx_al[14:0]};

	wire clk_bit  = ((period_cnt >= mid) ^ cpha) ^ cpol;

	always @(*) begin
		alt_sel = 16'd0;
		alt_out = 16'd0;
		if (active) begin
			if (c_out && !c_dp[4]) begin
				alt_sel[c_dp[3:0]] = 1'b1;
				alt_out[c_dp[3:0]] = line;
			end
			if (clk_en && !c_cp[4]) begin
				alt_sel[c_cp[3:0]] = 1'b1;
				alt_out[c_cp[3:0]] = clk_bit;
			end else if (mode[2] && c_out && !c_cp[4]) begin
				alt_sel[c_cp[3:0]] = 1'b1;          // differential: the complement on the clock pin
				alt_out[c_cp[3:0]] = se0_tx ? 1'b0 : !line;
			end
		end
	end
endmodule
