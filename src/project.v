/*
 * Copyright (c) 2024 Your Name
 * SPDX-License-Identifier: Apache-2.0
 */

`default_nettype none

module tt_um_bruhmastir_flexpio (
	input  wire [7:0] ui_in,    // Dedicated inputs
	output wire [7:0] uo_out,   // Dedicated outputs
	input  wire [7:0] uio_in,   // IOs: Input path
	output wire [7:0] uio_out,  // IOs: Output path
	output wire [7:0] uio_oe,   // IOs: Enable path (active high: 0=input, 1=output)
	input  wire       ena,      // Always 1 when powered; ignored
	input  wire       clk,      // Clock
	input  wire       rst_n     // Active-low reset
);
	`include "flexpio_isa.vh"

	// =========================================================================
	// Parameters
	// =========================================================================
	localparam ADDR_W    = 8;          // Address width in the ISA (jump targets, STORE, loader address byte)
	localparam MEM_AW    = ADDR_W + 1; // Memory address = {page, address}: 512 words (step 11)
	localparam NUM_CORES = 2; // Set to 1 or 2
	localparam USE_SRAM  = 1; // 1 = IHP 2-port SRAM macro 512x16 (needs MEM_AW = 9), 0 = flip-flop memory
	localparam MBOX_DEPTH = 2; // Messages per mailbox queue: 2, or 1 if area or timing needs it

	// =========================================================================
	// Input Synchronization & Control Edge Detection
	// =========================================================================
	reg [7:0] uio_sync1, uio_sync2;
	reg [7:0] ui_in_sync1, ui_in_sync2, ui_in_prev;

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			uio_sync1   <= 8'd0;
			uio_sync2   <= 8'd0;
			ui_in_sync1 <= 8'd0;
			ui_in_sync2 <= 8'd0;
			ui_in_prev  <= 8'd0;
		end else begin
			uio_sync1   <= uio_in;
			uio_sync2   <= uio_sync1;

			ui_in_sync1 <= ui_in;
			ui_in_sync2 <= ui_in_sync1;
			ui_in_prev  <= ui_in_sync2;
		end
	end

	// Control signals & edge detectors
	wire halt_pin    =  ui_in_sync2[7];
	wire halt_rise   =  ui_in_sync2[7] & ~ui_in_prev[7];
	wire halt_fall   = ~ui_in_sync2[7] &  ui_in_prev[7];

	wire strobe      =  ui_in_sync2[6];
	wire strobe_edge =  ui_in_sync2[6] ^  ui_in_prev[6];

	wire resume      =  ui_in_sync2[3];   // RESUME: only read when HALT falls

	wire load        =  ui_in_sync2[5];
	wire load_rise   =  ui_in_sync2[5] & ~ui_in_prev[5];
	wire load_fall   = ~ui_in_sync2[5] &  ui_in_prev[5];

	wire [1:0] dbg_sel = ui_in_sync2[5:4];
	wire [2:0] dbg_reg = ui_in_sync2[2:0];

	// Which cores the current halt applies to. Loaded when HALT rises at the sync1 stage,
	// so it is valid by the time `halt` rises one cycle later.
	wire halt_rise_s1 = ui_in_sync1[7] & ~ui_in_sync2[7];

	// Halt mode (ui[6]) and core number (ui[2:0]), sampled with HALT at the sync1 stage:
	//   mode 0 = all cores halt; mode 1 = only core `ui[2:0]` halts (low bits only: 2 cores use ui[0]).
	wire       mode_now = ui_in_sync1[6];
	wire [2:0] core_now = ui_in_sync1[2:0] & (NUM_CORES - 1);
	reg  [NUM_CORES-1:0] sel_now;
	integer k;
	always @(*) begin
		for (k = 0; k < NUM_CORES; k = k + 1)
			sel_now[k] = !mode_now || (core_now == k);
	end

	// One-core mode, latched with the selection; holds until the next HALT rise
	reg one_core_q;
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n)            one_core_q <= 1'b0;
		else if (halt_rise_s1) one_core_q <= mode_now;
	end

	reg  [NUM_CORES-1:0] sel_q;
	wire [NUM_CORES-1:0] sel_d = halt_rise_s1 ? sel_now : sel_q;   // value sel_q takes next

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) sel_q <= {NUM_CORES{1'b1}};   // after reset, every core is halted
		else        sel_q <= sel_d;
	end

	// Configuration of the cores
	// CONFIG = ui[4], latched when LOAD rises and cleared when HALT rises:
	// the loader's word writes go to config registers instead of memory, and the readback that
	// follows (LOAD falls) shows those registers. Latching keeps a debug-view bit left on the shared
	// pin from turning a plain memory readback into a config readback.
	reg config_mode;
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n)         config_mode <= 1'b0;
		else if (halt_rise) config_mode <= 1'b0;
		else if (load_rise) config_mode <= ui_in_sync2[4];
	end
	wire cfg_we      = load_we &&  config_mode && !one_core_q;   // config only in all-core mode
	wire mem_load_we = load_we && !config_mode;   // to the memory port mux

	// Loader page (step 11): latched from ui[0] when LOAD rises, like CONFIG from ui[4]. ui[0] carries
	// no nibble data at that moment (nibbles only count on STROBE edges), so this works in both modes.
	reg ld_page;
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n)         ld_page <= 1'b0;
		else if (load_rise) ld_page <= ui_in_sync2[0];
	end

	wire [NUM_CORES-1:0] enabled;
	wire [7:0]           cfg_owners;
	wire                 cfg_owner_we;
	wire [7:0]           cfg_rdata;
	wire [2*NUM_CORES-1:0] cfg_wmask;     // step 8: page write masks
	wire                   cfg_prio1;     // step 8: port 1 wins a double write
	wire [2*NUM_CORES-1:0] mflags;        // step 8: sticky [2i] fault, [2i+1] collision
	wire                   mem_collide;

	// Startup HALT gating
	reg started;
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			started <= 1'b0;
		end else if (halt_fall) begin
			started <= 1'b1; // Start core(s) after host releases HALT once
		end
	end

	wire halt = halt_pin || !started;

	// Per-core halt: selected by this halt, not started yet, or disabled in the config
	wire [NUM_CORES-1:0] halt_c      = ({NUM_CORES{halt_pin}} & sel_q) | {NUM_CORES{!started}} | ~enabled;
	wire [NUM_CORES-1:0] halt_fall_c =  {NUM_CORES{halt_fall}} & sel_q & enabled;

	// One cycle early (sync1 lookahead), registered, per core: the memory read-address mux
	// The core reads its first address in the cycle HALT falls (program_counter.v), so the port
	// must be the core's in that cycle, including the first start (HALT falls one cycle later at sync2)
	wire                 halt_fall_s1 = ui_in_sync2[7] & ~ui_in_sync1[7];
	wire [NUM_CORES-1:0] halt_next_c = ({NUM_CORES{ui_in_sync1[7]}} & sel_d)
	                                 | {NUM_CORES{!started && !halt_fall_s1 && !halt_fall}}
	                                 | ~enabled;

	// Dedicated HALT replica flop for imem_raddr mux (reduces fanout/buffer chain)
	(* keep = "true" *) reg [NUM_CORES-1:0] halt_imem_q;

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) halt_imem_q <= {NUM_CORES{1'b1}};
		else        halt_imem_q <= halt_next_c;
	end

	// =========================================================================
	// Shared Top-Level Interconnects
	// =========================================================================
	// Loader
	wire              load_we;
	wire [ADDR_W-1:0] load_raddr;
	wire [ADDR_W-1:0] load_waddr;
	wire [15:0]       load_wdata;
	wire [7:0]        readback_byte;

	// Instruction Memory
	wire [MEM_AW-1:0] imem_waddr0;
	wire [15:0]       imem_wdata0;
	wire              imem_we0;
	wire [MEM_AW-1:0] imem_raddr0;
	wire              imem_ren0;
	wire [15:0]       instr0;
	wire [15:0]       instr1;

	// Pin Driver
	wire [7:0]        pin_out;
	wire [7:0]        pin_oe;
	wire [7:0]        pin_owner;

	// =========================================================================
	// Per-Core Interconnect Arrays (0 to NUM_CORES-1)
	// =========================================================================
	wire [MEM_AW-1:0] core_pc_f         [0:NUM_CORES-1];   // {page, address}
	wire [ADDR_W-1:0] core_pc_e         [0:NUM_CORES-1];
	wire              core_imem_ren     [0:NUM_CORES-1];
	wire              core_imem_we      [0:NUM_CORES-1];
	wire [MEM_AW-1:0] core_imem_waddr   [0:NUM_CORES-1];
	wire              core_page_e       [0:NUM_CORES-1];
	wire              core_dpage        [0:NUM_CORES-1];
	wire [15:0]       core_imem_wdata   [0:NUM_CORES-1];

	wire              core_pin_update   [0:NUM_CORES-1];
	wire [7:0]        core_pin_mask     [0:NUM_CORES-1];
	wire [7:0]        core_pin_value    [0:NUM_CORES-1];
	wire [1:0]        core_pin_mode     [0:NUM_CORES-1]; // Matches pin_driver mode width

	wire [7:0]        core_alt_oe       [0:NUM_CORES-1];
	wire [7:0]        core_alt_out      [0:NUM_CORES-1];
	wire [7:0]        core_alt_sel      [0:NUM_CORES-1];

	wire              core_set_owner    [0:NUM_CORES-1];
	wire [7:0]        core_owner_mask   [0:NUM_CORES-1];
	wire [7:0]        core_owner_vals   [0:NUM_CORES-1];

	wire [7:0]        core_dbg_reg_data [0:NUM_CORES-1];
	wire              core_delay_stall  [0:NUM_CORES-1];
	wire              core_wait_stall   [0:NUM_CORES-1];
	wire              core_busy         [0:NUM_CORES-1];
	wire [2:0]        core_stack_depth  [0:NUM_CORES-1];
	wire              core_send_stall   [0:NUM_CORES-1];
	wire              core_recv_stall   [0:NUM_CORES-1];

	// Mailboxes: packed per-core buses, core i at [i*W +: W]
	wire [NUM_CORES-1:0]   mb_send_req, mb_recv_req, mb_send_stall, mb_recv_stall, mb_recv_wr;
	wire [NUM_CORES*3-1:0] mb_core_sel;
	wire [NUM_CORES*8-1:0] mb_send_data, mb_recv_data, mb_in_map, mb_out_map;
	wire [NUM_CORES*2-1:0] mb_in_cnt, mb_out_cnt;

	// =========================================================================
	// Core Instantiation(s)
	// =========================================================================
	genvar i;
	generate
		for (i = 0; i < NUM_CORES; i = i + 1) begin : gen_cores
			// Core i starts at address 0 of page i (core 0 at 0, core 1 at 256): each core has
			// 256 words of its own and can still reach the other page on purpose (step 11)

			pio_core #(
				.ADDR_W     (ADDR_W),
				.START_ADDR (0),
				.START_PAGE (i)
			) u_core (
				.clk          (clk),
				.rst_n        (rst_n),
				.halt         (halt_c[i]),
				.halt_fall    (halt_fall_c[i]),
				.resume       (resume),
				.instr        ((i == 0) ? instr0 : instr1),
				.ui_in_pins   (ui_in_sync2),
				.uio_pins     (uio_sync2),
				.pc_f         (core_pc_f[i]),
				.imem_ren     (core_imem_ren[i]),
				.imem_we      (core_imem_we[i]),
				.imem_waddr   (core_imem_waddr[i]),
				.imem_wdata   (core_imem_wdata[i]),
				.pin_update   (core_pin_update[i]),
				.pin_mask     (core_pin_mask[i]),
				.pin_value    (core_pin_value[i]),
				.pin_mode     (core_pin_mode[i]),
				.alt_oe       (core_alt_oe[i]),
				.alt_out      (core_alt_out[i]),
				.alt_sel      (core_alt_sel[i]),
				.set_owner    (core_set_owner[i]),
				.owner_mask   (core_owner_mask[i]),
				.owner_vals   (core_owner_vals[i]),
				.mbox_send_req   (mb_send_req[i]),
				.mbox_recv_req   (mb_recv_req[i]),
				.mbox_core_sel   (mb_core_sel[i*3 +: 3]),
				.mbox_send_data  (mb_send_data[i*8 +: 8]),
				.mbox_send_stall (mb_send_stall[i]),
				.mbox_recv_stall (mb_recv_stall[i]),
				.mbox_recv_wr    (mb_recv_wr[i]),
				.mbox_recv_data  (mb_recv_data[i*8 +: 8]),
				.mbox_in_map     (mb_in_map[i*8 +: 8]),
				.mbox_out_map    (mb_out_map[i*8 +: 8]),
				.send_stall   (core_send_stall[i]),
				.recv_stall   (core_recv_stall[i]),
				.pc_e         (core_pc_e[i]),
				.page_e       (core_page_e[i]),
				.dpage        (core_dpage[i]),
				.dbg_reg      (dbg_reg),
				.dbg_reg_data (core_dbg_reg_data[i]),
				.delay_stall  (core_delay_stall[i]),
				.wait_stall   (core_wait_stall[i]),
				.busy         (core_busy[i]),
				.stack_depth  (core_stack_depth[i])
			);
		end
	endgenerate

	// =========================================================================
	// Mailboxes
	// =========================================================================
	// A restart of core i (HALT falls with RESUME = 0) empties every queue to and from core i, so a
	// reloaded program sees no stale messages. Resume keeps them.
	mailbox #(
		.NUM_CORES  (NUM_CORES),
		.MBOX_DEPTH (MBOX_DEPTH)
	) u_mailbox (
		.clk        (clk),
		.rst_n      (rst_n),
		.clear      (halt_fall_c & {NUM_CORES{!resume}}),
		.send_req   (mb_send_req),
		.recv_req   (mb_recv_req),
		.core_sel   (mb_core_sel),
		.send_data  (mb_send_data),
		.send_stall (mb_send_stall),
		.recv_stall (mb_recv_stall),
		.recv_wr    (mb_recv_wr),
		.recv_data  (mb_recv_data),
		.mbox_in    (mb_in_map),
		.mbox_out   (mb_out_map),
		.in_cnt     (mb_in_cnt),
		.out_cnt    (mb_out_cnt)
	);

	// =========================================================================
	// IMEM Arbitration (Loader vs. Core(s))
	// =========================================================================
	// Each core fetches and STOREs through its own port. The loader writes and reads through ONE
	// port: core 0's in all-core mode, the halted core's in one-core mode (never a running core's).
	// A halted core's port reads the loader address; only the loader's port is used for readback.
	wire [NUM_CORES-1:0] ld_port;
	generate
		if (NUM_CORES == 2) begin : gen_ld_dual
			assign ld_port = one_core_q ? sel_q : 2'b01;
		end else begin : gen_ld_single
			assign ld_port = 1'b1;
		end
	endgenerate

	wire [MEM_AW-1:0] ld_raddr = {ld_page, load_raddr};
	wire [MEM_AW-1:0] ld_waddr = {ld_page, load_waddr};
	assign imem_raddr0 = halt_imem_q[0] ? ld_raddr : core_pc_f[0];
	assign imem_ren0   = halt_c[0]      ? 1'b1       : core_imem_ren[0];
	// Memory controller (step 8): a core's STORE only writes a page its mask allows (the page is
	// the address's top bit, from the core's data-page flop); otherwise it is dropped and sets the
	// core's sticky fault bit. The loader ignores the masks. No case stalls a core.
	wire [NUM_CORES-1:0] st_ok, fault_set;
	generate
		for (i = 0; i < NUM_CORES; i = i + 1) begin : gen_wprot
			assign st_ok[i]     = cfg_wmask[2*i + core_imem_waddr[i][MEM_AW-1]];
			assign fault_set[i] = core_imem_we[i] && !halt_c[i] && !st_ok[i];
		end
	endgenerate

	assign imem_we0    = halt_c[0]      ? (mem_load_we && ld_port[0]) : (core_imem_we[0] && st_ok[0]);
	assign imem_waddr0 = halt_c[0]      ? ld_waddr : core_imem_waddr[0];
	assign imem_wdata0 = halt_c[0]      ? load_wdata : core_imem_wdata[0];

	wire [MEM_AW-1:0] imem_raddr1;
	wire              imem_ren1, imem_we1;
	wire [MEM_AW-1:0] imem_waddr1;
	wire [15:0]       imem_wdata1;
	wire [15:0]       instr_ld;      // the word the loader reads back
	generate
		if (NUM_CORES == 2) begin : gen_port1
			assign imem_raddr1 = halt_imem_q[1] ? ld_raddr : core_pc_f[1];
			assign imem_ren1   = halt_c[1]      ? 1'b1       : core_imem_ren[1];
			assign imem_we1    = halt_c[1]      ? (mem_load_we && ld_port[1]) : (core_imem_we[1] && st_ok[1]);
			assign imem_waddr1 = halt_c[1]      ? ld_waddr : core_imem_waddr[1];
			assign imem_wdata1 = halt_c[1]      ? load_wdata : core_imem_wdata[1];
			assign instr_ld    = ld_port[1] ? instr1 : instr0;
		end else begin : gen_port1_off
			assign imem_raddr1 = {MEM_AW{1'b0}};
			assign imem_ren1   = 1'b0;
			assign imem_we1    = 1'b0;
			assign imem_waddr1 = {MEM_AW{1'b0}};
			assign imem_wdata1 = 16'h0000;
			assign instr_ld    = instr0;
		end
	endgenerate

	imem #(
		.ADDR_W   (MEM_AW),
		.USE_SRAM (USE_SRAM)
	) u_instr_mem (
		.clk    (clk),
		// Port 0: core 0 / loader
		.ren0   (imem_ren0),
		.raddr0 (imem_raddr0),
		.we0    (imem_we0),
		.waddr0 (imem_waddr0),
		.wdata0 (imem_wdata0),
		.instr0 (instr0),
		// Port 1: core 1, or the loader when core 1 is halted alone
		.ren1   (imem_ren1),
		.raddr1 (imem_raddr1),
		.we1    (imem_we1),
		.waddr1 (imem_waddr1),
		.wdata1 (imem_wdata1),
		.instr1 (instr1),
		.prio1   (cfg_prio1),
		.collide (mem_collide)
	);

	// =========================================================================
	// Pin Driver & Dual-Core Ownership Wiring
	// =========================================================================
	wire       drv_set_owner1;
	wire [7:0] drv_owner_mask1;
	wire [7:0] drv_owner_vals1;
	wire       drv_update1;
	wire [7:0] drv_mask1;
	wire [7:0] drv_value1;
	wire [1:0] drv_mode1;
	wire [7:0] drv_alt_sel1;
	wire [7:0] drv_alt_out1;
	wire [7:0] drv_alt_oe1;

	generate
		if (NUM_CORES == 2) begin : gen_pin_dual
			assign drv_set_owner1  = !halt_c[1] && core_set_owner[1];
			assign drv_owner_mask1 = core_owner_mask[1];
			assign drv_owner_vals1 = core_owner_vals[1];

			assign drv_update1    = core_pin_update[1] && !halt_c[1];
			assign drv_mask1      = core_pin_mask[1];
			assign drv_value1     = core_pin_value[1];
			assign drv_mode1      = core_pin_mode[1];
			assign drv_alt_sel1   = core_alt_sel[1];
			assign drv_alt_out1   = core_alt_out[1];
			assign drv_alt_oe1    = core_alt_oe[1];
		end else begin : gen_pin_single
			assign drv_set_owner1  = 1'b0;
			assign drv_owner_mask1 = 8'd0;
			assign drv_owner_vals1 = 8'd0;
			assign drv_update1    = 1'b0;
			assign drv_mask1      = 8'h00;
			assign drv_value1     = 8'h00;
			assign drv_mode1      = 2'b00;
			assign drv_alt_sel1   = 8'h00;
			assign drv_alt_out1   = 8'h00;
			assign drv_alt_oe1    = 8'h00;
		end
	endgenerate
	pin_driver u_pin_driver (
		.clk       (clk),
		.rst_n     (rst_n),
		.set_owner0 (core_set_owner[0] && !halt_c[0]),
		.Rmask0     (core_owner_mask[0]),
		.Rowner0    (core_owner_vals[0]),
		.update0   (core_pin_update[0] && !halt_c[0]),
		.mask0     (core_pin_mask[0]),
		.value0    (core_pin_value[0]),
		.mode0     (core_pin_mode[0]),
		.set_owner1 (drv_set_owner1),
		.Rmask1     (drv_owner_mask1),
		.Rowner1    (drv_owner_vals1),
		.update1   (drv_update1),
		.mask1     (drv_mask1),
		.value1    (drv_value1),
		.mode1     (drv_mode1),
		.alt_sel0  (core_alt_sel[0]),
		.alt_out0  (core_alt_out[0]),
		.alt_oe0   (core_alt_oe[0]),
		.alt_sel1  (drv_alt_sel1),
		.alt_out1  (drv_alt_out1),
		.alt_oe1   (drv_alt_oe1),
		.host_owner_we (cfg_owner_we),
		.host_owner    (cfg_owners),
		.pin_out   (pin_out),
		.pin_oe    (pin_oe),
		.pin_owner (pin_owner)
	);
	// =========================================================================
	// Nibble front end (one-core halt mode)
	// =========================================================================
	// With one core halted the other keeps its uio pins, so the host sends each loader byte as two
	// nibbles on ui[3:0], high nibble first, one STROBE toggle each. Every second toggle hands the
	// loader one byte and one strobe, so the byte protocol (address, then [15:8], [7:0]; readback)
	// is unchanged. A change of HALT or LOAD restarts at the high nibble.
	reg       nib_phase;   // 0 = next toggle is a high nibble, 1 = low nibble
	reg [3:0] nib_hi;
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			nib_phase <= 1'b0;
			nib_hi    <= 4'h0;
		end else if (halt_rise || load_rise || load_fall) begin
			nib_phase <= 1'b0;
		end else if (strobe_edge && halt && one_core_q) begin
			if (!nib_phase) nib_hi <= ui_in_sync2[3:0];
			nib_phase <= !nib_phase;
		end
	end
	wire       ld_strobe_edge = one_core_q ? (strobe_edge && nib_phase) : strobe_edge;
	wire [7:0] ld_data        = one_core_q ? {nib_hi, ui_in_sync2[3:0]} : uio_sync2;

	// =========================================================================
	// Program Loader
	// =========================================================================
	loader #(.ADDR_W(ADDR_W)) u_loader (
		.clk           (clk),
		.rst_n         (rst_n),
		.halt          (halt),
		.halt_rise     (halt_rise),
		.load          (load),
		.load_rise     (load_rise),
		.load_fall     (load_fall),
		.strobe_edge   (ld_strobe_edge),
		.data_in       (ld_data),
		.instr         (config_mode ? {8'h00, cfg_rdata} : instr_ld),   // readback: config or memory
		.load_we       (load_we),
		.load_waddr    (load_waddr),
		.load_wdata    (load_wdata),
		.load_raddr    (load_raddr),
		.readback_byte (readback_byte)
	);
	// =========================================================================
	// Configuration Registers
	// =========================================================================
	config_regs #(.NUM_CORES(NUM_CORES)) u_config (
		.clk      (clk),
		.rst_n    (rst_n),
		.we       (cfg_we),
		.addr     (load_waddr),         // register number (ADDR_W = 8)
		.wdata    (load_wdata[7:0]),    // value = low byte of the word
		.enabled  (enabled),
		.owners   (cfg_owners),
		.owner_we (cfg_owner_we),
		.rdata    (cfg_rdata),
		.wmask    (cfg_wmask),
		.prio1    (cfg_prio1),
		.fault_set(fault_set),
		.coll_set ({NUM_CORES{mem_collide}}),   // a double write involves both ports
		.mflags   (mflags)
	);
	// =========================================================================
	// Debug View Mux: core `ui[3]` (debug core select, while running)
	// =========================================================================
	wire       dbg_c     = (NUM_CORES == 2) ? ui_in_sync2[3] : 1'b0;
	wire       dbg_stall = core_delay_stall[dbg_c] || core_wait_stall[dbg_c] || core_busy[dbg_c]
	                    || core_recv_stall[dbg_c] || core_send_stall[dbg_c];
	// Status view pages, picked by ui[2:0] (the register number is unused in this view):
	//   page 0: delay, wait, serial busy, return-stack depth, stalled on RECV, stalled on SEND
	//   page 1: [7] protection fault, [6] write collision (sticky, step 8), [5] code page of the PC shown, [4] data page,
	//           [3:2] messages waiting from the other core, [1:0] messages in my queue to it
	//   pages 2-7: 0
	reg  [7:0] core_status_view;
	always @(*) begin
		case (dbg_reg)
			3'd0:    core_status_view = {core_delay_stall[dbg_c], core_wait_stall[dbg_c], core_busy[dbg_c],
			                             core_stack_depth[dbg_c], core_recv_stall[dbg_c], core_send_stall[dbg_c]};
			3'd1:    core_status_view = {mflags[2*dbg_c], mflags[2*dbg_c + 1], core_page_e[dbg_c], core_dpage[dbg_c],
			                             mb_in_cnt[dbg_c*2 +: 2], mb_out_cnt[dbg_c*2 +: 2]};
			default: core_status_view = 8'h00;
		endcase
	end
	wire [7:0] dbg_pc_view;
	generate
		if (ADDR_W >= 8) begin : gen_dbg_pc_8bit
			assign dbg_pc_view = core_pc_e[dbg_c][7:0];
		end else begin : gen_dbg_pc_7bit
			assign dbg_pc_view = {dbg_stall, core_pc_e[dbg_c][6:0]};
		end
	endgenerate
	reg [7:0] dbg_view;
	always @(*) begin
		case (dbg_sel)
			2'b00:   dbg_view = dbg_pc_view;
			2'b01:   dbg_view = core_dbg_reg_data[dbg_c];
			2'b10:   dbg_view = uio_sync2;
			default: dbg_view = core_status_view;
		endcase
	end
	// =========================================================================
	// Output Pin Registers
	// =========================================================================
	reg [7:0] uo_out_r;
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) uo_out_r <= 8'd0;
		else        uo_out_r <= halt ? readback_byte : dbg_view;
	end
	assign uo_out = uo_out_r;
	// Pins owned by a halted core (including a disabled one, or every core before the first
	// HALT pulse) are released, so the host can drive them; the running core's pins keep working.
	wire [7:0] halted_pins;
	generate
		if (NUM_CORES == 2) begin : gen_hp_dual
			assign halted_pins = (~pin_owner & {8{halt_c[0]}}) | (pin_owner & {8{halt_c[1]}});
		end else begin : gen_hp_single
			assign halted_pins = {8{halt_c[0]}} | pin_owner;   // pins owned by the absent core 1 stay released
		end
	endgenerate
	reg [7:0] uio_out_r, uio_oe_r;
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			uio_out_r <= 8'd0;
			uio_oe_r  <= 8'd0;
		end else begin
			uio_out_r <= pin_out;
			uio_oe_r  <= pin_oe & ~halted_pins;   // a halted core's pins are released
		end
	end
	assign uio_out = uio_out_r;
	assign uio_oe  = uio_oe_r;
	// List all unused inputs to prevent warnings
	wire _unused = &{ena, strobe, 1'b0};
endmodule