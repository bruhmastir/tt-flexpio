`default_nettype none

module imem #(
	parameter ADDR_W = 7
	) (
	input  wire              clk,

	input  wire   			 ren,   // Read enable (from PC)
	input  wire [ADDR_W-1:0] raddr, // Read address (from PC)

	input  wire [ADDR_W-1:0] waddr, // Write address (loader or STORE)
	input  wire [15:0]       wdata, // Write data (loader or STORE)
	input  wire              we,    // Write enable (loader or STORE)

	output reg  [15:0]       instr  // Read data (to instruction decoder)
);

	wire [15:0] rdata;

	// Registered write port (step 4b, for timing): every write, from the loader or a STORE, lands
	// one cycle after it is issued. This cuts the HALT -> write select -> 8-to-256 write decode path,
	// and matches the SRAM macro, which registers its inputs (remove these flops when it goes in).
	reg              we_q;
	reg [ADDR_W-1:0] waddr_q;
	reg [15:0]       wdata_q;

	always @(posedge clk) begin
		we_q    <= we;
		waddr_q <= waddr;
		wdata_q <= wdata;
	end

	// Instruction memory
	instruction_memory #(
		.ADDR_W(ADDR_W)
	) u_imem (
		.clk(clk),
		.waddr(waddr_q),
		.wdata(wdata_q),
		.we(we_q),
		.addr(raddr),
		.instr(rdata)
	);

	// Read instruction on clock edge. A fetch of the address with a pending write gets the new word
	// (forward): the memory still holds the old one in that cycle, e.g. a STORE into the next instruction.
	always @(posedge clk) begin
		if (ren) begin
			instr <= (we_q && waddr_q == raddr) ? wdata_q : rdata;
		end
	end
endmodule
