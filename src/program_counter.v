// Program counter and fetch (v3): fetch address, instruction register, return stack, halt/resume.
//
// Pipeline (as v2 step 10):
//   fetch:   fetch_addr goes straight into the instruction memory (the macro registers it), so the
//            memory output shows mem[fa] in the next cycle. Port A reads every cycle.
//   execute: the instruction register (ir) holds the instruction at pc_e.
// A control instruction reads its target in the cycle it completes; the word fetched behind it is
// dropped, so every control instruction takes 2 cycles, taken or not.
// Return stack: 4 entries as a shift register (overflow drops the oldest; RET on empty returns to 0).
// Halt: nothing advances. Resume (halted falls) is a cycle of its own that refetches the instruction
// that had not completed, so code written while halted is seen; restart goes to address 0 and
// clears the return stack.
`default_nettype none

module program_counter (
	input  wire        clk,
	input  wire        rst_n,
	input  wire        halted,
	input  wire        restart,
	input  wire [31:0] instr,       // memory output (the word at fa)
	input  wire        finish,      // the instruction in execute completes this cycle
	input  wire        ld2,         // a LOAD's second cycle
	input  wire        o_ctl, o_call, o_ret,
	input  wire        take,        // JMP, CALL, JMPR, or a branch whose condition holds
	input  wire [8:0]  jt,          // jump target: ir[8:0], or base + Ra for JMPR
	output wire [8:0]  fetch_addr,
	output reg  [31:0] ir,
	output reg         valid_e,     // ir holds an instruction (not a bubble)
	output reg  [8:0]  pc_e,
	output wire        run,         // not halted, not restarting
	output wire        resume,      // the resume cycle
	output wire        redirect,    // a control instruction completes: fetch its target
	output wire        advance,     // ir loads the memory output
	output reg  [2:0]  depth
);
	reg  [8:0] fa;          // address the memory output belongs to
	reg        dv;          // the memory output is on the program's path
	reg        halted_q;
	reg  [8:0] ret0, ret1, ret2, ret3;

	assign resume   = halted_q && !halted && !restart;
	assign run      = !halted && !restart;
	assign redirect = finish && o_ctl;
	assign advance  = run && !resume && (ld2 || !valid_e || (finish && !o_ctl));

	wire [8:0] pc_inc      = pc_e + 9'd1;
	wire [8:0] target      = o_ret ? ret0 : take ? jt : pc_inc;
	wire [8:0] resume_addr = valid_e ? pc_e : fa;

	// finish (late: it comes from the stall logic) selects last; the other choices are made from
	// early signals (timing, 2026-12-08). Same addresses as the priority chain restart > resume >
	// redirect > advance > hold: when finish is set, valid_e is set and ld2 is clear, so advance is
	// !o_ctl and redirect is o_ctl.
	wire [8:0] fa_next     = dv ? fa + 9'd1 : fa;
	wire [8:0] addr_finish = o_ctl ? target : fa_next;
	wire [8:0] addr_wait   = (ld2 || !valid_e) ? fa_next : fa;
	assign fetch_addr = restart ? 9'd0
	                  : resume  ? resume_addr
	                  : !run    ? fa
	                  : finish  ? addr_finish
	                  :           addr_wait;

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			fa <= 9'd0; dv <= 1'b0; ir <= 32'd0; valid_e <= 1'b0; pc_e <= 9'd0; halted_q <= 1'b1;
			ret0 <= 9'd0; ret1 <= 9'd0; ret2 <= 9'd0; ret3 <= 9'd0; depth <= 3'd0;
		end else begin
			halted_q <= halted;
			if (restart) begin
				fa <= 9'd0; dv <= 1'b1; pc_e <= 9'd0; valid_e <= 1'b0;
				ret0 <= 9'd0; ret1 <= 9'd0; ret2 <= 9'd0; ret3 <= 9'd0; depth <= 3'd0;
			end else if (resume) begin
				fa <= resume_addr; dv <= 1'b1; valid_e <= 1'b0;
			end else if (!run) begin
				// Halted in a LOAD's second cycle: the LOAD is done, so a resume must not repeat it.
				// fa already holds the next address (dv = 1), which is where resume_addr then points.
				if (ld2) valid_e <= 1'b0;
			end else if (redirect) begin
				fa <= target; dv <= 1'b1; valid_e <= 1'b0;
				if (o_call) begin
					ret3 <= ret2; ret2 <= ret1; ret1 <= ret0; ret0 <= pc_inc;
					if (depth != 3'd4) depth <= depth + 3'd1;
				end else if (o_ret) begin
					ret0 <= ret1; ret1 <= ret2; ret2 <= ret3; ret3 <= 9'd0;
					if (depth != 3'd0) depth <= depth - 3'd1;
				end
			end else if (advance) begin
				ir <= instr; pc_e <= fa; valid_e <= dv; fa <= dv ? fa + 9'd1 : fa; dv <= 1'b1;
			end
		end
	end
endmodule
