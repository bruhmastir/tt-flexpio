`default_nettype none

// Instruction memory, 2 ports (port 0: core 0 / loader, port 1: core 1 / loader).
// Each port: a synchronous read (address in on a clock edge, data out after it, held while ren = 0)
// and a write. Two builds with the same instruction timing:
//   USE_SRAM = 0: flip-flops (instruction_memory.v), registered write ports + forwarding.
//   USE_SRAM = 1: the IHP 2-port SRAM macro RM_IHPSG13_2P_512x16_c2_bm_bist (ADDR_W must be 9;
//   step 11: 512 words, the 9th bit is the page, see program_counter.v).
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
	output wire [15:0]       instr1,  // Read data 1 (to core 1)

	// Step 8: which port wins when both write one address in the same cycle (host config, static
	// while running), and a pulse when that happens (in the cycle the writes land)
	input  wire              prio1,   // 0: port 0 wins, 1: port 1 wins
	output wire              collide
);

	generate
		if (USE_SRAM) begin : gen_sram
			// ---------------------------------------------------------------------------------
			// SRAM macro. Each port has ONE address, so a port reads OR writes in a cycle.
			//
			// Writes are registered (we_q, waddr_q, wdata_q), as in the flip-flop build, so they
			// land one cycle after they are issued, and the macro's write inputs come only from
			// these flops. Why: the macro's clock-to-output is up to 5.3 ns, so logic that
			// decided this cycle's write from the instruction coming out of the macro was too
			// late (GDS 2026-12-05: -0.02 ns); and its address/data hold times (up to 1.4 ns)
			// made the flow pad the register-file outputs, which the jump compare also uses.
			//
			// A port's write cycle replaces its fetch. A STORE therefore takes 3 cycles: execute
			// (issue the write; that edge's fetch is thrown away), write (the port is busy, the
			// core waits), refetch pc_e + 1 (program_counter.v, store_wait). The loader only
			// writes through a halted core's port.
			//
			// The macro has no conflict handling between its ports, so:
			//  - both ports write one address in the same cycle: the port picked by prio1 wins (the
			//    other write is dropped; step 8, host config), as in the flip-flop build;
			//  - one port reads the address the other writes in the same cycle: the result is
			//    undefined, so the new data is forwarded (registered at the edge, muxed at the
			//    macro output, held while ren = 0). Same timing as the flip-flop build.
			// A held output always equals the memory: a write (either port) that lands on the
			// address it shows replaces it. The core prefetches one instruction, and a STORE reads
			// its next instruction before its own write lands (program_counter.v).
			// All of this uses only the registered write signals.
			// ---------------------------------------------------------------------------------
			reg         we0_q, we1_q;
			reg  [ADDR_W-1:0] waddr0_q, waddr1_q;
			reg  [15:0] wdata0_q, wdata1_q;
			always @(posedge clk) begin
				we0_q    <= we0;
				waddr0_q <= waddr0;
				wdata0_q <= wdata0;
				we1_q    <= we1;
				waddr1_q <= waddr1;
				wdata1_q <= wdata1;
			end

			wire        clash  = we0_q && we1_q && (waddr0_q == waddr1_q);
			wire        we0_ok = we0_q && !(clash &&  prio1);   // the losing port's write is dropped
			wire        we1_ok = we1_q && !(clash && !prio1);
			assign      collide = clash;
			wire [ADDR_W-1:0] addr0 = we0_q ? waddr0_q : raddr0;
			wire [ADDR_W-1:0] addr1 = we1_q ? waddr1_q : raddr1;
			wire        rd0    = ren0 && !we0_q;
			wire        rd1    = ren1 && !we1_q;

			// Forwarding, in two steps so that the read decision (rd0/rd1, which comes from the core's
			// halt and stall logic) never reaches the 16-bit data flops:
			//  - at the edge where a write lands on the address the output will show, 3 flags per port
			//    record it: fwd_q (show forwarded data), fsrc_q (which port wrote), fnew_q (new now);
			//  - in the next cycle the output shows lw0/lw1, plain copies of the write data that landed
			//    at that edge (loaded every cycle), and fwd_data copies it at the next edge (enable =
			//    fnew_q, a flop) to keep showing it while the output holds.
			// GDS 2026-12-05 (variant A): the old single-step version put rd1 on fwd1_data's load
			// enable, and the hold delay cells needed by the short wdata_q -> fwd_data path sat on the
			// worst setup path (+1.906 ns, 1.2-1.9 ns of hold cells).
			reg  [15:0] lw0, lw1;            // write data that landed at the last edge
			always @(posedge clk) begin
				lw0 <= wdata0_q;
				lw1 <= wdata1_q;
			end

			reg         fwd0_q, fwd1_q;      // the output shows forwarded data
			reg         fsrc0_q, fsrc1_q;    // 0: port 0's write, 1: port 1's
			reg         fnew0_q, fnew1_q;    // forwarded at the last edge: data is in lw*
			reg  [15:0] fwd0_data, fwd1_data;
			reg  [ADDR_W-1:0] ra0_q, ra1_q;  // address the output shows

			// A write lands on the held address (port 0 first: port 0 wins)
			wire hit00 = we0_q && (waddr0_q == ra0_q);
			wire hit10 = we1_q && (waddr1_q == ra0_q);
			wire hit01 = we0_q && (waddr0_q == ra1_q);
			wire hit11 = we1_q && (waddr1_q == ra1_q);

			always @(posedge clk) begin
				fnew0_q <= 1'b0;
				if (rd0) begin
					ra0_q   <= raddr0;
					fwd0_q  <= we1_q && (waddr1_q == raddr0);   // rd0 needs !we0_q, so no clash here
					fnew0_q <= we1_q && (waddr1_q == raddr0);
					fsrc0_q <= 1'b1;
				end else if (hit00 || hit10) begin             // the output follows the write
					fwd0_q  <= 1'b1;
					fnew0_q <= 1'b1;
					fsrc0_q <= (hit00 && hit10) ? prio1 : hit10;   // both: a clash, the winner
				end

				fnew1_q <= 1'b0;
				if (rd1) begin
					ra1_q   <= raddr1;
					fwd1_q  <= we0_q && (waddr0_q == raddr1);
					fnew1_q <= we0_q && (waddr0_q == raddr1);
					fsrc1_q <= 1'b0;
				end else if (hit01 || hit11) begin
					fwd1_q  <= 1'b1;
					fnew1_q <= 1'b1;
					fsrc1_q <= (hit01 && hit11) ? prio1 : hit11;
				end

				if (fnew0_q) fwd0_data <= fsrc0_q ? lw1 : lw0;
				if (fnew1_q) fwd1_data <= fsrc1_q ? lw1 : lw0;
			end

			wire [15:0] fwd0_now = fnew0_q ? (fsrc0_q ? lw1 : lw0) : fwd0_data;
			wire [15:0] fwd1_now = fnew1_q ? (fsrc1_q ? lw1 : lw0) : fwd1_data;

`ifndef SYNTHESIS
`ifdef FUNCTIONAL
			// Simulation only, like instruction_memory.v: start the model at 0 (the real array
			// powers up random) and preload program.hex if the bench has one
			integer i;
			initial begin
				for (i = 0; i < (1 << ADDR_W); i = i + 1)
					u_sram.i_SRAM_2P_behavioral_bm_bist.mem_arr[i] = 16'h0000;
				$readmemh("program.hex", u_sram.i_SRAM_2P_behavioral_bm_bist.mem_arr);
			end
`endif
`endif

			wire [15:0] dout0, dout1;
			assign instr0 = fwd0_q ? fwd0_now : dout0;
			assign instr1 = fwd1_q ? fwd1_now : dout1;

			RM_IHPSG13_2P_512x16_c2_bm_bist u_sram (
				.A_CLK       (clk),
				.A_MEN       (1'b1),
				.A_WEN       (we0_ok),
				.A_REN       (rd0),
				.A_ADDR      (addr0),
				.A_DIN       (wdata0_q),
				.A_DLY       (1'b1),        // mandatory: tie to 1
				.A_DOUT      (dout0),
				.A_BM        (16'hFFFF),    // write all 16 bits
				.A_BIST_CLK  (1'b0),
				.A_BIST_EN   (1'b0),
				.A_BIST_MEN  (1'b0),
				.A_BIST_WEN  (1'b0),
				.A_BIST_REN  (1'b0),
				.A_BIST_ADDR (9'h000),
				.A_BIST_DIN  (16'h0000),
				.A_BIST_BM   (16'h0000),
				.B_CLK       (clk),
				.B_MEN       (1'b1),
				.B_WEN       (we1_ok),
				.B_REN       (rd1),
				.B_ADDR      (addr1),
				.B_DIN       (wdata1_q),
				.B_DLY       (1'b1),
				.B_DOUT      (dout1),
				.B_BM        (16'hFFFF),
				.B_BIST_CLK  (1'b0),
				.B_BIST_EN   (1'b0),
				.B_BIST_MEN  (1'b0),
				.B_BIST_WEN  (1'b0),
				.B_BIST_REN  (1'b0),
				.B_BIST_ADDR (9'h000),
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

			wire clash  = we0_q && we1_q && (waddr0_q == waddr1_q);
			wire we0_ok = we0_q && !(clash &&  prio1);   // the losing port's write is dropped
			wire we1_ok = we1_q && !(clash && !prio1);
			assign collide = clash;

			instruction_memory #(
				.ADDR_W(ADDR_W)
			) u_instruction_memory (
				.clk    (clk),
				.waddr0 (waddr0_q),
				.waddr1 (waddr1_q),
				.wdata0 (wdata0_q),
				.wdata1 (wdata1_q),
				.we0    (we0_ok),
				.we1    (we1_ok),
				.addr0  (raddr0),
				.addr1  (raddr1),
				.instr0 (rdata0),
				.instr1 (rdata1)
			);

			// Read on the clock edge, forwarding a pending write from either port. A held output
			// follows a write that lands on its address (as in the SRAM build).
			reg [ADDR_W-1:0] ra0_q, ra1_q;
			wire [ADDR_W-1:0] a0 = ren0 ? raddr0 : ra0_q;
			wire [ADDR_W-1:0] a1 = ren1 ? raddr1 : ra1_q;
			always @(posedge clk) begin
				if (ren0) ra0_q <= raddr0;
				if (ren1) ra1_q <= raddr1;

				if (we0_ok && (waddr0_q == a0))
					instr0_r <= wdata0_q;
				else if (we1_ok && (waddr1_q == a0))
					instr0_r <= wdata1_q;
				else if (ren0)
					instr0_r <= rdata0;

				if (we0_ok && (waddr0_q == a1))
					instr1_r <= wdata0_q;
				else if (we1_ok && (waddr1_q == a1))
					instr1_r <= wdata1_q;
				else if (ren1)
					instr1_r <= rdata1;
			end
		end
	endgenerate

endmodule
