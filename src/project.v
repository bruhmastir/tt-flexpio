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
	localparam ADDR_W    = 8;
	localparam NUM_CORES = 1; // Set to 1 or 2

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

	wire resume      =  ui_in_sync2[5];

	wire load        =  ui_in_sync2[4];
	wire load_rise   =  ui_in_sync2[4] & ~ui_in_prev[4];
	wire load_fall   = ~ui_in_sync2[4] &  ui_in_prev[4];

	wire [1:0] dbg_sel = ui_in_sync2[4:3];
	wire [2:0] dbg_reg = ui_in_sync2[2:0];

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

	// Dedicated HALT replica flop for imem_raddr mux (reduces fanout/buffer chain)
	wire halt_next = ui_in_sync1[7] || (!started && !halt_fall);
	(* keep = "true" *) reg halt_imem_q;

	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			halt_imem_q <= 1'b1;
		end else begin
			halt_imem_q <= halt_next;
		end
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
	wire [ADDR_W-1:0] imem_waddr;
	wire [15:0]       imem_wdata;
	wire              imem_we;
	wire [ADDR_W-1:0] imem_raddr;
	wire              imem_ren;
	wire [15:0]       instr;

	// Pin Driver
	wire [7:0]        pin_out;
	wire [7:0]        pin_oe;

	// =========================================================================
	// Per-Core Interconnect Arrays (0 to NUM_CORES-1)
	// =========================================================================
	wire [ADDR_W-1:0] core_pc_f         [0:NUM_CORES-1];
	wire [ADDR_W-1:0] core_pc_e         [0:NUM_CORES-1];
	wire              core_imem_ren     [0:NUM_CORES-1];
	wire              core_imem_we      [0:NUM_CORES-1];
	wire [ADDR_W-1:0] core_imem_waddr   [0:NUM_CORES-1];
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

	// =========================================================================
	// Core Instantiation(s)
	// =========================================================================
	genvar i;
	generate
		for (i = 0; i < NUM_CORES; i = i + 1) begin : gen_cores
			// Core 0 starts at 0; Core 1 starts halfway through IMEM (e.g., 128 for ADDR_W=8)
			localparam [ADDR_W-1:0] CORE_START = (i == 0) ? {ADDR_W{1'b0}} : ({{(ADDR_W-1){1'b0}}, 1'b1} << (ADDR_W - 1));

			pio_core #(
				.ADDR_W     (ADDR_W),
				.START_ADDR (CORE_START)
			) u_core (
				.clk          (clk),
				.rst_n        (rst_n),
				.halt         (halt),
				.halt_fall    (halt_fall),
				.resume       (resume),
				.instr        (instr),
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
				.pc_e         (core_pc_e[i]),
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
	// IMEM Arbitration (Loader vs. Core(s))
	// =========================================================================
	// When halted, the loader owns IMEM read/write ports.
	// TODO: If NUM_CORES == 2, update imem to dual-read or time-multiplex core_pc_f[0]/[1].
	assign imem_raddr = halt_imem_q ? load_raddr : core_pc_f[0];
	assign imem_ren   = halt        ? 1'b1       : core_imem_ren[0];

	generate
		if (NUM_CORES == 2) begin : gen_imem_wr_dual
			// Priority to Core 0 on simultaneous self-modifying writes when running
			assign imem_we    = halt ? load_we    : (core_imem_we[0] | core_imem_we[1]);
			assign imem_waddr = halt ? load_waddr : (core_imem_we[0] ? core_imem_waddr[0] : core_imem_waddr[1]);
			assign imem_wdata = halt ? load_wdata : (core_imem_we[0] ? core_imem_wdata[0] : core_imem_wdata[1]);
		end else begin : gen_imem_wr_single
			assign imem_we    = halt ? load_we    : core_imem_we[0];
			assign imem_waddr = halt ? load_waddr : core_imem_waddr[0];
			assign imem_wdata = halt ? load_wdata : core_imem_wdata[0];
		end
	endgenerate

	imem #(
		.ADDR_W(ADDR_W)
	) u_instr_mem (
		.clk   (clk),
		.waddr (imem_waddr),
		.wdata (imem_wdata),
		.we    (imem_we),
		.raddr (imem_raddr),
		.ren   (imem_ren),
		.instr (instr)
	);

	// =========================================================================
	// Pin Driver & Dual-Core Ownership Wiring
	// =========================================================================
	wire       drv_set_owner;
	wire [7:0] drv_owner_mask;
	wire [7:0] drv_owner_vals;

	wire       drv_update1;
	wire [7:0] drv_mask1;
	wire [7:0] drv_value1;
	wire [1:0] drv_mode1;
	wire [7:0] drv_alt_sel1;
	wire [7:0] drv_alt_out1;
	wire [7:0] drv_alt_oe1;

	generate
		if (NUM_CORES == 2) begin : gen_pin_dual
			assign drv_set_owner  = !halt && (core_set_owner[0] || core_set_owner[1]);
			assign drv_owner_mask = core_set_owner[0] ? core_owner_mask[0] : core_owner_mask[1];
			assign drv_owner_vals = core_set_owner[0] ? core_owner_vals[0] : core_owner_vals[1];

			assign drv_update1    = core_pin_update[1] && !halt;
			assign drv_mask1      = core_pin_mask[1];
			assign drv_value1     = core_pin_value[1];
			assign drv_mode1      = core_pin_mode[1];
			assign drv_alt_sel1   = core_alt_sel[1];
			assign drv_alt_out1   = core_alt_out[1];
			assign drv_alt_oe1    = core_alt_oe[1];
		end else begin : gen_pin_single
			assign drv_set_owner  = core_set_owner[0] && !halt;
			assign drv_owner_mask = core_owner_mask[0];
			assign drv_owner_vals = core_owner_vals[0];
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
		.set_owner (drv_set_owner),
		.Rmask     (drv_owner_mask),
		.Rowner    (drv_owner_vals),
		.update0   (core_pin_update[0] && !halt),
		.mask0     (core_pin_mask[0]),
		.value0    (core_pin_value[0]),
		.mode0     (core_pin_mode[0]),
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
		.pin_out   (pin_out),
		.pin_oe    (pin_oe)
	);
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
		.strobe_edge   (strobe_edge),
		.data_in       (uio_sync2),
		.instr         (instr),
		.load_we       (load_we),
		.load_waddr    (load_waddr),
		.load_wdata    (load_wdata),
		.load_raddr    (load_raddr),
		.readback_byte (readback_byte)
	);
	// =========================================================================
	// Debug View Mux (Currently observing Core 0)
	// =========================================================================
	wire       dbg_stall = core_delay_stall[0] || core_wait_stall[0] || core_busy[0];
	wire [7:0] core_status_view = {
		core_delay_stall[0],
		core_wait_stall[0],
		core_busy[0],
		core_stack_depth[0],
		2'b00
	};
	wire [7:0] dbg_pc_view;
	generate
		if (ADDR_W >= 8) begin : gen_dbg_pc_8bit
			assign dbg_pc_view = core_pc_e[0][7:0];
		end else begin : gen_dbg_pc_7bit
			assign dbg_pc_view = {dbg_stall, core_pc_e[0][6:0]};
		end
	endgenerate
	reg [7:0] dbg_view;
	always @(*) begin
		case (dbg_sel)
			2'b00:   dbg_view = dbg_pc_view;
			2'b01:   dbg_view = core_dbg_reg_data[0];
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
	reg [7:0] uio_out_r, uio_oe_r;
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			uio_out_r <= 8'd0;
			uio_oe_r  <= 8'd0;
		end else begin
			uio_out_r <= pin_out;
			uio_oe_r  <= halt ? 8'd0 : pin_oe;
		end
	end
	assign uio_out = uio_out_r;
	assign uio_oe  = uio_oe_r;
	// List all unused inputs to prevent warnings
	wire _unused = &{ena, strobe, 1'b0};
endmodule