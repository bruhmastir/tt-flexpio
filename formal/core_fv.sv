// Formal harness for the v3 core (src/core.v): control flow, fetch addressing and timing against
// an independent model, for ANY instruction stream, pin levels, memory data, mailbox replies,
// HALT and RESTART. For every instruction that completes (f_retire; a LOAD in its first cycle):
//   1. it is the instruction the model expects: pc_e == model PC (jumps, CALL/RET with the 4-deep
//      return stack, conditional branches with the core's own decision, RESTART to 0), so HALT /
//      resume never skips or repeats one;
//   2. the instruction register came from the address the core fetched it from;
//   3. timing: a control instruction (JMP, CALL, RET, BR, BRBIT, DJNZ) is followed by exactly 1
//      bubble, a LOAD by 1 (its second cycle), anything else by none (while HALT stays low);
//   4. no side effect while halted, and pin, memory, CSTORE and PINOWN requests only in the cycle
//      the instruction completes (side-set: in its first execute cycle).
`default_nettype none

module core_fv (
	input wire        clk,
	input wire        halted,
	input wire        restart,
	input wire [31:0] instr,
	input wire [15:0] dm_rdata,
	input wire [23:0] pins_in,
	input wire [7:0]  own_held,
	input wire        mbox_send_stall, mbox_recv_stall, mbox_recv_wr,
	input wire [15:0] mbox_recv_data,
	input wire [7:0]  mbox_in_map, mbox_out_map,
	input wire        h2c_empty, c2h_full,        // host FIFO states: free, so PUSH / PULL may stall
	input wire [7:0]  h2c_head
);
	`include "flexpio_isa.vh"

	reg init = 1'b1;
	always @(posedge clk) init <= 1'b0;
	wire rst_n = !init;

	wire [8:0]  fetch_addr, pc_e, cs_addr;
	wire        cs_we, dm_rd, dm_wr, out_we, ss_we, own_we, mbox_send_req, mbox_recv_req;
	wire [31:0] f_ir;
	wire        f_exec, f_retire, f_take, f_advance;
	wire [8:0]  f_jt;
	wire        c2h_wr, h2c_rd, irq_set;

	core dut (
		.clk(clk), .rst_n(rst_n), .halted(halted), .restart(restart), .step(1'b0),   // STEP: covered by test_step, not here
		.fetch_addr(fetch_addr), .instr(instr),
		.cs_we(cs_we), .cs_core(), .cs_addr(cs_addr), .cs_data(),
		.dm_rd(dm_rd), .dm_wr(dm_wr), .dm_addr(), .dm_word(), .dm_wdata(), .dm_rdata(dm_rdata),
		.pins_in(pins_in), .out_we(out_we), .out_g(), .out_val(), .out_mask(), .out_mode(),
		.ss_we(ss_we), .ss_val(), .own_we(own_we), .own_g(), .own_mask(), .own_free(), .own_held(own_held),
		.alt_sel(), .alt_out(),
		.mbox_send_req(mbox_send_req), .mbox_recv_req(mbox_recv_req), .mbox_core_sel(), .mbox_send_data(),
		.mbox_send_stall(mbox_send_stall), .mbox_recv_stall(mbox_recv_stall), .mbox_recv_wr(mbox_recv_wr),
		.mbox_recv_data(mbox_recv_data), .mbox_in_map(mbox_in_map), .mbox_out_map(mbox_out_map),
		.h2c_head(h2c_head), .h2c_empty(h2c_empty), .h2c_level(4'd0), .c2h_full(c2h_full), .c2h_level(4'd0),
		.crc_poly(32'd0), .crc_init(32'd0),
		.c2h_wr(c2h_wr), .c2h_data(), .h2c_rd(h2c_rd), .irq_set(irq_set),
		.dbg_reg(4'd0), .dbg_reg_data(), .pc_e(pc_e), .status0(), .stack_depth(),
		.f_ir(f_ir), .f_exec(f_exec), .f_retire(f_retire), .f_take(f_take), .f_advance(f_advance), .f_jt(f_jt)
	);

	// The core's resume cycle (core.v: halted fell, no restart): it refetches, so 1 extra bubble
	reg  halted_q = 1'b1;
	always @(posedge clk) halted_q <= rst_n ? halted : 1'b1;
	wire resume = halted_q && !halted && !restart;

	// ---- environment ----
	always @(*) begin
		if (init) assume (!restart);
		if (mbox_send_stall) assume (mbox_send_req);      // the mailbox stalls only the asker
		if (mbox_recv_stall) assume (mbox_recv_req);
	end

	// ---- model ----
	wire [5:0] op   = f_ir[31:26];
	wire       ctl  = op == OP_JMP || op == OP_CALL || op == OP_RET || op == OP_BR || op == OP_BRI
	               || op == OP_BRBIT || op == OP_DJNZ || op == OP_JMPR || op == OP_BRQ;
	wire       cond = op == OP_BR || op == OP_BRI || op == OP_BRBIT || op == OP_DJNZ || op == OP_BRQ;
	wire [8:0] next = pc_e + 9'd1;

	reg [8:0] m_pc = 9'd0, s0 = 9'd0, s1 = 9'd0, s2 = 9'd0, s3 = 9'd0;
	reg       gap_need = 1'b0;       // bubbles the last completed instruction must be followed by (0 or 1)
	reg [1:0] gap = 2'd0;            // bubbles seen since
	reg       gap_ok = 1'b0;
	reg [8:0] rd_q = 9'd0, ir_q = 9'd0;
	reg       rd_ok = 1'b0, ir_ok = 1'b0;

	always @(posedge clk) begin
		if (!rst_n) begin
			gap_ok <= 1'b0;
		end else begin
			rd_q <= fetch_addr; rd_ok <= 1'b1;               // port A reads every cycle
			if (f_advance) begin ir_q <= rd_q; ir_ok <= rd_ok; end

			if (halted || restart || resume) gap_ok <= 1'b0;
			else if (!f_retire && gap != 2'd3) gap <= gap + 2'd1;

			if (restart) begin
				m_pc <= 9'd0; {s0, s1, s2, s3} <= 0;
			end else if (f_retire) begin
				gap <= 2'd0; gap_ok <= 1'b1;
				gap_need <= ctl || op == OP_LOAD;
				m_pc <= next;
				case (op)
					OP_JMP:  m_pc <= f_ir[8:0];
					OP_CALL: begin m_pc <= f_ir[8:0]; {s3, s2, s1, s0} <= {s2, s1, s0, next}; end
					OP_RET:  begin m_pc <= s0; {s3, s2, s1, s0} <= {9'd0, s3, s2, s1}; end
					OP_JMPR: m_pc <= f_jt;          // base + Ra: the core's own sum (Ra is not modelled)
					default: if (cond && f_take) m_pc <= f_ir[8:0];
				endcase
			end
		end
	end

	always @(*) begin
		if (rst_n) begin
			// 1, 2
			if (f_retire) assert (pc_e == m_pc);
			if (f_exec && ir_ok) assert (ir_q == pc_e);
			// 3 (only while nothing stopped the core since the last instruction completed)
			if (gap_ok && !halted && !restart && !resume) begin
				if (gap < {1'b0, gap_need}) assert (!f_exec);
				if (gap == {1'b0, gap_need}) assert (f_exec);
			end
			// 4
			if (out_we || own_we || cs_we || dm_wr || dm_rd || c2h_wr || h2c_rd || irq_set) assert (f_retire);
			if (c2h_wr) assert (!c2h_full);
			if (h2c_rd) assert (!h2c_empty);
			if (ss_we || mbox_send_req || mbox_recv_req) assert (f_exec);
			if (halted) assert (!out_we && !ss_we && !own_we && !cs_we && !dm_wr && !dm_rd && !c2h_wr && !h2c_rd && !irq_set
			                    && !mbox_send_req && !mbox_recv_req);
		end
	end

	// Reachability
	reg resumed = 1'b0;
	always @(posedge clk) begin
		if (resume) resumed <= 1'b1;
		else if (f_retire) resumed <= 1'b0;
	end
	always @(*) if (rst_n) begin
		cover (f_retire && op == OP_RET && s0 != 0);
		cover (f_retire && op == OP_LOAD && gap_ok);
		cover (f_retire && op == OP_DJNZ && f_take);
		cover (f_retire && resumed);
	end
endmodule
