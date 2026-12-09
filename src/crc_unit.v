// CRC unit (v3 helper 1), one per core. Spec: docs/design-notes.md "Helpers", decided 2026-12-09.
//
// Config (shared by both cores, host config registers):
//   poly  0x10-0x13: the polynomial in normal (MSB-first) notation without the top bit, low byte at
//                    0x10, e.g. 0x8005 (CRC-16), 0x04C11DB7 (CRC-32), 0x31 (CRC-8/Maxim), 0x05 (CRC-5)
//   mode  0x14: [4:0] width - 1 (4..31: CRC-5..CRC-32), [5] reflected (LSB-first: the data bits go
//               in from bit 0 up and the register shifts right, as in CRC-16/USB, CRC-32,
//               CRC-8/Maxim), [6] start from all ones (else 0), [7] read out inverted (final XOR)
// Instructions: CRC Rs, n shifts n (1-16) bits of Rs through the register; CRCRD Rd, L|H[, CLR]
// reads 16 bits of the result (and with CLR restarts the register at its start value).
//
// Timing: the unit shifts one bit per clock in the background (16 clocks at most per CRC), so no
// instruction runs a 16-deep XOR chain. The core only waits (busy, a flop) when it issues CRC or
// CRCRD while a previous CRC is still shifting. The polynomial alignment and the read-out shift
// come from config flops and the CRC register, all early in the cycle.
// Normal mode keeps the CRC left-aligned at bit 31, reflected mode right-aligned at bit 0, so the
// feedback bit is always bit 31 or bit 0 and needs no width mux.
`default_nettype none

module crc_unit (
	input  wire        clk,
	input  wire        rst_n,
	input  wire        restart,
	input  wire [31:0] poly,
	input  wire [7:0]  mode,
	input  wire        start,      // CRC finishes: shift n bits of data
	input  wire [15:0] data,
	input  wire [3:0]  n,          // 0 = 16
	input  wire        clr,        // CRCRD with CLR finishes: back to the start value
	input  wire        feed,       // serial feed (SERMODE): one bit, when not busy with a CRC
	input  wire        feed_bit,
	output wire        busy,
	output wire [31:0] value       // the CRC as read: low `width` bits, final XOR applied
);
	wire [4:0] wm1  = mode[4:0];
	wire       refl = mode[5];
	wire [4:0] sh   = 5'd31 - wm1;                 // 32 - width
	// left-aligned polynomial (normal) / bit-reversed, right-aligned (reflected)
	wire [31:0] p_l = poly << sh;
	reg  [31:0] p_rev;
	integer i;
	always @(*) for (i = 0; i < 32; i = i + 1) p_rev[i] = p_l[31 - i];
	wire [31:0] ones  = 32'hFFFF_FFFF;
	wire [31:0] wmask = ones >> sh;                 // low `width` bits
	wire [31:0] init  = !mode[6] ? 32'd0 : refl ? wmask : (wmask << sh);

	reg  [31:0] crc;
	reg  [15:0] sr;                                 // data bits still to go in
	reg  [4:0]  left;
	assign busy = left != 5'd0;

	// the next data bit: MSB-first takes bit n-1 first (sr is pre-aligned to bit 15), LSB-first bit 0
	wire in_bit = busy ? (refl ? sr[0] : sr[15]) : feed_bit;
	wire step   = busy || feed;
	wire fb     = (refl ? crc[0] : crc[31]) ^ in_bit;
	wire [31:0] nxt = refl ? ((crc >> 1) ^ (fb ? p_rev : 32'd0))
	                       : ((crc << 1) ^ (fb ? p_l   : 32'd0));
	wire [4:0]  nn  = (n == 4'd0) ? 5'd16 : {1'b0, n};

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			crc <= 32'd0; sr <= 16'd0; left <= 5'd0;
		end else if (restart || clr) begin
			crc <= init; left <= 5'd0;
		end else begin
			if (step) crc <= nxt;
			if (start) begin
				// MSB-first: put bit n-1 at bit 15; LSB-first: bit 0 stays at bit 0
				sr   <= refl ? data : (data << (5'd16 - nn));
				left <= nn;
			end else if (busy) begin
				sr   <= refl ? (sr >> 1) : (sr << 1);
				left <= left - 5'd1;
			end
		end
	end
	wire [31:0] raw = refl ? crc : (crc >> sh);
	assign value = (raw ^ (mode[7] ? ones : 32'd0)) & wmask;
endmodule
