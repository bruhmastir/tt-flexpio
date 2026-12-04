`default_nettype none

// Host configuration registers (v2 step 6b part 4). Written by the loader while halted with
// CONFIG = 1: the address byte is the register number, the value is the low byte of the word.
//   0x00  enabled-cores mask, reset 01 (only core 0 runs). A disabled core stays halted.
//   0x01  pin owners (bit i = owner of pin i), reset 00. A write also loads the pin driver's
//         owner register (`owner_we`, one cycle after the write), so the host sets every pin's owner at once.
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
	output reg                  owner_we
);

	localparam [7:0] ADDR_ENABLED = 8'h00;
	localparam [7:0] ADDR_OWNERS  = 8'h01;

	// Reset: only core 0 enabled
	localparam [NUM_CORES-1:0] ENABLED_RESET = 1;

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			enabled <= ENABLED_RESET;
			owners  <= 8'h00;
		end else if (we) begin
			case (addr)
				ADDR_ENABLED: enabled <= wdata[NUM_CORES-1:0];
				ADDR_OWNERS:  owners  <= wdata;
				default: ;   // ignore unknown registers
			endcase
		end
	end

	// Pulse one cycle AFTER the write, so the pin driver loads the new `owners`, not the old one
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) owner_we <= 1'b0;
		else        owner_we <= we && (addr == ADDR_OWNERS);
	end

	wire [7:0] enabled_byte = enabled;   // zero-extended
	assign rdata = (addr == ADDR_ENABLED) ? enabled_byte :
	               (addr == ADDR_OWNERS)  ? owners       : 8'h00;

endmodule
