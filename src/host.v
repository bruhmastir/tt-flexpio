// SPI host port and config registers (v3). Spec: docs/design-notes.md, v3 "Host port".
//
// Physical layer: SPI target, MSB first, one transaction per CS_N low. CS_N, SCK and SDI arrive
// already synchronised (2 flops, project.v). SDI is sampled at the synchronised rising SCK edge;
// SDO changes right after it (the next bit), so it is stable for the host's next rising edge.
// SCK <= f_clk / 6. The first bit (of the status byte) is on SDO as soon as CS_N falls.
//
// A transaction: command byte, its argument bytes, then data bytes until CS_N rises. A CS_N rise
// in the middle of a byte drops that byte. During the command byte the chip sends the status
// byte: bits 3:0 = halted cores, bit 7 = a sticky flag is set.
//
// Commands (base): 9F ID, 02 WRITE_IMEM core addrH addrL + 4 bytes per word, 12 WRITE_DMEM addrH
// addrL + bytes, 13 READ_DMEM addrH addrL -> wait bytes 00.., marker 01, bytes, 22 WRITE_CFG reg +
// bytes, 23 READ_CFG reg -> bytes, 30 HALT mask, 31 RUN mask, 32 RESTART mask, 50 PEEK core ->
// PC(2) R0-R15(32) status(4) pins(3), 03 READ_IMEM core addrH addrL -> wait bytes 00.., marker 01,
// 4 bytes per word, 33 STEP mask (each halted core in the mask runs one instruction). Addresses and
// config registers auto-increment. Unknown and deferred commands (40 PUSH, 41 POP, 60 STATUS) are
// ignored: the chip sends 00.
// The host never stalls a core: its memory writes wait for a free port (one pending write; a
// second one arriving meanwhile is dropped and sets HOST_OVERRUN). A READ_DMEM byte that is not
// ready when its turn comes (a core kept the port busy for a whole byte time) is sent as FF and
// sets HOST_OVERRUN.
`default_nettype none

module host #(
	parameter [7:0] REV = 8'd1
) (
	input  wire        clk,
	input  wire        rst_n,
	input  wire        cs_n,          // synchronised
	input  wire        sck,
	input  wire        sdi,
	output wire        sdo,

	// Cores
	output reg  [1:0]  halted,
	output wire [1:0]  restart,
	output wire [1:0]  step,          // pulse: run one instruction (halted cores only)
	output reg  [3:0]  dbg_reg,       // PEEK: register index
	input  wire [31:0] dbg_data,      // per core
	input  wire [17:0] pc_e,
	input  wire [15:0] status0,
	input  wire [5:0]  stack_depth,
	input  wire [15:0] mbox_in_map,
	input  wire [15:0] mbox_out_map,
	input  wire [23:0] pins_now,      // {ui, uo, uio} as the cores see them

	// Instruction memories (port B)
	output reg         im_wr,
	output reg         im_core,
	output reg  [8:0]  im_addr,
	output reg  [31:0] im_data,
	input  wire [1:0]  im_ack,
	output wire        im_rd,         // READ_IMEM: port B read of core im_rcore, address im_raddr
	output wire        im_rcore,
	output wire [8:0]  im_raddr,
	input  wire [1:0]  im_rd_ack,
	input  wire [63:0] im_rdata,

	// Data memory
	output wire        dm_rd,
	output reg         dm_wr,
	output wire [10:0] dm_addr,
	output reg  [7:0]  dm_wdata,
	input  wire        dm_ack,
	input  wire [7:0]  dm_rdata,

	// Config: owners / free (pins.v), side-set bases, sticky flags
	output wire        pins_cfg_we,
	output wire [1:0]  pins_cfg_reg,
	output wire [7:0]  pins_cfg_data,
	input  wire [7:0]  uio_owner, uio_free,
	input  wire [6:0]  uo_owner,  uo_free,
	output reg  [9:0]  ss_base,
	output reg  [7:0]  dbg_cfg,       // config 0x08: DBG live view on uo[6:0]
	input  wire [1:0]  ev_collision,  // pulses per core
	input  wire [1:0]  ev_pin_fault
);
	localparam C_ID = 8'h9F, C_WIMEM = 8'h02, C_WDMEM = 8'h12, C_RDMEM = 8'h13,
	           C_WCFG = 8'h22, C_RCFG = 8'h23, C_HALT = 8'h30, C_RUN = 8'h31, C_RESTART = 8'h32,
	           C_PEEK = 8'h50, C_RIMEM = 8'h03, C_STEP = 8'h33;

	// ---- bit level ----
	reg       cs_q, sck_q;
	reg [2:0] bitn;
	reg [7:0] rx, tx;
	wire      start   = cs_q && !cs_n;                 // CS_N fell
	wire      rise    = !cs_n && sck && !sck_q;
	wire      byte_in = rise && bitn == 3'd7;
	wire [7:0] rx_byte = {rx[6:0], sdi};
	assign sdo = tx[7];

	// ---- transaction state ----
	reg [7:0]  cmd;
	reg [5:0]  idx;          // bytes received in this transaction (saturates at 63)
	reg [10:0] addr;
	reg [7:0]  creg;         // config register / PEEK byte index / argument byte
	reg [1:0]  wsub;         // WRITE_IMEM: bytes of the current word
	reg        tcore;        // WRITE_IMEM / PEEK: core
	reg        r_pend, r_buf_v, r_marked;
	reg [7:0]  r_buf;
	reg       dm_rd_q;          // a READ_DMEM read was acked last cycle: its byte is on dm_rdata
	reg       im_rd_q;          // a READ_IMEM read was acked last cycle: its word is on im_rdata
	reg [31:0] r_word;          // READ_IMEM: the word being sent
	reg [10:0] dm_waddr;
	reg [31:0] im_acc;          // WRITE_IMEM: the word being received
	reg [1:0]  ev_coll_q, ev_fault_q;
	reg [7:0]  flags;        // sticky: per core 3i collision, 3i+1 pin fault, 3i+2 write-protect; 7 overrun

	wire [7:0] status_byte = {|flags, 3'd0, 2'b00, halted};

	// Number of argument bytes per command (data starts at idx == nargs + 1)
	reg [2:0] nargs;
	always @(*) begin
		case (cmd)
			C_WIMEM, C_RIMEM:         nargs = 3'd3;
			C_WDMEM, C_RDMEM:         nargs = 3'd2;
			C_WCFG, C_RCFG, C_HALT, C_RUN, C_RESTART, C_PEEK, C_STEP: nargs = 3'd1;
			default:                  nargs = 3'd0;
		endcase
	end

	// ---- byte processing (combinational: the next state after rx_byte, and the next byte to send) ----
	reg [7:0]  n_cmd, n_creg, tx_next;
	reg [10:0] n_addr;
	reg [1:0]  n_wsub;
	reg        n_tcore, n_rpend, n_marked, take_buf, act_halt, act_run, act_restart, act_cfg_w, act_step;
	reg        n_imw, n_dmw, ovr;
	reg [31:0] n_imdata;
	wire [5:0] n_idx = (idx == 6'd63) ? idx : idx + 6'd1;
	always @(*) begin
		n_cmd = cmd; n_creg = creg; n_addr = addr; n_wsub = wsub; n_tcore = tcore;
		n_rpend = 1'b0; n_marked = r_marked; take_buf = 1'b0; ovr = 1'b0;
		act_halt = 1'b0; act_run = 1'b0; act_restart = 1'b0; act_cfg_w = 1'b0; act_step = 1'b0;
		n_imw = 1'b0; n_dmw = 1'b0; n_imdata = {im_acc[23:0], rx_byte};
		tx_next = 8'h00;
		if (idx == 6'd0) begin
			n_cmd = rx_byte; n_creg = 8'd0; n_wsub = 2'd0; n_marked = 1'b0;
			if (rx_byte == C_ID) tx_next = "F";
		end else begin
			case (cmd)
				C_ID: begin
					n_creg = creg + 8'd1;
					tx_next = creg == 8'd0 ? "X" : creg == 8'd1 ? 8'd3 : creg == 8'd2 ? REV : 8'h00;
				end
				C_WIMEM: begin
					if (idx == 6'd1) n_tcore = rx_byte[0];
					else if (idx == 6'd2) n_addr = {rx_byte[2:0], addr[7:0]};
					else if (idx == 6'd3) n_addr = {addr[10:8], rx_byte};
					else begin
						n_wsub = wsub + 2'd1;
						if (wsub == 2'd3) begin
							n_imw = 1'b1;
							n_addr = addr + 11'd1;
						end
					end
				end
				C_WDMEM, C_RDMEM: begin
					if (idx == 6'd1) n_addr = {rx_byte[2:0], addr[7:0]};
					else if (idx == 6'd2) begin
						n_addr = {addr[10:8], rx_byte};
						if (cmd == C_RDMEM) n_rpend = 1'b1;          // fetch the first byte
					end else if (cmd == C_WDMEM) begin
						n_dmw = 1'b1;
						n_addr = addr + 11'd1;
					end
					if (cmd == C_RDMEM && idx >= 6'd2) begin
						// the byte after this one: wait byte, marker, or data
						if (!r_marked) begin
							tx_next = r_buf_v ? 8'h01 : 8'h00;
							n_marked = r_buf_v;
						end else begin
							tx_next = r_buf_v ? r_buf : 8'hFF;
							ovr = !r_buf_v;
							take_buf = 1'b1;
							n_addr = (idx == 6'd2) ? n_addr : addr + 11'd1;
							n_rpend = 1'b1;
						end
					end
				end
				C_WCFG: begin
					if (idx == 6'd1) n_creg = rx_byte;
					else begin act_cfg_w = 1'b1; n_creg = creg + 8'd1; end
				end
				C_RCFG: begin
					// creg = the register to send next; the argument byte sets it
					if (idx == 6'd1) n_creg = rx_byte;
					else             n_creg = creg + 8'd1;
									end
				C_HALT:    if (idx == 6'd1) act_halt = 1'b1;
				C_RUN:     if (idx == 6'd1) act_run = 1'b1;
				C_RESTART: if (idx == 6'd1) act_restart = 1'b1;
				C_STEP:    if (idx == 6'd1) act_step = 1'b1;
				C_RIMEM: begin
					if (idx == 6'd1) n_tcore = rx_byte[0];
					else if (idx == 6'd2) n_addr = {rx_byte[2:0], addr[7:0]};
					else if (idx == 6'd3) begin n_addr = {addr[10:8], rx_byte}; n_rpend = 1'b1; end
					if (idx >= 6'd3) begin
						if (!r_marked) begin
							tx_next = r_buf_v ? 8'h01 : 8'h00;
							n_marked = r_buf_v;
						end else begin
							// 4 bytes per word, high byte first; the next word is fetched after the last
							case (wsub)
								2'd0: tx_next = r_word[31:24];
								2'd1: tx_next = r_word[23:16];
								2'd2: tx_next = r_word[15:8];
								default: tx_next = r_word[7:0];
							endcase
							if (!r_buf_v) tx_next = 8'hFF;
							ovr = !r_buf_v;
							n_wsub = wsub + 2'd1;
							if (wsub == 2'd3) begin
								take_buf = 1'b1;
								n_addr = addr + 11'd1;
								n_rpend = 1'b1;
							end
						end
					end
				end
				C_PEEK: begin
					if (idx == 6'd1) begin n_tcore = rx_byte[0]; n_creg = 8'd0; end
					else             n_creg = creg + 8'd1;
				end
				default: ;
			endcase
		end
	end

	// ---- read muxes (plain always blocks: a function that reads module signals is not
	// re-evaluated by @* when only those signals change) ----
	// sel / sel_core: the config register or PEEK byte to send next, after the byte now arriving
	wire [7:0] sel      = n_creg;
	wire       sel_core = n_tcore;
	reg [7:0] cfg_q;           // config register sel
	always @(*) begin
		case (sel)
			8'h00: cfg_q = uio_owner;
			8'h01: cfg_q = uio_free;
			8'h02: cfg_q = {1'b0, uo_owner};
			8'h03: cfg_q = {1'b0, uo_free};
			8'h04: cfg_q = {3'd0, ss_base[4:0]};
			8'h05: cfg_q = {3'd0, ss_base[9:5]};
			8'h06: cfg_q = flags;
			8'h08: cfg_q = dbg_cfg;
			default: cfg_q = 8'h00;   // 0x07, 0x09 (write-protect, IRQ) not yet, others unused
		endcase
	end

	// PEEK: byte creg of the snapshot of core tcore (bytes 2..33: R0..R15, high byte first)
	// dbg_reg is registered (timing, 2026-12-09): sel comes from the byte now arriving, and dbg_reg
	// drives the core's shared Rd read port, whose stall logic decides finish. PEEK data passes dbg_q
	// in the core as well, so it is two clocks behind sel, far less than an SPI byte.
	always @(posedge clk or negedge rst_n)
		if (!rst_n) dbg_reg <= 4'd0;
		else        dbg_reg <= sel[5:1] - 5'd1;
	wire [15:0] pk_r = sel_core ? dbg_data[31:16] : dbg_data[15:0];
	reg  [7:0]  peek_q;
	always @(*) begin
		if (sel == 8'd0)      peek_q = {7'd0, sel_core ? pc_e[17] : pc_e[8]};
		else if (sel == 8'd1) peek_q = sel_core ? pc_e[16:9] : pc_e[7:0];
		else if (sel < 8'd34) peek_q = sel[0] ? pk_r[7:0] : pk_r[15:8];
		else case (sel)
			8'd34:   peek_q = sel_core ? status0[15:8] : status0[7:0];
			8'd35:   peek_q = sel_core ? {flags[5:3], 2'd0, stack_depth[5:3]} : {flags[2:0], 2'd0, stack_depth[2:0]};
			8'd36:   peek_q = sel_core ? mbox_in_map[15:8]  : mbox_in_map[7:0];
			8'd37:   peek_q = sel_core ? mbox_out_map[15:8] : mbox_out_map[7:0];
			8'd38:   peek_q = pins_now[7:0];
			8'd39:   peek_q = pins_now[15:8];
			8'd40:   peek_q = pins_now[23:16];
			default: peek_q = 8'h00;
		endcase
	end

	// The byte that goes out next
	wire [7:0] tx_out = (idx != 6'd0 && cmd == C_RCFG) ? cfg_q
	                  : (idx != 6'd0 && cmd == C_PEEK) ? peek_q : tx_next;


	// ---- host memory ports ----
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) dm_rd_q <= 1'b0;
		else        dm_rd_q <= dm_rd && dm_ack;
	end
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) im_rd_q <= 1'b0;
		else        im_rd_q <= im_rd && im_rd_ack[tcore];
	end
	assign dm_addr = dm_wr ? dm_waddr : addr;
	assign dm_rd    = r_pend && cmd == C_RDMEM && !dm_wr;
	assign im_rd    = r_pend && cmd == C_RIMEM && !im_wr;
	assign im_raddr = addr[8:0];
	assign im_rcore = tcore;
	// RESTART is registered (timing, 2026-12-08): decoding it from rx in the same cycle and sending it
	// into both cores' fetch and stall logic was the slowest path on the chip. The pulse now comes one
	// clock after the byte, and halted is cleared at the same edge as before relative to the pulse
	// (the core sees restart while still halted), so the core never runs a cycle in between.
	reg [1:0] restart_q, step_q;
	assign restart = restart_q;
	assign step    = step_q;
	assign pins_cfg_we   = byte_in && act_cfg_w && creg < 8'd4;
	assign pins_cfg_reg  = creg[1:0];
	assign pins_cfg_data = rx_byte;

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			cs_q <= 1'b1; sck_q <= 1'b0; bitn <= 3'd0; rx <= 8'd0; tx <= 8'd0;
			dm_waddr <= 11'd0; im_acc <= 32'd0;
			cmd <= 8'd0; idx <= 6'd0; addr <= 11'd0; creg <= 8'd0; wsub <= 2'd0; tcore <= 1'b0;
			r_pend <= 1'b0; r_buf_v <= 1'b0; r_marked <= 1'b0; r_buf <= 8'd0;
			flags <= 8'd0; ev_coll_q <= 2'b00; ev_fault_q <= 2'b00; halted <= 2'b11; ss_base <= 10'd0; dbg_cfg <= 8'd0; restart_q <= 2'b00; step_q <= 2'b00; r_word <= 32'd0;
			im_wr <= 1'b0; im_core <= 1'b0; im_addr <= 9'd0; im_data <= 32'd0;
			dm_wr <= 1'b0; dm_wdata <= 8'd0;
		end else begin
			cs_q  <= cs_n;
			sck_q <= sck;
			restart_q <= (byte_in && act_restart) ? rx_byte[1:0] : 2'b00;
			if (restart_q != 2'b00) halted <= halted & ~restart_q;
			step_q <= (byte_in && act_step) ? rx_byte[1:0] & halted : 2'b00;

			// memory handshakes
			if (im_wr && im_ack[im_core]) im_wr <= 1'b0;
			if (dm_wr && dm_ack) dm_wr <= 1'b0;
			if ((dm_rd && dm_ack) || (im_rd && im_rd_ack[tcore])) r_pend <= 1'b0;

			// sticky flags
			// (events registered first, timing 2026-12-09: the collision compare sits behind the cores'
			// address decode; a sticky flag one clock later changes nothing the host can see)
			ev_coll_q <= ev_collision; ev_fault_q <= ev_pin_fault;
			flags[0] <= flags[0] | ev_coll_q[0];
			flags[1] <= flags[1] | ev_fault_q[0];
			flags[3] <= flags[3] | ev_coll_q[1];
			flags[4] <= flags[4] | ev_fault_q[1];

			if (cs_n) begin
				bitn <= 3'd0;
				idx  <= 6'd0;
			end
			if (start) begin
				tx   <= status_byte;
				bitn <= 3'd0;
				idx  <= 6'd0;
				r_buf_v <= 1'b0; r_marked <= 1'b0;
			end else if (rise) begin
				rx   <= rx_byte;
				bitn <= bitn + 3'd1;
				tx   <= {tx[6:0], 1'b0};
				if (bitn == 3'd7) begin
					tx    <= tx_out;
					idx   <= n_idx;
					cmd   <= n_cmd; creg <= n_creg; addr <= n_addr; wsub <= n_wsub; tcore <= n_tcore;
					r_marked <= n_marked;
					if (n_rpend) r_pend <= 1'b1;
					if (take_buf) r_buf_v <= 1'b0;
					if (ovr) flags[7] <= 1'b1;
					if (cmd == C_WIMEM && idx >= 6'd4) im_acc <= n_imdata;
					if (n_imw) begin
						if (im_wr) flags[7] <= 1'b1;            // previous word still pending: drop this one
						else begin im_wr <= 1'b1; im_core <= tcore; im_addr <= addr[8:0]; im_data <= n_imdata; end
					end
					if (n_dmw) begin
						if (dm_wr) flags[7] <= 1'b1;
						else begin dm_wr <= 1'b1; dm_wdata <= rx_byte; dm_waddr <= addr; end
					end
					if (act_halt)  halted <= halted | rx_byte[1:0];
					if (act_run)   halted <= halted & ~rx_byte[1:0];
					if (act_cfg_w) case (creg)
						8'h04: ss_base[4:0] <= rx_byte[4:0];
						8'h05: ss_base[9:5] <= rx_byte[4:0];
						8'h06: flags <= flags & ~rx_byte;        // write 1 to clear
						8'h08: dbg_cfg <= rx_byte;
						default: ;
					endcase
				end
			end
			// READ_DMEM: capture the byte one cycle after its read was acked
			if (dm_rd_q) begin r_buf <= dm_rdata; r_buf_v <= 1'b1; end
			if (im_rd_q) begin r_word <= tcore ? im_rdata[63:32] : im_rdata[31:0]; r_buf_v <= 1'b1; end
		end
	end

endmodule
