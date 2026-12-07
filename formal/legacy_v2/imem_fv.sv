// Formal check of imem.v, the 512-word memory both cores share, in both builds (the SRAM macro
// with its forwarding logic, and the flip-flop fallback). Every input is unconstrained: reads,
// writes, addresses, data and the priority bit change freely every cycle.
//
// Reference: a write lands one clock after it is issued; if both ports write the same word at
// once, port `prio1` wins and `collide` is high. For one arbitrary word A the harness keeps the
// value the reference says it holds, and checks, every cycle:
//   - a port whose last read was of A shows exactly that value, including when the word is
//     written later (a held output follows writes) and when the other port writes it in the
//     same cycle as the read (forwarding)
//   - collide is high exactly when both ports write the same word
// Interface rule, SRAM build only (the cores and the loader keep it): a port does not read in
// the cycle its own write lands.
// Bounded check (depth in imem.sby) from any starting state of the memory and its registers.
`default_nettype none

module imem_fv #(parameter USE_SRAM = 1) (
	input wire        clk,
	input wire        ren0, ren1, we0, we1, prio1,
	input wire [8:0]  raddr0, raddr1, waddr0, waddr1,
	input wire [15:0] wdata0, wdata1
);
	wire [15:0] instr0, instr1;
	wire        collide;

	imem #(.ADDR_W(9), .USE_SRAM(USE_SRAM)) dut (
		.clk(clk), .ren0(ren0), .raddr0(raddr0), .ren1(ren1), .raddr1(raddr1),
		.waddr0(waddr0), .wdata0(wdata0), .we0(we0), .waddr1(waddr1), .wdata1(wdata1), .we1(we1),
		.instr0(instr0), .instr1(instr1), .prio1(prio1), .collide(collide)
	);

	(* anyconst *) reg [8:0] A;
	reg init = 1'b1;
	always @(posedge clk) init <= 1'b0;

	// Writes issued last cycle land at this edge
	reg        pw0 = 1'b0, pw1 = 1'b0;
	reg [8:0]  pa0, pa1;
	reg [15:0] pd0, pd1;
	always @(posedge clk) begin
		pw0 <= we0; pa0 <= waddr0; pd0 <= wdata0;
		pw1 <= we1; pa1 <= waddr1; pd1 <= wdata1;
	end
	wire clash = pw0 && pw1 && pa0 == pa1;
	wire l0 = pw0 && pa0 == A && !(clash && prio1);
	wire l1 = pw1 && pa1 == A && !(clash && !prio1);

	reg [15:0] S;            // the reference value of word A, once written (sv)
	reg        sv = 1'b0;
	always @(posedge clk) begin
		if (l0) S <= pd0;
		if (l1) S <= pd1;
		if (l0 || l1) sv <= 1'b1;
	end

	reg [8:0] ra0, ra1;      // last address each port read
	reg       rv0 = 1'b0, rv1 = 1'b0;
	always @(posedge clk) begin
		if (ren0) begin ra0 <= raddr0; rv0 <= 1'b1; end
		if (ren1) begin ra1 <= raddr1; rv1 <= 1'b1; end
	end

	// The design's registers start anywhere; the first cycle only settles them (no read counted)
	always @(*) if (init) assume (!ren0 && !ren1);

	generate if (USE_SRAM) begin : g_rule
		always @(*) begin
			assume (!(ren0 && pw0));
			assume (!(ren1 && pw1));
		end
	end endgenerate

	always @(*) begin
		if (!init) begin
			if (rv0 && sv && ra0 == A) assert (instr0 == S);
			if (rv1 && sv && ra1 == A) assert (instr1 == S);
			assert (collide == clash);
		end
	end

	always @(*) begin
		cover (!init && rv0 && sv && ra0 == A && clash);
		cover (!init && rv1 && sv && ra1 == A && ren0 && pw1 && pa1 == raddr0);
	end
endmodule
