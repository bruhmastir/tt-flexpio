`default_nettype none

module instruction_decoder (
	input  wire [15:0] instr,           // 16-bit instruction from IMEM
	
	// Control outputs to Register File
	output wire        wr_en,           // Write enable for destination register
	output wire [2:0]  wr_addr,         // Write register address
	output wire [2:0]  rd_addr1,        // Read register 1 address  ([7:5])
	output wire [2:0]  rd_addr2,        // Read register 2 address  ([4:2])
	output wire [2:0]  rd_addr3,        // Read register 3 address  ([10:8]): JMPA/JMPB target reg, OUT_S data reg, STORE address
	// Not directly to Register File but relates to register file
	output wire [1:0]  wr_data_src_sel, // Selector for the write data source (immediate, I/O unit, another register, ALU)

	// Immediate field [7:0]: LDI value, and OUT_I pin mask
	output wire [7:0]  immediate,
	
	// Control outputs to ALU & Datapath
	output wire [2:0]  alu_op,          // ALU operation select (only meaningful for ALU ops, all 10XXX)
	
	// Control outputs to Program Counter & Control Flow
	output wire        jmp_en,            // Unconditional jump (JMP)
	output wire        call_en,           // CALL: push return address, then jump
	output wire        con_jmp_en,        // Conditional jump (JMPA or JMPB)
	output wire        ret_en,            // Return from call
	output wire [7:0]  target_addr,       // JMP / CALL target address ([7:0]); top level slices to ADDR_W
	output wire        target_src,        // 0 = target_addr from instruction, 1 = from register (rd_data3)
	output wire        jmp_a,             // JMPA: single-register test
	output wire        jmp_b,             // JMPB: two-register compare
	output wire [1:0]  jump_cond,         // Condition bits [1:0]
	output wire [2:0]  bit_index,         // JMPA bit-test index ([4:2])
	output wire        is_load,           // LOAD Rd, Ra, L|H
	output wire        load_hi,           // LOAD: [0] 1 = high byte
	output wire        wait_to,           // WAIT: [1] 1 = timeout (Rt in [10:8] periods of RATE), Rt = periods left
	output wire        store_en,		  // Write the value of 2 registers to Imem
	output wire		   set_owner,		  // PINOWN instruction
	output wire        is_send,           // SEND n, Rs: data is rd_data1 ([7:5])
	output wire        is_recv,           // RECV Rd, n: writes Rd through the I/O-unit source
	output wire        is_mbox,           // MBOX Rd, IN/OUT: writes Rd through the I/O-unit source
	output wire [2:0]  mbox_core,         // Other core: SEND [10:8], RECV [7:5]
	output wire        mbox_out,          // MBOX: [0] 0 = IN bitmap, 1 = OUT bitmap
	output wire        is_page,           // PAGE (step 11)
	output wire        page_data,         // PAGE: [10] 0 = code page (next taken jump), 1 = data page (STORE)
	output wire        page_val,          // PAGE: [0] the page
	
	// Control outputs to Pin I/O / Wait / Delay Logic
	output wire        is_wait,         // WAIT instruction
	output wire        is_delay,        // DELAY instruction
	output wire [10:0] delay_count,     // DELAY cycle count ([10:0], up to 2047)
	output wire        is_rate,         // RATE: load serial bit period from {rd_data1, rd_data2}
	output wire        is_out,          // Any OUT instruction (OUT_I, OUT_S, OUT_P)
	output wire        is_out_i,        // OUT_I: value comes from out_val, mask from immediate
	output wire        is_out_s,        // OUT_S: serial output
	output wire [1:0]  out_mode,        // OUT_P / OUT_I: what happens to pins NOT selected by the mask ([10:9])
	output wire        out_val,         // OUT_I: value driven on selected pins ([8])
	output wire        is_in,           // Any IN instruction (IN_P, IN_S)
	output wire        is_in_s,         // IN_S: serial input (I/O unit shifts instead of sampling in parallel)
	output wire [2:0]  target_pin,      // IN_S / OUT_S target pin ([7:5])
	output wire [2:0]  bit_count,       // IN_S / OUT_S bit count ([4:2])
	output wire [1:0]  serial_flags     // IN_S / OUT_S: bit order [0] and clock side set [1] flags for serial unit
);

	// Opcode names (OP_*) live in one place, shared by all modules
	`include "flexpio_isa.vh"

	// Extract opcode
	wire [4:0] opcode = instr[15:11];

	// One flag per instruction. Exactly one is high for an assigned opcode;
	// all stay low for an unassigned opcode, which therefore acts as a NOP.
	reg op_in_p, op_in_s, op_out_s, op_out_p, op_out_i;
	reg op_wait, op_delay;
	reg op_rate, op_store, op_pinown;
	reg op_ldi, op_mov;
	reg op_xor, op_not, op_add, op_sub, op_and, op_or;
	reg op_call, op_ret, op_jmp, op_jmpa, op_jmpb;
	reg op_send, op_recv, op_mbox, op_page, op_load;

	always @(*) begin
		{op_in_p, op_in_s, op_out_s, op_out_p, op_out_i,
		 op_wait, op_delay,
		 op_rate, op_store, op_pinown,
		 op_ldi, op_mov,
		 op_xor, op_not, op_add, op_sub, op_and, op_or,
		 op_call, op_ret, op_jmp, op_jmpa, op_jmpb,
		 op_send, op_recv, op_mbox, op_page, op_load} = 28'd0;

		case (opcode)
			OP_IN_P:  op_in_p  = 1'b1;
			OP_IN_S:  op_in_s  = 1'b1;
			OP_OUT_S: op_out_s = 1'b1;
			OP_OUT_P: op_out_p = 1'b1;
			OP_OUT_I: op_out_i = 1'b1;
			OP_WAIT:  op_wait  = 1'b1;
			OP_DELAY: op_delay = 1'b1;
			OP_RATE:  op_rate  = 1'b1;
			OP_STORE: op_store = 1'b1;
			OP_PINOWN:op_pinown= 1'b1;
			OP_LDI:   op_ldi   = 1'b1;
			OP_MOV:   op_mov   = 1'b1;
			OP_XOR:   op_xor   = 1'b1;
			OP_NOT:   op_not   = 1'b1;
			OP_ADD:   op_add   = 1'b1;
			OP_SUB:   op_sub   = 1'b1;
			OP_AND:   op_and   = 1'b1;
			OP_OR:    op_or    = 1'b1;
			OP_CALL:  op_call  = 1'b1;
			OP_RET:   op_ret   = 1'b1;
			OP_JMP:   op_jmp   = 1'b1;
			OP_JMPA:  op_jmpa  = 1'b1;
			OP_JMPB:  op_jmpb  = 1'b1;
			OP_SEND:  op_send  = 1'b1;
			OP_RECV:  op_recv  = 1'b1;
			OP_MBOX:  op_mbox  = 1'b1;
			OP_PAGE:  op_page  = 1'b1;
			OP_LOAD:  op_load  = 1'b1;
			default:  ;        // Unassigned opcode: no flags, no side effects
		endcase
	end

	// Instruction categories, built from the flags above
	wire is_alu = op_xor | op_not | op_add | op_sub | op_and | op_or;

	// Identify possible register addresses
	wire [2:0] reg0 = instr[10:8];
	wire [2:0] reg1 = instr[7:5];
	wire [2:0] reg2 = instr[4:2];
	
	// I/O & Stall Flags
	assign is_wait  = op_wait;
	assign is_delay = op_delay;
	assign is_rate  = op_rate;
	assign is_out   = op_out_s | op_out_p | op_out_i;
	assign is_out_i = op_out_i;
	assign is_out_s = op_out_s;
	assign is_in    = op_in_p  | op_in_s;
	assign is_in_s  = op_in_s;

	// Pin I/O fields
	assign out_mode     = instr[10:9];
	assign out_val      = instr[8];
	assign target_pin   = instr[7:5];
	assign bit_count    = instr[4:2];
	assign serial_flags = instr[1:0]; // [0] = bit order, [1] = clock side set

	// Stall fields
	assign delay_count = instr[10:0];

	
	// Immediate handling (LDI value / OUT_I pin mask)
	assign immediate = instr[7:0];


	// Register Address Decoding
	// The destination register is in [10:8], except for LOAD's increment (Ra+, [1]): it writes
	// Ra + 1 to Ra ([7:5]) as it executes. (LOAD's loaded byte goes to [10:8] 2 cycles later: pio_core.)
	assign wr_addr  = op_load ? reg1 : reg0;

	assign rd_addr1 = reg1; // If we are reading from a register, this is our primary read register

	assign rd_addr2 = reg2; // If we are using a second register, this is our secondary read register

	assign rd_addr3 = reg0; // Third port: JMPA/JMPB target register, OUT_S data register, STORE address

	// Register File Input
	// Flags
	wire loads_imm  = op_ldi;
	wire loads_pins = op_in_p | op_in_s | op_recv | op_mbox | op_load | op_wait; // "I/O unit" source (pins, serial, mailbox, LOAD's Ra + 1, WAIT's periods left)
	wire loads_reg  = op_mov;
	// Use Flag to form signal to mux
	assign wr_data_src_sel = loads_imm  ? 2'b00 : // If it loads an immediate -> 00
							 loads_pins ? 2'b01 : // If it loads from IO pins -> 01
							 loads_reg  ? 2'b10 : // If it loads from another register -> 10
							 2'b11; // Default to ALU output -> 11

	// Write Enable (active for LDI, MOV, ALU, IN_P, IN_S, RECV, MBOX, LOAD Ra+, WAIT with timeout)
	assign wr_en    = is_in     ||  // When it is an input
					  op_recv   ||  // Or a mailbox read (RECV, MBOX)
					  op_mbox   ||
					  is_alu    ||  // Or an ALU Op
					  loads_imm ||  // Or loads an Immediate to a register
					  loads_reg ||  // Or copies data from another regiser
					  (op_load && instr[1]) ||  // LOAD Rd, Ra+: Ra = Ra + 1
					  (op_wait && instr[1]);    // WAIT with timeout: Rt = periods left


	// ALU Operation Mapping (only meaningful when is_alu; ALU ops are all 10XXX)
	assign alu_op      = opcode[2:0];


	// Program Counter Control Flow
	assign jmp_en        = op_jmp;              // JMP
	assign call_en       = op_call;             // CALL
	assign con_jmp_en    = op_jmpa | op_jmpb;   // Both conditional jump classes
	assign ret_en        = op_ret;              // RET
	assign jump_cond     = instr[1:0];          // The condition for jump determinator
	assign bit_index     = instr[4:2];          // JMPA bit-test index
	assign jmp_a         = op_jmpa;             // Opcode for JMPA
	assign jmp_b         = op_jmpb;             // Opcode for JMPB
	assign target_addr   = instr[7:0];          // JMP / CALL address (ignored unless jmp_en/call_en)
	assign target_src    = op_jmpa | op_jmpb;   // JMPA/JMPB take their target from rd_data3
	assign is_load       = op_load;             // LOAD (writes Rd 2 cycles later, in pio_core)
	assign load_hi       = instr[0];
	assign wait_to       = instr[1];
	assign store_en		 = op_store;			// STORE instruction
	assign set_owner	 = op_pinown;			// PINOWN instruction

	// Mailboxes
	assign is_send   = op_send;
	assign is_recv   = op_recv;
	assign is_mbox   = op_mbox;
	assign mbox_core = instr[11] ? reg1 : reg0;   // opcode bit 0: SEND (0) n in [10:8], RECV (1) n in [7:5]
	assign mbox_out  = instr[0];

	// Pages (step 11)
	assign is_page   = op_page;
	assign page_data = instr[10];
	assign page_val  = instr[0];

endmodule
