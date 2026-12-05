`default_nettype none

// Instruction memory, 2 ports (port 0: core 0 / loader, port 1: core 1 / loader).
// Each port: a synchronous read (address in on a clock edge, data out after it, held while ren = 0)
// and a write. Two builds with the same instruction timing:
//   USE_SRAM = 0: flip-flops (instruction_memory.v), registered write ports + forwarding.
//   USE_SRAM = 1: the IHP 2-port SRAM macro RM_IHPSG13_2P_256x16_c2_bm_bist (ADDR_W must be 8).
module imem #(
	parameter ADDR_W   = 7,
	parameter USE_SRAM = 0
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

	output wire [15:0]       instr0,  // Read data 0 (to core 0 / loader)
	output wire [15:0]       instr1   // Read data 1 (to core 1)
);

	generate
		if (USE_SRAM) begin : gen_sram
			// ---------------------------------------------------------------------------------
			// SRAM macro. Each port has ONE address, so a port reads OR writes in a cycle.
			// That always fits: a STORE writes in its execute cycle, when the fetch that the
			// same edge would do is thrown away anyway (STORE refetches the next word in its
			// second cycle and then reads the new data straight from the array). The loader only
			// writes through a halted core's port. So no write registers and no same-port forward.
			//
			// The macro has no conflict handling between its ports, so:
			//  - both ports write one address in the same cycle: port 0 wins (port 1's write is
			//    dropped), as in the flip-flop build;
			//  - one port reads the address the other writes in the same cycle: the result is
			//    undefined, so the new data is forwarded. The match is registered at the edge and
			//    selected at the macro output; it holds with the output while ren = 0.
			// Note: the other core sees a STORE one cycle earlier than in the flip-flop build
			// (whose write ports are registered).
			// ---------------------------------------------------------------------------------
			// Only the macro's write enable needs the clash compare (port 0 wins). The read and
			// forward controls use the raw we1: in a clash cycle port 1 is writing (STORE or
			// loader), so its read is not needed either. This keeps the address compare off
			// the timing path SRAM out -> decode -> STORE address -> forward flop enable
			// (it was the worst path, -0.02 ns at the slow corner, GDS run on 2026-12-05).
			wire        we1_ok = we1 && !(we0 && (waddr0 == waddr1));   // port 0 wins
			wire [7:0]  addr0  = we0 ? waddr0 : raddr0;
			wire [7:0]  addr1  = we1 ? waddr1 : raddr1;
			wire        rd0    = ren0 && !we0;
			wire        rd1    = ren1 && !we1;

			reg         fwd0_q, fwd1_q;   // the output shows forwarded data
			reg  [15:0] fwd0_data, fwd1_data;
			always @(posedge clk) begin
				if (rd0) begin
					fwd0_q    <= we1 && (waddr1 == raddr0);   // rd0 needs !we0, so a clash never gets here
					fwd0_data <= wdata1;
				end
				if (rd1) begin
					fwd1_q    <= we0 && (waddr0 == raddr1);
					fwd1_data <= wdata0;
				end
			end

`ifndef SYNTHESIS
`ifdef FUNCTIONAL
			// Simulation only, like instruction_memory.v: start the model at 0 (the real array
			// powers up random) and preload program.hex if the bench has one
			integer i;
			initial begin
				for (i = 0; i < 256; i = i + 1)
					u_sram.i_SRAM_2P_behavioral_bm_bist.mem_arr[i] = 16'h0000;
				$readmemh("program.hex", u_sram.i_SRAM_2P_behavioral_bm_bist.mem_arr);
			end
`endif
`endif

			wire [15:0] dout0, dout1;
			assign instr0 = fwd0_q ? fwd0_data : dout0;
			assign instr1 = fwd1_q ? fwd1_data : dout1;

			RM_IHPSG13_2P_256x16_c2_bm_bist u_sram (
				.A_CLK       (clk),
				.A_MEN       (1'b1),
				.A_WEN       (we0),
				.A_REN       (rd0),
				.A_ADDR      (addr0),
				.A_DIN       (wdata0),
				.A_DLY       (1'b1),        // mandatory: tie to 1
				.A_DOUT      (dout0),
				.A_BM        (16'hFFFF),    // write all 16 bits
				.A_BIST_CLK  (1'b0),
				.A_BIST_EN   (1'b0),
				.A_BIST_MEN  (1'b0),
				.A_BIST_WEN  (1'b0),
				.A_BIST_REN  (1'b0),
				.A_BIST_ADDR (8'h00),
				.A_BIST_DIN  (16'h0000),
				.A_BIST_BM   (16'h0000),
				.B_CLK       (clk),
				.B_MEN       (1'b1),
				.B_WEN       (we1_ok),
				.B_REN       (rd1),
				.B_ADDR      (addr1),
				.B_DIN       (wdata1),
				.B_DLY       (1'b1),
				.B_DOUT      (dout1),
				.B_BM        (16'hFFFF),
				.B_BIST_CLK  (1'b0),
				.B_BIST_EN   (1'b0),
				.B_BIST_MEN  (1'b0),
				.B_BIST_WEN  (1'b0),
				.B_BIST_REN  (1'b0),
				.B_BIST_ADDR (8'h00),
				.B_BIST_DIN  (16'h0000),
				.B_BIST_BM   (16'h0000)
			);
		end else begin : gen_flops
			wire [15:0] rdata0;
			wire [15:0] rdata1;
			reg  [15:0] instr0_r, instr1_r;
			assign instr0 = instr0_r;
			assign instr1 = instr1_r;

			// Registered write ports (for timing): every write, from the loader or a STORE, lands
			// one cycle after it is issued. This cuts the HALT -> write select -> 8-to-256 write
			// decode path.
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

			// Read on the clock edge, forwarding a pending write from either port
			always @(posedge clk) begin
				if (ren0) begin
					if (we0_q && (waddr0_q == raddr0))
						instr0_r <= wdata0_q;
					else if (we1_q && (waddr1_q == raddr0))
						instr0_r <= wdata1_q;
					else
						instr0_r <= rdata0;
				end

				if (ren1) begin
					if (we0_q && (waddr0_q == raddr1))
						instr1_r <= wdata0_q;
					else if (we1_q && (waddr1_q == raddr1))
						instr1_r <= wdata1_q;
					else
						instr1_r <= rdata1;
				end
			end
		end
	endgenerate

endmodule
