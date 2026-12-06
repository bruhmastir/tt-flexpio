module program_counter #(
	parameter ADDR_W = 7,         		// Address width: 7 = 128 words, 8 = 256 words (ISA allows up to 8)
	parameter START_ADDR = 0,			// Address to start from when resetting or restarting
	parameter START_PAGE = 0			// Page to start in (step 11: core 0 = 0, core 1 = 1)
) (
	input wire clk,
	input wire rst_n,          			// Active-low reset
	input wire waiting,        			// Stall: hold the PC (DELAY / WAIT / serial transfer / halt)
	input wire jmp_a,          			// JMPA: conditional jump (from instruction decoder)
	input wire jmp_b,          			// JMPB: conditional jump (from instruction decoder)
	input wire jmp_en,  	         	// JMP
	input wire call_en,        			// CALL: push return address (pc + 1), then jump
	input wire ret_en,         			// RET: pop return address
	input wire cond_take,      			// JMPA / JMPB taken (from jump_unit)
	input wire [ADDR_W-1:0] jmp_addr, 	// Target for JMP / CALL / taken JMPA / JMPB (muxed by top level)
	input wire restart,     			// Restart the PC
	input wire resume,					// Resume the PC from where it left off
	input wire is_store,				// STORE: takes 3 cycles (execute, write, refetch pc_e + 1); see store_wait
	input wire is_load,					// LOAD: takes 3 cycles (execute = data read, refetch pc_e + 1, load); see load_wait
	input wire [ADDR_W:0] load_addr,	// LOAD: {data page, address} read in its execute cycle
	output reg valid_e,					// Whether the instruction register holds a real instruction (not a bubble)
	input wire page_set,				// PAGE CODE, n in execute: the next taken jump goes to page n
	input wire page_val,
	output wire [ADDR_W-1:0] fetch_addr,// Address the memory reads at the next clock edge (combinational)
	output wire fetch_page,				// Page of fetch_addr (memory address bit ADDR_W)
	output reg  page_e,					// Page of pc_e (status view)
	output wire fetch_en,				// Read enable for that address (0: the memory output holds)
	output wire ir_load,				// Load the memory output into the instruction register at the next edge
	output reg [ADDR_W-1:0] pc_e,		// Execute stage PC (address of the instruction register)
	output reg [2:0] stack_depth, 		// For the status view from debug outputs
	output reg [8:0] clk_counter  		// For debugging, instead of counting cycles by hand TODO: Remove
);

	// Pipeline (step 10):
	//   fetch:   fetch_addr goes straight into the memory (no flop in between: the memory
	//            registers it), so the memory output shows mem[fa] in the next cycle
	//   execute: the instruction register (in pio_core) holds the instruction at pc_e. Everything,
	//            jumps included, executes here, so there is no data hazard.
	// The memory output is never decoded directly: the slow SRAM clock-to-output (5-6.5 ns) only
	// has to reach the instruction register.
	//
	// Normal cycle: instruction register <= memory output (address fa), read fa + 1.
	// Jump class instruction in execute: read the target in the same cycle; the instruction at
	// fa (already fetched, wrong path) is dropped. The target reaches the instruction register
	// one cycle later, so every jump takes 2 cycles, taken or not, as before.
	//
	// Return stack, depth 4, built as a 4-entry shift register (no pointer needed):
	//   CALL: ret3 <= ret2, ret2 <= ret1, ret1 <= ret0, ret0 <= pc_e + 1   (overflow: the oldest entry is dropped)
	//   RET:  read ret0, ret0 <= ret1, ret1 <= ret2, ret2 <= ret3, ret3 <= 0   (underflow: returns to address 0 of page 0)
	//
	// Pages (step 11, 512 words): the memory address is {page, address}; addresses in the ISA stay
	// 8 bits. fpg is the page of fa (sequential fetch stays in it and wraps 255 -> 0 inside it),
	// page_e the page of pc_e. PAGE CODE sets the pending page npg; the next TAKEN JMP, CALL, JMPA
	// or JMPB lands on {npg, target} (a not-taken conditional jump, a STORE's refetch and sequential
	// fetch keep their page). Return stack entries hold the page, and RET also sets npg to it, so a
	// later jump stays in the caller's page.
	reg [ADDR_W:0] ret0, ret1, ret2, ret3;   // {page, address}
	reg            fpg, npg;

	reg [ADDR_W-1:0] fa;   // Address the memory output shows
	reg              dv;   // The memory output is on the program's path (0: read fa again)

	// STORE: the memory's write port is registered, so a STORE's write lands at the end of the
	// cycle after it executes, and on the SRAM that cycle's port is busy. The STORE reads pc_e + 1
	// as it executes (like a jump), waits through the write cycle (store_wait) and loads the
	// instruction register a cycle later. imem keeps its held output equal to the memory, so a
	// STORE that overwrites pc_e + 1 runs the new instruction. STORE always takes 3 cycles.
	reg store_wait;

	// LOAD: reads its data word as it executes, then (load_wait) reads pc_e + 1 while pio_core
	// takes the data; the instruction register loads a cycle later. Always 3 cycles.
	reg load_wait;

	wire jump_instr = jmp_en || call_en || ret_en || jmp_a || jmp_b; // Any jump class instruction
	wire redirect   = valid_e && (jump_instr || is_store || is_load);

	// Where a jump class instruction or a STORE continues
	wire [ADDR_W-1:0] pc_e_next  = pc_e + 1'b1;
	wire              taken      = jmp_en || call_en || cond_take;
	wire [ADDR_W-1:0] redir_addr = ret_en ? ret0[ADDR_W-1:0]
	                             : taken  ? jmp_addr
	                             :          pc_e_next;   // JMPA/JMPB not taken, STORE
	wire              redir_page = ret_en ? ret0[ADDR_W] : taken ? npg : page_e;

	wire [ADDR_W-1:0] seq_addr    = dv ? fa + 1'b1 : fa;
	wire [ADDR_W-1:0] resume_addr = valid_e ? pc_e : fa;   // the instruction that had not finished
	// Resume page: fpg. Whenever pc_e holds a real instruction (valid_e), fpg == page_e: pc_e and its
	// page are loaded from fa/fpg together, and the jumps that change fpg also clear valid_e.

	assign fetch_addr = restart  ? {START_ADDR[ADDR_W-1:0]}
	                  : resume   ? resume_addr
	                  : (redirect && is_load) ? load_addr[ADDR_W-1:0]
	                  : redirect ? redir_addr
	                  :            seq_addr;
	assign fetch_page = restart  ? START_PAGE[0]
	                  : resume   ? fpg
	                  : (redirect && is_load) ? load_addr[ADDR_W]
	                  : redirect ? redir_page
	                  :            fpg;

	wire advance = !restart && !resume && !waiting && !redirect && !store_wait && !load_wait;
	assign fetch_en = restart || resume || (!waiting && !store_wait);
	assign ir_load  = advance;

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			fa <= {START_ADDR[ADDR_W-1:0]};        // On reset, start at line 0
			dv <= 1'b0;
			pc_e <= {START_ADDR[ADDR_W-1:0]};      // On reset, start at line 0
			ret0 <= {(ADDR_W+1){1'b0}};
			ret1 <= {(ADDR_W+1){1'b0}};
			ret2 <= {(ADDR_W+1){1'b0}};
			ret3 <= {(ADDR_W+1){1'b0}};
			fpg     <= START_PAGE[0];
			npg     <= START_PAGE[0];
			page_e  <= START_PAGE[0];
			valid_e <= 1'b0;
			store_wait <= 1'b0;
			load_wait <= 1'b0;
			stack_depth <= 3'd0;
			clk_counter <= 9'd0; // On reset, start counting at 0 TODO: Remove
		end else begin
			if (restart) begin
				fa      <= {START_ADDR[ADDR_W-1:0]};   // On restart, start at line 0 (read this cycle)
				dv      <= 1'b1;
				pc_e    <= {START_ADDR[ADDR_W-1:0]};
				fpg     <= START_PAGE[0];
				npg     <= START_PAGE[0];
				page_e  <= START_PAGE[0];
				valid_e <= 1'b0;
				store_wait <= 1'b0;
				load_wait <= 1'b0;
				// Restart = run the program from the top. Clear the return stack and the stall unit
				// so nothing from the old run leaks in (e.g. a stray RET). Registers and pin states
				// are kept on purpose (pins don't glitch, registers can carry data across a restart).
				ret0 <= {(ADDR_W+1){1'b0}};
				ret1 <= {(ADDR_W+1){1'b0}};
				ret2 <= {(ADDR_W+1){1'b0}};
				ret3 <= {(ADDR_W+1){1'b0}};
				stack_depth <= 3'd0;
			end else if (resume) begin
				fa      <= resume_addr;   // read again: the loader may have changed it
				dv      <= 1'b1;
				valid_e <= 1'b0;
				store_wait <= 1'b0;       // a STORE's write has landed by now
				load_wait  <= 1'b0;       // a LOAD's data was taken (pio_core); fa = pc_e + 1
			end else if (!waiting) begin
				if (page_set) npg <= page_val;   // PAGE CODE (1 cycle, never a jump or STORE)
				if (redirect) begin // If executing instruction was a jump or a store
					fa      <= redir_addr;
					fpg     <= redir_page;
					dv      <= !is_load;   // LOAD: fa = pc_e + 1 is read in the next cycle
					valid_e <= 1'b0;
					store_wait <= is_store;
					load_wait  <= is_load;
					if (call_en) begin                 // CALL: push return address
						ret3 <= ret2;
						ret2 <= ret1;
						ret1 <= ret0;
						ret0 <= {page_e, pc_e_next}; // Return address is the next instruction after the CALL
						stack_depth <= (stack_depth < 3'd4) ? stack_depth + 1'b1 : stack_depth; // Don't overflow stack depth counter
					end else if (ret_en) begin         // RET: pop return address
						npg  <= ret0[ADDR_W];   // later jumps stay in the caller's page
						ret0 <= ret1;
						ret1 <= ret2;
						ret2 <= ret3;
						ret3 <= {(ADDR_W+1){1'b0}};
						stack_depth <= (stack_depth > 0) ? stack_depth - 1'b1 : stack_depth; // Don't underflow stack depth counter
					end
				end else if (load_wait) begin
					load_wait <= 1'b0;    // reading fa (pc_e + 1); the data goes to pio_core
					dv        <= 1'b1;
				end else if (store_wait) begin
					store_wait <= 1'b0;   // write cycle: the port is busy, the output holds
				end else begin
					pc_e    <= fa;        // the memory output moves into the instruction register
					page_e  <= fpg;
					valid_e <= dv;
					fa      <= seq_addr;
					dv      <= 1'b1;
				end
			end
			clk_counter <= clk_counter +1'b1;
		end
	end

endmodule
