`default_nettype none

module imem #(
	parameter ADDR_W = 7
) (
	input  wire              clk,

	input  wire              ren1,    // Read enable 1 (from PC 1)
	input  wire [ADDR_W-1:0] raddr1,  // Read address 1 (from PC 1)
	input  wire              ren0,    // Read enable 0 (from PC 0)
	input  wire [ADDR_W-1:0] raddr0,  // Read address 0 (from PC 0)

	input  wire [ADDR_W-1:0] waddr0,  // Write address 0 (loader or STORE)
	input  wire [15:0]       wdata0,  // Write data 0 (loader or STORE)
	input  wire              we0,     // Write enable 0 (loader or STORE)

	input  wire [ADDR_W-1:0] waddr1,  // Write address 1 (loader or STORE)
	input  wire [15:0]       wdata1,  // Write data 1 (loader or STORE)
	input  wire              we1,     // Write enable 1 (loader or STORE)

	output reg  [15:0]       instr0,  // Read data 0 (to core 0 / loader)
	output reg  [15:0]       instr1   // Read data 1 (to core 1)
);

	wire [15:0] rdata0;
	wire [15:0] rdata1;

	// Registered write ports (for timing): every write, from the loader or a STORE, lands
	// one cycle after it is issued. This cuts the HALT -> write select -> 8-to-256 write decode path,
	// and matches the SRAM macro, which registers its inputs (remove these flops when it goes in).
	reg              we0_q, we1_q;
	reg [ADDR_W-1:0] waddr0_q, waddr1_q;
	reg [15:0]       wdata0_q, wdata1_q;

	always @(posedge clk) begin
		we0_q    <= we0;
		waddr0_q <= waddr0;
		wdata0_q <= wdata0;
		we1_q    <= we1;
		waddr1_q <= waddr1;
		wdata1_q <= wdata1;
	end

	// Instruction memory instantiation
	instruction_memory #(
		.ADDR_W(ADDR_W)
	) u_instruction_memory (
		.clk    (clk),
		.waddr0 (waddr0_q),
		.waddr1 (waddr1_q),
		.wdata0 (wdata0_q),
		.wdata1 (wdata1_q),
		.we0    (we0_q),
		.we1    (we1_q),
		.addr0  (raddr0),
		.addr1  (raddr1),
		.instr0 (rdata0),
		.instr1 (rdata1)
	);

	// Read instruction on clock edge with write forwarding across both write ports
	always @(posedge clk) begin
		if (ren0) begin
			if (we0_q && (waddr0_q == raddr0))
				instr0 <= wdata0_q;
			else if (we1_q && (waddr1_q == raddr0))
				instr0 <= wdata1_q;
			else
				instr0 <= rdata0;
		end

		if (ren1) begin
			if (we0_q && (waddr0_q == raddr1))
				instr1 <= wdata0_q;
			else if (we1_q && (waddr1_q == raddr1))
				instr1 <= wdata1_q;
			else 
				instr1 <= rdata1;
		end
	end

endmodule
