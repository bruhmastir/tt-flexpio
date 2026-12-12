`timescale 1ns/1ps
`default_nettype none

// Two-port imem bench (step 6b part 1): drives both ports of imem.v directly.
// Checks: writes on both ports at once, same-address write (port 0 wins),
// and forwarding of a pending write to a read on either port.
module tb_imem2p;
	localparam ADDR_W = 9;   // 512 words (step 11); the SRAM build needs 9
`ifdef IMEM_SRAM
	localparam USE_SRAM = 1;   // IVFLAGS=-DIMEM_SRAM ./run.sh imem2p
`else
	localparam USE_SRAM = 0;
`endif

	reg               clk = 0;
	reg               ren0 = 0, ren1 = 0, we0 = 0, we1 = 0;
	reg  [ADDR_W-1:0] raddr0 = 0, raddr1 = 0, waddr0 = 0, waddr1 = 0;
	reg  [15:0]       wdata0 = 0, wdata1 = 0;
	wire [15:0]       instr0, instr1;
	reg               prio1 = 0;
	wire              collide;
	integer           errors = 0;

	always #5 clk = ~clk;

	imem #(.ADDR_W(ADDR_W), .USE_SRAM(USE_SRAM)) dut (
		.clk(clk),
		.ren0(ren0), .raddr0(raddr0), .we0(we0), .waddr0(waddr0), .wdata0(wdata0), .instr0(instr0),
		.ren1(ren1), .raddr1(raddr1), .we1(we1), .waddr1(waddr1), .wdata1(wdata1), .instr1(instr1),
		.prio1(prio1), .collide(collide)
	);

	task check(input [15:0] got, input [15:0] exp, input [8*40-1:0] what);
		if (got !== exp) begin
			$display("FAIL %0s: got %h, expected %h", what, got, exp);
			errors = errors + 1;
		end
	endtask

	// One write cycle on each port (we = 0 to skip a port)
	task write2(input e0, input [ADDR_W-1:0] a0, input [15:0] d0,
	            input e1, input [ADDR_W-1:0] a1, input [15:0] d1);
		begin
			@(negedge clk);
			we0 = e0; waddr0 = a0; wdata0 = d0;
			we1 = e1; waddr1 = a1; wdata1 = d1;
			@(negedge clk);
			we0 = 0; we1 = 0;
		end
	endtask

	// Read both ports, settle well after the registered writes have landed
	task read2(input [ADDR_W-1:0] a0, input [ADDR_W-1:0] a1);
		begin
			@(negedge clk); @(negedge clk);
			ren0 = 1; ren1 = 1; raddr0 = a0; raddr1 = a1;
			@(negedge clk);
			ren0 = 0; ren1 = 0;
		end
	endtask

	initial begin
		// 1. Both ports write different addresses in the same cycle; each port reads both
		write2(1, 8'h10, 16'hAAAA, 1, 8'h20, 16'hBBBB);
		read2(8'h10, 8'h20);
		check(instr0, 16'hAAAA, "port 0 write, read on port 0");
		check(instr1, 16'hBBBB, "port 1 write, read on port 1");
		read2(8'h20, 8'h10);
		check(instr0, 16'hBBBB, "port 1 write, read on port 0");
		check(instr1, 16'hAAAA, "port 0 write, read on port 1");

		// 2. Same address, same cycle: port 0 wins in the array
		write2(1, 8'h30, 16'h0000, 1, 8'h30, 16'h1111);
		read2(8'h30, 8'h30);
		check(instr0, 16'h0000, "same-address write, port 0 wins (rd 0)");
		check(instr1, 16'h0000, "same-address write, port 0 wins (rd 1)");

		// 3. Forwarding: read in the cycle the registered write lands (array still old)
		//    a) port 1 writes, port 0 reads it
		@(negedge clk);
		we1 = 1; waddr1 = 8'h40; wdata1 = 16'hC0DE;
		@(negedge clk);
		we1 = 0; ren0 = 1; raddr0 = 8'h40;
		@(negedge clk);
		ren0 = 0;
		check(instr0, 16'hC0DE, "forward port 1 write to port 0 read");
		//    b) port 0 writes, port 1 reads it
		@(negedge clk);
		we0 = 1; waddr0 = 8'h41; wdata0 = 16'hBEEF;
		@(negedge clk);
		we0 = 0; ren1 = 1; raddr1 = 8'h41;
		@(negedge clk);
		ren1 = 0;
		check(instr1, 16'hBEEF, "forward port 0 write to port 1 read");
		//    c) both write the same address, forward must agree with the array (port 0).
		//       The flip-flop build can read on a port in the cycle its own write lands; the SRAM
		//       cannot (one address per port: that cycle is the write), so it reads a cycle later.
		@(negedge clk);
		we0 = 1; waddr0 = 8'h50; wdata0 = 16'h5A5A;
		we1 = 1; waddr1 = 8'h50; wdata1 = 16'hA5A5;
		@(negedge clk);
		we0 = 0; we1 = 0;
		if (USE_SRAM) begin
			#1 check({15'd0, dut.gen_sram.we1_ok}, 16'd0, "sram: port 1 write blocked on clash");
			@(negedge clk);
		end
		ren0 = 1; ren1 = 1; raddr0 = 8'h50; raddr1 = 8'h50;
		@(negedge clk);
		ren0 = 0; ren1 = 0;
		check(instr0, 16'h5A5A, "same-address write, port 0 wins (rd 0)");
		check(instr1, 16'h5A5A, "same-address write, port 0 wins (rd 1)");

		// 4. ren low holds the output
		@(negedge clk);
		raddr0 = 8'h10; raddr1 = 8'h20;
		@(negedge clk);
		check(instr0, 16'h5A5A, "ren0 = 0 holds instr0");
		check(instr1, 16'h5A5A, "ren1 = 0 holds instr1");

		// 5. SRAM only (writes are registered: issued in one cycle, land at the end of the next)
		if (USE_SRAM) begin
			// a) the other port reads the address in the cycle the write lands: forwarded, held
			@(negedge clk);
			we1 = 1; waddr1 = 8'h60; wdata1 = 16'h6060;
			@(negedge clk);
			we1 = 0; ren0 = 1; raddr0 = 8'h60;
			@(negedge clk);
			ren0 = 0;
			check(instr0, 16'h6060, "sram: forward port 1 -> 0 in the landing cycle");
			@(negedge clk);
			check(instr0, 16'h6060, "sram: forwarded word held, ren0 = 0");
			// b) same, port 0 -> port 1; the next read comes from the array, no forward
			we0 = 1; waddr0 = 8'h61; wdata0 = 16'h6161;
			@(negedge clk);
			we0 = 0; ren1 = 1; raddr1 = 8'h61;
			@(negedge clk);
			check(instr1, 16'h6161, "sram: forward port 0 -> 1 in the landing cycle");
			ren1 = 0;
			@(negedge clk);
			check(instr1, 16'h6161, "sram: forwarded word held, ren1 = 0");
			ren1 = 1; raddr1 = 8'h10;
			@(negedge clk);
			ren1 = 0;
			check(instr1, 16'hAAAA, "sram: forward cleared on next read");
			// c) a port's own write cycle does not change its output, even with ren = 1
			we0 = 1; waddr0 = 8'h62; wdata0 = 16'h6262;
			@(negedge clk);
			we0 = 0; ren0 = 1; raddr0 = 8'h20;
			@(negedge clk);
			ren0 = 0;
			check(instr0, 16'h6060, "sram: port 0 write cycle keeps instr0");
			we1 = 1; waddr1 = 8'h65; wdata1 = 16'h6565;
			@(negedge clk);
			we1 = 0; ren1 = 1; raddr1 = 8'h20;
			@(negedge clk);
			ren1 = 0;
			check(instr1, 16'hAAAA, "sram: port 1 write cycle keeps instr1");
			// d) a write to a DIFFERENT address than the other port reads is not forwarded
			we0 = 1; waddr0 = 8'h63; wdata0 = 16'h6363;
			@(negedge clk);
			we0 = 0; ren1 = 1; raddr1 = 8'h20;
			@(negedge clk);
			ren1 = 0;
			check(instr1, 16'hBBBB, "sram: other-address write not forwarded (0 -> 1)");
			we1 = 1; waddr1 = 8'h66; wdata1 = 16'h6666;
			@(negedge clk);
			we1 = 0; ren0 = 1; raddr0 = 8'h10;
			@(negedge clk);
			ren0 = 0;
			check(instr0, 16'hAAAA, "sram: other-address write not forwarded (1 -> 0)");
			// e) the written words are in the array
			ren0 = 1; raddr0 = 8'h62; ren1 = 1; raddr1 = 8'h65;
			@(negedge clk);
			ren0 = 0; ren1 = 0;
			check(instr0, 16'h6262, "sram: port 0 write landed");
			check(instr1, 16'h6565, "sram: port 1 write landed");
			// f) a held output follows a write that lands on its address (step 10), from either
			//    port, and keeps it while held; an unrelated write leaves it alone.
			//    instr0 holds 0x62, instr1 holds 0x65 (ren = 0 throughout)
			we1 = 1; waddr1 = 8'h65; wdata1 = 16'h7171;                 // port 1 own write
			@(negedge clk); we1 = 0;
			@(negedge clk); check(instr1, 16'h7171, "sram: held 1 follows own write");
			@(negedge clk); check(instr1, 16'h7171, "sram: held 1 keeps own write");
			we0 = 1; waddr0 = 8'h65; wdata0 = 16'h7272;                 // port 0 -> held 1
			@(negedge clk); we0 = 0;
			@(negedge clk); check(instr1, 16'h7272, "sram: held 1 follows port 0 write");
			@(negedge clk); check(instr1, 16'h7272, "sram: held 1 keeps port 0 write");
			we0 = 1; waddr0 = 8'h62; wdata0 = 16'h7373;                 // port 0 own write
			@(negedge clk); we0 = 0;
			@(negedge clk); check(instr0, 16'h7373, "sram: held 0 follows own write");
			@(negedge clk); check(instr0, 16'h7373, "sram: held 0 keeps own write");
			we1 = 1; waddr1 = 8'h62; wdata1 = 16'h7474;                 // port 1 -> held 0
			@(negedge clk); we1 = 0;
			@(negedge clk); check(instr0, 16'h7474, "sram: held 0 follows port 1 write");
			we1 = 1; waddr1 = 8'h99; wdata1 = 16'h7575;                 // unrelated writes
			we0 = 1; waddr0 = 8'h98; wdata0 = 16'h7676;
			@(negedge clk); we0 = 0; we1 = 0;
			@(negedge clk); check(instr0, 16'h7474, "sram: unrelated write keeps held 0");
			check(instr1, 16'h7272, "sram: unrelated write keeps held 1");
			@(negedge clk); check(instr0, 16'h7474, "sram: held 0 still kept");
		end
		// g) Write priority (step 8), both builds. Both outputs hold address 0x70; both ports write it
		//    in one cycle: the winner's word lands in the array and on both held outputs, collide
		//    pulses in the landing cycle. Then the same with the other priority.
		begin : prio_cases
			integer k;
			for (k = 0; k < 2; k = k + 1) begin
				@(negedge clk);
				prio1 = k;
				ren0 = 1; ren1 = 1; raddr0 = 8'h70; raddr1 = 8'h70;
				@(negedge clk);
				ren0 = 0; ren1 = 0;
				check({15'd0, collide}, 16'd0, "no collide before");
				we0 = 1; waddr0 = 8'h70; wdata0 = 16'hA000 + k;
				we1 = 1; waddr1 = 8'h70; wdata1 = 16'hB000 + k;
				@(negedge clk);
				we0 = 0; we1 = 0;
				check({15'd0, collide}, 16'd1, "collide in the landing cycle");
				@(negedge clk);
				check({15'd0, collide}, 16'd0, "collide is a pulse");
				check(instr0, k ? 16'hB001 : 16'hA000, "held 0 follows the winner");
				check(instr1, k ? 16'hB001 : 16'hA000, "held 1 follows the winner");
				ren0 = 1; ren1 = 1;
				@(negedge clk);
				ren0 = 0; ren1 = 0;
				check(instr0, k ? 16'hB001 : 16'hA000, "array holds the winner (rd 0)");
				check(instr1, k ? 16'hB001 : 16'hA000, "array holds the winner (rd 1)");
			end
			// a different-address double write is no collision
			@(negedge clk);
			we0 = 1; waddr0 = 8'h71; wdata0 = 16'h7171;
			we1 = 1; waddr1 = 8'h72; wdata1 = 16'h7272;
			@(negedge clk);
			we0 = 0; we1 = 0;
			check({15'd0, collide}, 16'd0, "different addresses: no collide");
			prio1 = 0;
		end
		if (errors == 0) $display("ALL PASS");
		else             $display("%0d FAILURES", errors);
		$finish;
	end
endmodule
