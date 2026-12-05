module program_counter #(
	parameter ADDR_W = 7,         		// Address width: 7 = 128 words, 8 = 256 words (ISA allows up to 8)
	parameter START_ADDR = 0			// Address to start from when resetting or restarting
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
	output reg valid_e,					// Whether the currently executing instruction is not a bubble
	output reg [ADDR_W-1:0] pc_f,		// Fetch stage PC (for instruction memory read)
	output reg [ADDR_W-1:0] pc_e,		// Execute stage PC
	output reg [2:0] stack_depth, 		// For the status view from debug outputs
	output reg [8:0] clk_counter  		// For debugging, instead of counting cycles by hand TODO: Remove
);

	// Return stack, depth 4, built as a 4-entry shift register (no pointer needed):
	//   CALL: ret3 <= ret2, ret2 <= ret1, ret1 <= ret0, ret0 <= pc_e + 1   (overflow: the oldest entry is dropped)
	//   RET:  pc_f <= ret0, ret0 <= ret1, ret1 <= ret2, ret2 <= ret3, ret3 <= 0   (underflow: returns to address 0)
	reg [ADDR_W-1:0] ret0, ret1, ret2, ret3;

	wire [ADDR_W-1:0] pc_next_seq = pc_f + 1'b1;

	// STORE write cycle. The memory's write port is registered, so a STORE's write lands in the
	// cycle after it executes. On the SRAM a port has one address, so that cycle's fetch is lost:
	// the core waits one more bubble and refetches pc_e + 1 in the third cycle. STORE always
	// takes 3 cycles (fixed, never data dependent).
	reg store_wait;

	wire not_taken = (jmp_a || jmp_b) & ~cond_take; // JMPA/JMPB not taken: still costs 2 cycles (refetch pc_e + 1)
	wire jump_instr = jmp_en || call_en || ret_en || jmp_a || jmp_b; // Any jump class instruction

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			pc_f <= {START_ADDR[ADDR_W-1:0]};        // On reset, start at line 0
			pc_e <= {START_ADDR[ADDR_W-1:0]};        // On reset, start at line 0
			ret0 <= {ADDR_W{1'b0}};
			ret1 <= {ADDR_W{1'b0}};
			ret2 <= {ADDR_W{1'b0}};
			ret3 <= {ADDR_W{1'b0}};
			valid_e <= 1'b0;
			store_wait <= 1'b0;
			stack_depth <= 3'd0;
			clk_counter <= 9'd0; // On reset, start counting at 0 TODO: Remove
		end else begin
			if (restart) begin
				pc_f   <= {START_ADDR[ADDR_W-1:0]};        // On restart, start at line 0
				pc_e   <= {START_ADDR[ADDR_W-1:0]};        // On restart, start at line 0
				valid_e <= 1'b0;
				store_wait <= 1'b0;
				// Restart = run the program from the top. Clear the return stack and the stall unit
				// so nothing from the old run leaks in (e.g. a stray RET). Registers and pin states
				// are kept on purpose (pins don't glitch, registers can carry data across a restart).
				ret0 <= {ADDR_W{1'b0}};
				ret1 <= {ADDR_W{1'b0}};
				ret2 <= {ADDR_W{1'b0}};
				ret3 <= {ADDR_W{1'b0}};
				stack_depth <= 3'd0;
			end else if (resume) begin
				pc_f <= valid_e ? pc_e : pc_f;
				valid_e <= 1'b0;
				store_wait <= 1'b0;   // a STORE's write has landed by now; refetch from pc_f
			end else if (!waiting) begin
				if ((jump_instr || is_store) && valid_e) begin // If executing instruction was a jump or a store
					case ({jmp_en || cond_take, call_en, ret_en})
						3'b100: pc_f <= jmp_addr;     // JMP/JMPA/JMPB
						3'b010: begin                 // CALL: push return address, then jump
							ret3 <= ret2;
							ret2 <= ret1;
							ret1 <= ret0;
							ret0 <= pc_e + 1'b1; // Return address is the next instruction after the CALL
							pc_f   <= jmp_addr;
							stack_depth <= (stack_depth < 3'd4) ? stack_depth + 1'b1 : stack_depth; // Don't overflow stack depth counter
						end
						3'b001: begin                 // RET: pop return address
							pc_f   <= ret0;
							ret0 <= ret1;
							ret1 <= ret2;
							ret2 <= ret3;
							ret3 <= {ADDR_W{1'b0}};
							stack_depth <= (stack_depth > 0) ? stack_depth - 1'b1 : stack_depth; // Don't underflow stack depth counter
						end
						default: begin // If we are not supposed to jump this time
							if (not_taken || is_store) begin
								pc_f <= pc_e + 1'b1; // If a conditional jump is not taken, go to the next instruction. Similarly stores
							end
						end
					endcase
					valid_e <= 1'b0;
					store_wait <= is_store;
				end else if (store_wait) begin
					store_wait <= 1'b0;   // write cycle: the port is busy, so stay in the bubble
				end else begin
					pc_e <= pc_f; // Execute stage PC is the previous fetch stage PC
					pc_f <= pc_next_seq; // Otherwise, go to the next instruction
					valid_e <= 1'b1; // Use the instruction in the execute stage
				end
			end
			clk_counter <= clk_counter +1'b1;
		end
	end

endmodule
