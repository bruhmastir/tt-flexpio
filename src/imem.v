`default_nettype none

module imem #( 
	parameter ADDR_W = 7
	) (
	input  wire              clk,

	input  wire   			 ren,   // Read enable (from PC)
	input  wire [ADDR_W-1:0] raddr, // Read address (from PC)
	
	input  wire [ADDR_W-1:0] waddr, // Write address (from register file)
	input  wire [15:0]       wdata, // Write data (from register file)
	input  wire              we,    // Write enable (from register file)
	
	output reg  [15:0]       instr  // Read data (to instruction decoder)
);

	wire [15:0] rdata;

	// Instruction memory
	instruction_memory #(
		.ADDR_W(ADDR_W)
	) u_imem (
		.clk(clk),
		.waddr(waddr),
		.wdata(wdata),
		.we(we),
		.addr(raddr),
		.instr(rdata)
	);

	// Read instruction on clock edge
	always @(posedge clk) begin
		if (ren) begin
			instr <= rdata;
		end
	end
endmodule
