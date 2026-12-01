module program_counter #(
	parameter ADDR_W = 7         // Address width: 7 = 128 words, 8 = 256 words (ISA allows up to 8)
) (
	input wire clk,
	input wire rst_n,          // Active-low reset
	input wire waiting,        // Stall: hold the PC (DELAY / WAIT / serial transfer / halt)
	input wire jmp_en,         // JMP
	input wire call_en,        // CALL: push return address (pc + 1), then jump
	input wire ret_en,         // RET: pop return address
	input wire cond_take,      // JMPA / JMPB taken (from jump_unit)
	input wire [ADDR_W-1:0] jmp_addr, // Target for JMP / CALL / taken JMPA / JMPB (muxed by top level)
	input wire restart,        // Restart the PC
	output reg [ADDR_W-1:0] pc,        // Current instruction address
	output reg [2:0] stack_depth, // For the status view from debug outputs
	output reg [8:0] clk_counter // For debugging, instead of counting cycles by hand TODO: Remove
);

	// Return stack, depth 4, built as a 4-entry shift register (no pointer needed):
	//   CALL: ret3 <= ret2, ret2 <= ret1, ret1 <= ret0, ret0 <= pc + 1   (overflow: the oldest entry is dropped)
	//   RET:  pc <= ret0, ret0 <= ret1, ret1 <= ret2, ret2 <= ret3, ret3 <= 0   (underflow: returns to address 0)
	reg [ADDR_W-1:0] ret0, ret1, ret2, ret3;
	

	wire [ADDR_W-1:0] pc_next_seq = pc + 1'b1;

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			pc   <= {ADDR_W{1'b0}};        // On reset, start at line 0
			ret0 <= {ADDR_W{1'b0}};
			ret1 <= {ADDR_W{1'b0}};
			ret2 <= {ADDR_W{1'b0}};
			ret3 <= {ADDR_W{1'b0}};
			stack_depth <= 3'd0;
			clk_counter <= 9'd0; // On reset, start counting at 0 TODO: Remove
		end else begin
			if (restart) begin
				pc   <= {ADDR_W{1'b0}};        // On restart, start at line 0
				// Restart = run the program from the top. Clear the return stack and the stall unit
				// so nothing from the old run leaks in (e.g. a stray RET). Registers and pin states
				// are kept on purpose (pins don't glitch, registers can carry data across a restart).
				ret0 <= {ADDR_W{1'b0}};
				ret1 <= {ADDR_W{1'b0}};
				ret2 <= {ADDR_W{1'b0}};
				ret3 <= {ADDR_W{1'b0}};
				stack_depth <= 3'd0;
			end else if (!waiting) begin
				if (call_en) begin
					ret3 <= ret2;
					ret2 <= ret1;
					ret1 <= ret0;
					ret0 <= pc_next_seq;
					pc   <= jmp_addr;
					stack_depth <= (stack_depth < 3'd4) ? stack_depth + 1'b1 : stack_depth; // Don't overflow the stack depth counter
				end else if (ret_en) begin
					pc   <= ret0;
					ret0 <= ret1;
					ret1 <= ret2;
					ret2 <= ret3;
					ret3 <= {ADDR_W{1'b0}};
					stack_depth <= (stack_depth > 0) ? stack_depth - 1'b1 : stack_depth; // Don't underflow the stack depth counter
				end else if (jmp_en || cond_take) begin
					pc <= jmp_addr;    // If jumping, go to target address
				end else begin
					pc <= pc_next_seq; // Otherwise, go to the next instruction
				end
			end
			clk_counter <= clk_counter +1'b1;
		end
	end

endmodule
