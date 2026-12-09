// CRC unit (v3 helper 1), one per core. Spec: docs/design-notes.md "Helpers", decided 2026-12-09,
// slimmed 2026-12-10 (the first version's width alignment cost ~1,300 cells per core in barrel
// shifters and did not route).
//
// A 32-bit LFSR. The host does the width alignment once, in software, when it writes the config
// (shared by both cores):
//   poly 0x10-0x13 (low byte first), init 0x14-0x17 (low byte first)
//   normal (MSB-first) CRCs: the polynomial and start value left-aligned at bit 31
//       (e.g. CRC-16 0x8005 -> 0x80050000; CRC-8 0x07 -> 0x07000000); the CRC is the top `width`
//       bits of the register (CRCRD H for 16 bits; CRC-8: CRCRD H, then SHR 8)
//   reflected (LSB-first) CRCs: the polynomial bit-reversed within its width, right-aligned
//       (CRC-16/USB 0x8005 -> 0xA001; CRC-32 -> 0xEDB88320); the CRC is the low `width` bits
//   any final XOR is done by the program (NOT / XOR)
// CRC Rs, n[, LSB]: shift n (1-16) bits of Rs in; LSB (ir[4]) = reflected: bits go in from bit 0 up
// and the register shifts right; otherwise from bit n-1 down, shifting left.
// The serial feed (SERMODE CRC) uses the serial transfer's own bit order the same way.
// CRCRD Rd, L|H[, CLR]: Rd = 16 bits of the register; CLR puts it back to init.
//
// Timing: one bit per clock in the background (16 clocks at most per CRC); the core waits only
// when it issues CRC or CRCRD while a CRC is still shifting (busy, a flop).
`default_nettype none

module crc_unit (
	input  wire        clk,
	input  wire        rst_n,
	input  wire        restart,
	input  wire [31:0] poly,
	input  wire [31:0] init,
	input  wire        start,      // CRC finishes: shift n bits of data
	input  wire [15:0] data,
	input  wire [3:0]  n,          // 0 = 16
	input  wire        lsb,        // reflected (CRC ... LSB)
	input  wire        clr,        // CRCRD with CLR finishes: back to init
	input  wire        feed,       // serial feed (SERMODE CRC): one bit, when not busy with a CRC
	input  wire        feed_bit,
	input  wire        feed_lsb,   // the serial transfer is LSB-first
	output wire        busy,
	output reg  [31:0] crc
);
	reg  [15:0] sr;                // data bits still to go in, next one at bit 15 (MSB) or bit 0 (LSB)
	reg  [4:0]  left;
	reg         s_lsb;
	assign busy = left != 5'd0;

	wire refl   = busy ? s_lsb : feed_lsb;
	wire in_bit = busy ? (s_lsb ? sr[0] : sr[15]) : feed_bit;
	wire step   = busy || feed;
	wire fb     = (refl ? crc[0] : crc[31]) ^ in_bit;
	wire [31:0] nxt = refl ? ((crc >> 1) ^ (fb ? poly : 32'd0))
	                       : ((crc << 1) ^ (fb ? poly : 32'd0));
	wire [4:0]  nn  = (n == 4'd0) ? 5'd16 : {1'b0, n};

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			crc <= 32'd0; sr <= 16'd0; left <= 5'd0; s_lsb <= 1'b0;
		end else if (restart || clr) begin
			crc <= init; left <= 5'd0;
		end else begin
			if (step) crc <= nxt;
			if (start) begin
				// MSB-first: bit n-1 goes in first, so put it at bit 15
				sr    <= lsb ? data : (data << (5'd16 - nn));
				left  <= nn;
				s_lsb <= lsb;
			end else if (busy) begin
				sr   <= s_lsb ? (sr >> 1) : (sr << 1);
				left <= left - 5'd1;
			end
		end
	end
endmodule
