`default_nettype none

// Host configuration registers (v2 step 6b part 4). Written by the loader while halted with
// CONFIG = 1: the address byte is the register number, the value is the low byte of the word.
//   0x00  enabled-cores mask, reset 01 (only core 0 runs). A disabled core stays halted.
//   0x01  pin owners (bit i = owner of pin i), reset 00. A write also loads the pin driver's
//         owner register (`owner_we`, one cycle after the write), so the host sets every pin's owner at once.
//   0x02  page write masks (step 8): bit 2i + p = 1 lets core i's STORE write page p. Reset 0F:
//         every core may write every page, as before step 8; the host narrows it while halted.
//   0x03  write priority: bit 0 = 1 makes core 1's port win a same-address double write (reset 0:
//         port 0 wins, as before).
//   0x04  sticky memory flags, bits [2i] protection fault and [2i+1] write collision of core i.
//         Set by the hardware while running; writing a 1 to a bit clears it.
// Other register numbers are ignored and read back as 0.
module config_regs #(
	parameter NUM_CORES = 2
) (
	input  wire                 clk,
	input  wire                 rst_n,

	input  wire                 we,
	input  wire [7:0]           addr,
	input  wire [7:0]           wdata,

	output wire [7:0]           rdata,

	output reg  [NUM_CORES-1:0] enabled,
	output reg  [7:0]           owners,
	output reg                  owner_we,

	output reg  [2*NUM_CORES-1:0] wmask,       // page write masks
	output reg                    prio1,       // 1: port 1 wins a same-address double write
	input  wire [NUM_CORES-1:0]   fault_set,   // a STORE outside its mask was dropped
	input  wire [NUM_CORES-1:0]   coll_set,    // a same-address double write involved core i's port
	output reg  [2*NUM_CORES-1:0] mflags       // sticky: [2i] fault, [2i+1] collision
);

	localparam [7:0] ADDR_ENABLED = 8'h00;
	localparam [7:0] ADDR_OWNERS  = 8'h01;
	localparam [7:0] ADDR_WMASK   = 8'h02;
	localparam [7:0] ADDR_PRIO    = 8'h03;
	localparam [7:0] ADDR_MFLAGS  = 8'h04;

	// Reset: only core 0 enabled
	localparam [NUM_CORES-1:0] ENABLED_RESET = 1;

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			enabled <= ENABLED_RESET;
			owners  <= 8'h00;
			wmask   <= {(2*NUM_CORES){1'b1}};
			prio1   <= 1'b0;
		end else if (we) begin
			case (addr)
				ADDR_ENABLED: enabled <= wdata[NUM_CORES-1:0];
				ADDR_OWNERS:  owners  <= wdata;
				ADDR_WMASK:   wmask   <= wdata[2*NUM_CORES-1:0];
				ADDR_PRIO:    prio1   <= wdata[0];
				default: ;   // ignore unknown registers
			endcase
		end
	end

	// Sticky flags: set by the hardware, cleared by writing 1s (a set in the same cycle wins)
	integer c;
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) mflags <= {(2*NUM_CORES){1'b0}};
		else begin
			if (we && addr == ADDR_MFLAGS) mflags <= mflags & ~wdata[2*NUM_CORES-1:0];
			for (c = 0; c < NUM_CORES; c = c + 1) begin
				if (fault_set[c]) mflags[2*c]     <= 1'b1;
				if (coll_set[c])  mflags[2*c + 1] <= 1'b1;
			end
		end
	end

	// Pulse one cycle AFTER the write, so the pin driver loads the new `owners`, not the old one
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) owner_we <= 1'b0;
		else        owner_we <= we && (addr == ADDR_OWNERS);
	end

	wire [7:0] enabled_byte = enabled;   // zero-extended
	assign rdata = (addr == ADDR_ENABLED) ? enabled_byte :
	               (addr == ADDR_OWNERS)  ? owners       :
	               (addr == ADDR_WMASK)   ? {{(8-2*NUM_CORES){1'b0}}, wmask}  :
	               (addr == ADDR_PRIO)    ? {7'd0, prio1} :
	               (addr == ADDR_MFLAGS)  ? {{(8-2*NUM_CORES){1'b0}}, mflags} : 8'h00;

endmodule
