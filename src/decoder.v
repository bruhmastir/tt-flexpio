// Instruction decoder (v3): opcode flags and register numbers from the instruction register.
// Field positions: src/flexpio_isa.vh. A reserved opcode matches no flag: a 1-cycle NOP.
`default_nettype none

module decoder (
	input  wire [31:0] ir,
	output wire o_in_p, o_in_pi, o_out_p, o_out_i, o_pinown, o_in_s, o_out_s, o_rate, o_ratei,
	output wire o_wait, o_waiti, o_delay, o_load, o_store, o_send, o_recv, o_mbox, o_cstore,
	output wire o_ldi, o_mov, o_alu, o_alui, o_jmp, o_call, o_ret, o_br, o_bri, o_brbit, o_djnz,
	output wire o_jmpr, o_brq, o_push, o_pull, o_fstat, o_irq, o_crc, o_crcrd, o_crccfg, o_sermode,
	output wire o_ctl,          // control instruction: 2 cycles, taken or not
	output wire o_bform,        // branch register layout (Ra [20:17], Rb [16:13])
	output wire o_wt,           // WAIT, either form
	output wire [3:0] f_rd,     // Rd field [22:19] (also a source: STORE, OUT_S, CSTORE, WAIT Rt)
	output wire [3:0] ra_i,     // first source register
	output wire [3:0] rb_i      // second source register
);
	`include "flexpio_isa.vh"
	wire [5:0] op = ir[31:26];
	assign o_in_p   = op == OP_IN_P;    assign o_in_pi  = op == OP_IN_PI;
	assign o_out_p  = op == OP_OUT_P;   assign o_out_i  = op == OP_OUT_I;
	assign o_pinown = op == OP_PINOWN;
	assign o_in_s   = op == OP_IN_S;    assign o_out_s  = op == OP_OUT_S;
	assign o_rate   = op == OP_RATE;    assign o_ratei  = op == OP_RATEI;
	assign o_wait   = op == OP_WAIT;    assign o_waiti  = op == OP_WAITI;
	assign o_delay  = op == OP_DELAY;
	assign o_load   = op == OP_LOAD;    assign o_store  = op == OP_STORE;
	assign o_send   = op == OP_SEND;    assign o_recv   = op == OP_RECV;   assign o_mbox = op == OP_MBOX;
	assign o_cstore = op == OP_CSTORE;
	assign o_ldi    = op == OP_LDI;     assign o_mov    = op == OP_MOV;
	assign o_alu    = op == OP_ALU;     assign o_alui   = op == OP_ALUI;
	assign o_jmp    = op == OP_JMP;     assign o_call   = op == OP_CALL;   assign o_ret = op == OP_RET;
	assign o_br     = op == OP_BR;      assign o_bri    = op == OP_BRI;
	assign o_brbit  = op == OP_BRBIT;   assign o_djnz   = op == OP_DJNZ;
	assign o_push   = op == OP_PUSH;    assign o_pull   = op == OP_PULL;
	assign o_fstat  = op == OP_FSTAT;   assign o_irq    = op == OP_IRQ;
	assign o_sermode = op == OP_SERMODE;
	assign o_crc    = op == OP_CRC;     assign o_crccfg = op == OP_CRCCFG;     assign o_crcrd  = op == OP_CRCRD;
	assign o_jmpr   = op == OP_JMPR;    assign o_brq    = op == OP_BRQ;
	assign o_bform  = o_br || o_bri || o_brbit || o_djnz;
	assign o_ctl    = o_jmp || o_call || o_ret || o_bform || o_jmpr || o_brq;
	assign o_wt     = o_wait || o_waiti;
	assign f_rd     = ir[22:19];
	assign ra_i     = (o_bform || o_jmpr) ? ir[20:17] : ir[18:15];
	assign rb_i     = o_bform ? ir[16:13] : ir[14:11];
endmodule
