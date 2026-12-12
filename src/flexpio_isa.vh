// FlexPIO v3 ISA: the single source of truth for opcode values and field positions.
// Spec: docs/design-notes.md, "v3: 32-bit ISA, host port, separate data memory". The assembler
// (test/assembling) and the Python model read the localparams in this file, so a value changes
// here and nowhere else.
//
// Include this file *inside* a module body:
//     module foo (...);
//         `include "flexpio_isa.vh"
// so the localparams are scoped to that module. (No include guard on purpose: a guard would
// stop the second module that includes it from seeing the names.)
//
// Instruction word, 32 bits:
//   [31:26] opcode
//   [25:23] side-set on every instruction: [25] enable, [24:23] levels of the core's 2 side-set pins
//   [22:0]  operands. Common register fields: Rd [22:19], Ra [18:15], Rb [14:11].
//           Branches: cond [22:21], Ra [20:17], Rb/operand [16:9] (Rb [16:13]), target [8:0].
// Reserved opcodes (deferred instructions and the free range) execute as 1-cycle NOPs.
//
// Status: B = base (built now), D = deferred (encoding and RTL hook reserved; NOP until built).

// ---- Pins and serial (00xxxx) ----
localparam [5:0] OP_NOP     = 6'b000000;  // B
localparam [5:0] OP_IN_P    = 6'b000001;  // B  IN_P Rd, G, Rmask:          Rd = pins(G) & Ra
localparam [5:0] OP_IN_PI   = 6'b000010;  // B  IN_P Rd, G, #mask:          mask [14:7]
localparam [5:0] OP_OUT_P   = 6'b000011;  // B  OUT_P Rval, G, Rmask [,mode]: Ra = value, Rb = mask, mode [3:2]
localparam [5:0] OP_OUT_I   = 6'b000100;  // B  OUT_I G, #val, #mask [,mode]: value [22:15], mask [14:7], mode [3:2]
localparam [5:0] OP_PINOWN  = 6'b000101;  // B  PINOWN Rd, G, CLAIM|FREE, Rmask|#mask: Ra / mask [14:7], imm [5], FREE [4]
localparam [5:0] OP_IN_S    = 6'b000110;  // B  IN_S Rd, pin, bits [,flags]:  data pin [18:14], clock pin [13:9], bits [8:5], flags [4:0]
localparam [5:0] OP_OUT_S   = 6'b000111;  // B  OUT_S Rs, pin, bits [,flags]: Rs in [22:19], rest as IN_S
localparam [5:0] OP_RATE    = 6'b001000;  // B  RATE Rn:  Ra = Rn, bit period N = Rn (0 = 65536)
localparam [5:0] OP_RATEI   = 6'b001001;  // B  RATE #n:  [15:0] (0 = 65536)
localparam [5:0] OP_SERMODE = 6'b001010;  // B  SERMODE #mode: [7:0] (helper 2)

// ---- Stalls, memory, messages (01xxxx) ----
localparam [5:0] OP_WAIT    = 6'b010000;  // B  WAIT Rpat, G, Rmask [,Rt]: Rd field = Rt, Ra = pattern, Rb = mask, timeout [2]
localparam [5:0] OP_WAITI   = 6'b010001;  // B  WAIT G, #pat, #mask [,Rt]: Rt [22:19], pattern [18:11], mask [10:3], timeout [2]
localparam [5:0] OP_DELAY   = 6'b010010;  // B  DELAY N: [15:0] = N - 1
localparam [5:0] OP_LOAD    = 6'b010100;  // B  LOAD[.W] Rd, [base + Ra][+]: base [14:5], + [4], W [3]
localparam [5:0] OP_STORE   = 6'b010101;  // B  STORE[.W] Rs, [base + Ra][+]: Rs in [22:19], rest as LOAD
localparam [5:0] OP_SEND    = 6'b010110;  // B  SEND n, Rs: n [21:19], Ra = Rs
localparam [5:0] OP_RECV    = 6'b010111;  // B  RECV Rd, n: n [17:15]
localparam [5:0] OP_MBOX    = 6'b011000;  // B  MBOX Rd, IN|OUT: [0]
localparam [5:0] OP_PUSH    = 6'b011001;  // B  PUSH Rs: Ra = Rs (host FIFOs)
localparam [5:0] OP_PULL    = 6'b011010;  // B  PULL Rd (host FIFOs)
localparam [5:0] OP_FSTAT   = 6'b011011;  // B  FSTAT Rd, IN|OUT: [0] (host FIFOs)
localparam [5:0] OP_IRQ     = 6'b011100;  // B  IRQ
localparam [5:0] OP_CSTORE  = 6'b011101;  // B  CSTORE core, Raddr, Rhi, Rlo: Rhi [22:19], Raddr [18:15], Rlo [14:11], core [10:8]
localparam [5:0] OP_CRC     = 6'b011110;  // B  CRC Rs, bits[, LSB]: Ra = Rs, bits [3:0] (0 = 16), [4] LSB-first (helper 1)
localparam [5:0] OP_CRCCFG  = 6'b001011;  // B  CRCCFG Ra, Rb, POLY|INIT: {Ra, Rb} into the CRC polynomial / start value, [0] INIT
localparam [5:0] OP_CRCRD   = 6'b011111;  // B  CRCRD Rd, L|H[, CLR]: [0] high half, [1] restart the CRC (helper 1)

// ---- Data and ALU (10xxxx) ----
localparam [5:0] OP_LDI     = 6'b100000;  // B  LDI Rd, #imm16: [15:0]
localparam [5:0] OP_MOV     = 6'b100001;  // B  MOV Rd, Ra
localparam [5:0] OP_ALU     = 6'b100010;  // B  op Rd, Ra, Rb: op [3:0]
localparam [5:0] OP_ALUI    = 6'b100011;  // B  op Rd, Ra, #imm: imm [14:4] (11 bits, sign-extended), op [3:0]

// ---- Control (11xxxx): every one takes 2 cycles, taken or not ----
localparam [5:0] OP_JMP     = 6'b110000;  // B  JMP t: [8:0]
localparam [5:0] OP_CALL    = 6'b110001;  // B  CALL t: [8:0], return stack 4 deep
localparam [5:0] OP_RET     = 6'b110010;  // B  RET
localparam [5:0] OP_JMPR    = 6'b110011;  // B  JMPR Ra, base: Ra [20:17], base [8:0]
localparam [5:0] OP_BR      = 6'b110100;  // B  BR cond, Ra, Rb, t: cond [22:21], Ra [20:17], Rb [16:13]
localparam [5:0] OP_BRI     = 6'b110101;  // B  BR cond, Ra, #imm, t: imm [16:9] (0-255, zero-extended)
localparam [5:0] OP_BRBIT   = 6'b110110;  // B  BRBIT Ra, n, 0|1, t: value [21], Ra [20:17], bit [16:13]
localparam [5:0] OP_DJNZ    = 6'b110111;  // B  DJNZ Ra, t: Ra [20:17]
localparam [5:0] OP_BRQ     = 6'b111000;  // B  BRQ cond, k, t: cond [22:21], k [19:17]
// BRQ conditions (cond [22:21]): host data waiting, room to the host, a message from core k, room to core k
localparam [1:0] BRQ_HIN = 2'd0, BRQ_HOUT = 2'd1, BRQ_MIN = 2'd2, BRQ_MOUT = 2'd3;

// Free: 001011-001111, 010011, 100100-101111, 111001-111111 (25 opcodes; the D ones above are taken)

// ---- ALU ops (op [3:0] of OP_ALU / OP_ALUI) ----
localparam [3:0] ALU_ADD  = 4'h0;
localparam [3:0] ALU_SUB  = 4'h1;
localparam [3:0] ALU_AND  = 4'h2;
localparam [3:0] ALU_OR   = 4'h3;
localparam [3:0] ALU_XOR  = 4'h4;
localparam [3:0] ALU_SHL  = 4'h5;   // amount: low 4 bits of Rb / the immediate
localparam [3:0] ALU_SHR  = 4'h6;
localparam [3:0] ALU_ROL  = 4'h7;
localparam [3:0] ALU_ROR  = 4'h8;
localparam [3:0] ALU_NOT  = 4'h9;   // unary
localparam [3:0] ALU_SWAP = 4'hA;   // unary: swap the two bytes
localparam [3:0] ALU_BREV = 4'hB;   // unary: reverse all 16 bits
localparam [3:0] ALU_PAR  = 4'hC;   // unary: parity of Ra, 0 or 1
localparam [3:0] ALU_BREVB= 4'hD;   // unary: reverse the bits inside each byte
// E-F reserved: no register write

// ---- Branch conditions (cond [22:21] of OP_BR / OP_BRI), unsigned ----
localparam [1:0] COND_EQ = 2'd0;
localparam [1:0] COND_NE = 2'd1;
localparam [1:0] COND_LT = 2'd2;
localparam [1:0] COND_GE = 2'd3;

// ---- Pin groups (G [1:0]) ----
localparam [1:0] G_UIO = 2'd0;      // uio[7:0]: per-pin level, direction and owner
localparam [1:0] G_UO  = 2'd1;      // uo[7:0]: output only; bit 7 is the host port's
localparam [1:0] G_UI  = 2'd2;      // ui[7:0]: input only; bits 7:5 are the host port's
                                    // 3 reserved: reads 0

// ---- OUT_P / OUT_I modes ([3:2]): what the core's own unselected pins do ----
localparam [1:0] MODE_HOLD = 2'b00;   // keep level and direction (as v2)
localparam [1:0] MODE_ZERO = 2'b10;   // drive 0
localparam [1:0] MODE_Z    = 2'b11;   // release to high-Z (uo: hold the level, it has no high-Z)
// 01 reserved (as HOLD)

// ---- Serial flags ([4:0] of IN_S / OUT_S) ----
localparam SF_MSB   = 0;            // MSB first
localparam SF_CLK   = 1;            // drive a clock on the clock pin
localparam SF_CPOL  = 2;
localparam SF_CPHA  = 3;
localparam SF_FIFO  = 4;            // D: host FIFO instead of the register (ignored in the base)
