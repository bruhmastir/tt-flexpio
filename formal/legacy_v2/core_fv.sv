// Formal harness for pio_core: control flow and timing against an independent model.
//
// The memory output is unconstrained (any instruction at any time), and so are the pins, the
// mailbox replies and HALT. The model keeps its own PC, pending code page and return stack, and
// checks, for every instruction that finishes (in execute, not waiting):
//   1. it is the instruction the model expects: {page_e, pc_e} == model PC. So HALT/resume
//      never skips or repeats one, and restart goes back to the start address;
//   2. the instruction register really came from that address (the last read the core issued
//      before loading it), so the fetch addressing is right too;
//   3. timing: a jump-type instruction is followed by exactly 1 bubble, STORE and LOAD by
//      exactly 2, anything else by none (when HALT stays low meanwhile);
//   4. no side effect (pin write, STORE, PINOWN, SEND, RECV) happens while halted, and side
//      effects happen only in the cycle an instruction finishes, so never twice.
`default_nettype none

module core_fv #(
	parameter START_PAGE = 0
) (
	input wire        clk,
	input wire        rst_n,
	input wire        halt,
	input wire        halt_fall,
	input wire        resume,
	input wire [15:0] instr,
	input wire [7:0]  uio_pins,
	input wire        mbox_send_stall,
	input wire        mbox_recv_stall,
	input wire        mbox_recv_wr,
	input wire [7:0]  mbox_recv_data
);
	`include "flexpio_isa.vh"

	localparam AW = 8;

	wire [AW:0]   pc_f;
	wire          imem_ren, imem_we, pin_update, set_owner;
	wire          mbox_send_req, mbox_recv_req;
	wire [AW-1:0] pc_e;
	wire          page_e;
	wire [15:0]   f_instr;
	wire          f_exec, f_waiting, f_take, f_ir_load;
	wire [AW-1:0] f_jmp_addr;

	pio_core #(.ADDR_W(AW), .START_ADDR(0), .START_PAGE(START_PAGE)) dut (
		.clk(clk), .rst_n(rst_n), .halt(halt), .halt_fall(halt_fall), .resume(resume),
		.instr(instr), .uio_pins(uio_pins), .ui_in_pins(8'd0),
		.pc_f(pc_f), .imem_ren(imem_ren),
		.imem_we(imem_we), .imem_waddr(), .imem_wdata(),
		.pin_update(pin_update), .pin_mask(), .pin_value(), .pin_mode(),
		.alt_oe(), .alt_sel(), .alt_out(),
		.set_owner(set_owner), .owner_mask(), .owner_vals(),
		.mbox_send_req(mbox_send_req), .mbox_recv_req(mbox_recv_req), .mbox_core_sel(), .mbox_send_data(),
		.mbox_send_stall(mbox_send_stall), .mbox_recv_stall(mbox_recv_stall),
		.mbox_recv_wr(mbox_recv_wr), .mbox_recv_data(mbox_recv_data),
		.mbox_in_map(8'd0), .mbox_out_map(8'd0),
		.pc_e(pc_e), .page_e(page_e), .dpage(), .dbg_reg(3'd0), .dbg_reg_data(),
		.delay_stall(), .wait_stall(), .send_stall(), .recv_stall(), .busy(), .stack_depth(),
		.f_instr(f_instr), .f_exec(f_exec), .f_waiting(f_waiting), .f_take(f_take),
		.f_jmp_addr(f_jmp_addr), .f_ir_load(f_ir_load)
	);

	// ---- environment ----
	reg init = 1'b1;
	reg past_halt = 1'b0;
	always @(posedge clk) begin
		init      <= 1'b0;
		past_halt <= halt;
	end
	always @(*) begin
		assume(rst_n == !init);                              // one reset cycle, then none
		if (halt_fall) assume(past_halt && !init);           // HALT falls only after a halted cycle
		// The mailbox stalls only the instruction that asks (mailbox.v)
		if (mbox_send_stall) assume(mbox_send_req);
		if (mbox_recv_stall) assume(mbox_recv_req);
	end

	// ---- model ----
	wire [4:0] op   = f_instr[15:11];
	wire       done = f_exec && !f_waiting;
	wire [AW:0] here = {page_e, pc_e};
	wire [AW:0] next = {page_e, pc_e + 1'b1};

	reg [AW:0] m_pc, s0, s1, s2, s3;
	reg        m_npg;
	reg [1:0]  gap_need;    // bubbles the last finished instruction must be followed by
	reg [1:0]  gap;         // bubbles seen since
	reg        gap_ok;      // no HALT since it finished: timing is checked

	// Fetch tracking: the address of the last read the core made (rd_ok: the port was the
	// core's, not the loader's), and the address the instruction register was loaded from
	reg [AW:0] rd_q, ir_q;
	reg        rd_ok, ir_ok;

	always @(posedge clk) begin
		if (!rst_n) begin
			m_pc  <= {START_PAGE[0], {AW{1'b0}}};
			m_npg <= START_PAGE[0];
			{s0, s1, s2, s3} <= 0;
			gap_ok <= 1'b0;
			rd_ok  <= 1'b0;
			ir_ok  <= 1'b0;
		end else begin
			if (halt && !halt_fall)  rd_ok <= 1'b0;          // the loader has the port
			else if (imem_ren)       begin rd_q <= pc_f; rd_ok <= 1'b1; end
			if (f_ir_load)           begin ir_q <= rd_q; ir_ok <= rd_ok; end

			if (halt || halt_fall) gap_ok <= 1'b0;
			else if (!done && gap != 2'd3) gap <= gap + 1'b1;

			if (halt_fall && !resume) begin                  // restart
				m_pc  <= {START_PAGE[0], {AW{1'b0}}};
				m_npg <= START_PAGE[0];
				{s0, s1, s2, s3} <= 0;
			end else if (done) begin
				gap <= 2'd0;
				gap_ok <= 1'b1;
				gap_need <= 2'd0;
				m_pc <= next;
				case (op)
					OP_JMP:  begin m_pc <= {m_npg, f_instr[7:0]}; gap_need <= 2'd1; end
					OP_CALL: begin
						m_pc <= {m_npg, f_instr[7:0]}; gap_need <= 2'd1;
						{s3, s2, s1, s0} <= {s2, s1, s0, next};
					end
					OP_RET:  begin
						m_pc <= s0; m_npg <= s0[AW]; gap_need <= 2'd1;
						{s3, s2, s1, s0} <= {{(AW+1){1'b0}}, s3, s2, s1};
					end
					OP_JMPA, OP_JMPB: begin
						if (f_take) m_pc <= {m_npg, f_jmp_addr};
						gap_need <= 2'd1;
					end
					OP_STORE, OP_LOAD: gap_need <= 2'd2;
					OP_PAGE: if (!f_instr[10]) m_npg <= f_instr[0];
					default: ;
				endcase
			end
		end
	end

	always @(*) begin
		if (rst_n && !init) begin
			// 1, 2: the right instruction, from the right address
			if (done) assert(here == m_pc);
			if (f_exec && ir_ok) assert(ir_q == here);
			// 3: timing (only while HALT stayed low since the last instruction finished)
			if (gap_ok && !halt && !halt_fall) begin
				if (gap < gap_need) assert(!f_exec);
				if (gap == gap_need) assert(f_exec);
			end
			// 4: side effects only when finishing, never while halted
			if (pin_update || imem_we || set_owner) assert(done);
			if (halt) assert(!pin_update && !imem_we && !set_owner && !mbox_send_req && !mbox_recv_req);
		end
	end

	// Reachability: a RET to an address a CALL pushed, a LOAD, a STORE-length gap checked, and an
	// instruction finishing right after a resume
	reg resumed = 1'b0;
	always @(posedge clk) begin
		if (halt_fall && resume) resumed <= 1'b1;
		else if (done)           resumed <= 1'b0;
	end
	always @(*) if (rst_n) begin
		cover(done && op == OP_RET && s0 != 0);
		cover(done && op == OP_LOAD && gap_ok);
		cover(done && gap_ok && gap_need == 2'd2);
		cover(done && resumed);
	end
endmodule
