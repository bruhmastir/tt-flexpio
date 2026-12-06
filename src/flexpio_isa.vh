// FlexPIO ISA opcode definitions: the single source of truth for opcode values in RTL.
// Mirrors the "FlexPIO ISA" sheet (opcode = instr[15:11]).
//
// Include this file *inside* a module body:
//     module foo (...);
//         `include "flexpio_isa.vh"
// so the localparams are scoped to that module. (No include guard on purpose:
// a guard would stop the second module that includes it from seeing the names.)

// ---- Pin I/O (00XXX) ----
localparam [4:0] OP_IN_P   = 5'b00001;
localparam [4:0] OP_LOAD   = 5'b00010;   // LOAD Rd, Ra, L|H: Rd = byte [0] of word [Ra] of the data page; takes 3 cycles
localparam [4:0] OP_IN_S   = 5'b00011;
localparam [4:0] OP_OUT_S  = 5'b00100;
localparam [4:0] OP_OUT_P  = 5'b00101;
localparam [4:0] OP_PINOWN = 5'b00110;   // PINOWN Rmask, Rowner: pins in Rmask get owner Rowner (core number)
localparam [4:0] OP_OUT_I  = 5'b00111;

// ---- Stalls (010XX) ----
localparam [4:0] OP_WAIT   = 5'b01000;
localparam [4:0] OP_DELAY  = 5'b01001;
localparam [4:0] OP_MBOX   = 5'b01010;
localparam [4:0] OP_PAGE   = 5'b01011;   // PAGE CODE|DATA, n: [10] 0 = code (next taken jump), 1 = data (STORE); [0] = n   // MBOX Rd, IN/OUT: Rd = mailbox bitmap ([0]: 0 = IN, 1 = OUT); never stalls

// ---- Miscellaneous (011XX) ----
localparam [4:0] OP_RATE   = 5'b01100;   // Serial bit period N = {reg[7:5], reg[4:2]} clocks; N = 0 means 65536
localparam [4:0] OP_STORE  = 5'b01101;	 // STORE Ra, Rh, Rl: mem[Ra] = {Rh, Rl}; takes 3 cycles
localparam [4:0] OP_SEND   = 5'b01110;   // SEND n, Rs: queue Rs to core n ([10:8]); stalls while that queue is full
localparam [4:0] OP_RECV   = 5'b01111;   // RECV Rd, n: Rd = oldest message from core n ([7:5]); stalls while empty

// ---- Data movement (1000X) ----
localparam [4:0] OP_LDI    = 5'b10000;
localparam [4:0] OP_MOV    = 5'b10001;

// ---- ALU (10XXX except 1000X); the ALU only sees opcode[2:0] ----
localparam [4:0] OP_XOR    = 5'b10010;
localparam [4:0] OP_NOT    = 5'b10011;   // unary, [1:0]: 00 NOT, 01 SHR, 10 ROR, 11 SWAP (nibbles)
localparam [4:0] OP_ADD    = 5'b10100;
localparam [4:0] OP_SUB    = 5'b10101;
localparam [4:0] OP_AND    = 5'b10110;
localparam [4:0] OP_OR     = 5'b10111;

// ---- Control flow (11XXX) ----
localparam [4:0] OP_CALL   = 5'b11000;
localparam [4:0] OP_RET    = 5'b11001;
localparam [4:0] OP_JMP    = 5'b11010;
localparam [4:0] OP_JMPA   = 5'b11100;
localparam [4:0] OP_JMPB   = 5'b11101;

// Unassigned: 00000 11011 11110 11111
// They match no case below and therefore decode as NOPs.
