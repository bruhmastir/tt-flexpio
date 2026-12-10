/*
 * FlexPIO v3: a dual-core programmable protocol engine with an SPI host port.
 * Spec: docs/design-notes.md, "v3: 32-bit ISA, host port, separate data memory".
 * SPDX-License-Identifier: Apache-2.0
 */
// Pins:
//   ui[7] CS_N, ui[6] SCK, ui[5] SDI: SPI host port (host.v)
//   uo[7] SDO while CS_N = 0, the IRQ output (config 0x09) while CS_N = 1
//   ui[4:0], uo[6:0], uio[7:0]: the cores' pins (pins.v): groups ui / uo / uio
// Every input passes through a 2-flop synchroniser; uo and uio are registered at the pads.
`default_nettype none

module tt_um_bruhmastir_flexpio #(
	parameter DM_AW = 11   // data memory: 10 = 1 KB (2P_512x16), 11 = 2 KB (2P_1024x16)
) (
	input  wire [7:0] ui_in,
	output wire [7:0] uo_out,
	input  wire [7:0] uio_in,
	output wire [7:0] uio_out,
	output wire [7:0] uio_oe,
	input  wire       ena,
	input  wire       clk,
	input  wire       rst_n
);
	localparam NUM_CORES = 2;

	// ---- input synchronisers ----
	reg [7:0] ui_s1, ui_s2, uio_s1, uio_s2;
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			ui_s1 <= 8'h80; ui_s2 <= 8'h80;      // CS_N idles high
			uio_s1 <= 8'h00; uio_s2 <= 8'h00;
		end else begin
			ui_s1 <= ui_in;  ui_s2 <= ui_s1;
			uio_s1 <= uio_in; uio_s2 <= uio_s1;
		end
	end

	// ---- wires between the blocks (per core c: [c*W +: W]) ----
	wire [1:0]  halted, restart, step;
	wire [17:0] fetch_addr;
	wire [63:0] instr;
	wire [1:0]  cs_we;
	wire [5:0]  cs_core;
	wire [17:0] cs_addr;
	wire [63:0] cs_data;
	wire [1:0]  dm_rd, dm_wr, dm_word;
	wire [21:0] dm_addr;
	wire [31:0] dm_wdata, dm_rdata;
	wire [1:0]  out_we, ss_we, own_we, own_free;
	wire [3:0]  out_g, out_mode, ss_val, own_g;
	wire [15:0] out_val, out_mask, own_mask, own_held;
	wire [31:0] alt_sel, alt_out;
	wire [1:0]  mb_send, mb_recv, mb_send_stall, mb_recv_stall, mb_recv_wr;
	wire [5:0]  mb_sel;
	wire [31:0] mb_send_data, mb_recv_data;
	wire [15:0] mb_in_map, mb_out_map;
	wire [3:0]  dbg_reg;
	wire [31:0] dbg_data;
	wire [17:0] pc_e;
	wire [15:0] status0;
	wire [5:0]  stack_depth;
	wire [9:0]  ss_base;
	wire [6:0]  uo_level;
	wire [23:0] pins_in = {ui_s2, 1'b0, uo_level, uio_s2};   // uo[7] (SDO) reads as 0

	// Host FIFOs per core: host-to-core (h2c) and core-to-host (c2h), 8 bytes each (fifo8.v)
	wire [1:0]  c2h_wr, h2c_rd, irq_set, h2c_empty, c2h_full, h2c_full, c2h_empty, h_h2c_wr, h_c2h_rd;
	wire [15:0] c2h_data, h2c_head, c2h_head;
	wire [7:0]  h2c_level, c2h_level, h_h2c_wdata;
	wire        irq;
	genvar c;
	generate for (c = 0; c < NUM_CORES; c = c + 1) begin : g_core
		core #(.CORE_ID(c)) u_core (
			.clk(clk), .rst_n(rst_n), .halted(halted[c]), .restart(restart[c]), .step(step[c]),
			.fetch_addr(fetch_addr[c*9 +: 9]), .instr(instr[c*32 +: 32]),
			.cs_we(cs_we[c]), .cs_core(cs_core[c*3 +: 3]), .cs_addr(cs_addr[c*9 +: 9]), .cs_data(cs_data[c*32 +: 32]),
			.dm_rd(dm_rd[c]), .dm_wr(dm_wr[c]), .dm_addr(dm_addr[c*11 +: 11]), .dm_word(dm_word[c]),
			.dm_wdata(dm_wdata[c*16 +: 16]), .dm_rdata(dm_rdata[c*16 +: 16]),
			.pins_in(pins_in),
			.out_we(out_we[c]), .out_g(out_g[c*2 +: 2]), .out_val(out_val[c*8 +: 8]), .out_mask(out_mask[c*8 +: 8]),
			.out_mode(out_mode[c*2 +: 2]), .ss_we(ss_we[c]), .ss_val(ss_val[c*2 +: 2]),
			.own_we(own_we[c]), .own_g(own_g[c*2 +: 2]), .own_mask(own_mask[c*8 +: 8]), .own_free(own_free[c]),
			.own_held(own_held[c*8 +: 8]), .alt_sel(alt_sel[c*16 +: 16]), .alt_out(alt_out[c*16 +: 16]),
			.mbox_send_req(mb_send[c]), .mbox_recv_req(mb_recv[c]), .mbox_core_sel(mb_sel[c*3 +: 3]),
			.mbox_send_data(mb_send_data[c*16 +: 16]), .mbox_send_stall(mb_send_stall[c]),
			.mbox_recv_stall(mb_recv_stall[c]), .mbox_recv_wr(mb_recv_wr[c]), .mbox_recv_data(mb_recv_data[c*16 +: 16]),
			.h2c_head(h2c_head[c*8 +: 8]), .h2c_empty(h2c_empty[c]), .h2c_level(h2c_level[c*4 +: 4]),
			.c2h_full(c2h_full[c]), .c2h_level(c2h_level[c*4 +: 4]), .c2h_wr(c2h_wr[c]),
			.c2h_data(c2h_data[c*8 +: 8]), .h2c_rd(h2c_rd[c]), .irq_set(irq_set[c]),
			.crc_poly(crc_poly), .crc_init(crc_init),
			.mbox_in_map(mb_in_map[c*8 +: 8]), .mbox_out_map(mb_out_map[c*8 +: 8]),
			.dbg_reg(dbg_reg), .dbg_reg_data(dbg_data[c*16 +: 16]), .pc_e(pc_e[c*9 +: 9]),
			.status0(status0[c*8 +: 8]), .stack_depth(stack_depth[c*3 +: 3])
		);
`ifdef FLEXPIO_NO_FIFO
		// measurement build: no host FIFOs (PULL waits forever, PUSH too; POP returns 0)
		assign h2c_head[c*8 +: 8] = 8'd0; assign h2c_empty[c] = 1'b1; assign h2c_full[c] = 1'b1;
		assign h2c_level[c*4 +: 4] = 4'd0; assign c2h_head[c*8 +: 8] = 8'd0; assign c2h_empty[c] = 1'b1;
		assign c2h_full[c] = 1'b1; assign c2h_level[c*4 +: 4] = 4'd0;
`else
		fifo8 u_h2c (.clk(clk), .rst_n(rst_n), .clear(restart[c]), .wr(h_h2c_wr[c]), .wdata(h_h2c_wdata),
			.rd(h2c_rd[c]), .head(h2c_head[c*8 +: 8]), .empty(h2c_empty[c]), .full(h2c_full[c]),
			.level(h2c_level[c*4 +: 4]));
		fifo8 u_c2h (.clk(clk), .rst_n(rst_n), .clear(restart[c]), .wr(c2h_wr[c]), .wdata(c2h_data[c*8 +: 8]),
			.rd(h_c2h_rd[c]), .head(c2h_head[c*8 +: 8]), .empty(c2h_empty[c]), .full(c2h_full[c]),
			.level(c2h_level[c*4 +: 4]));
`endif
	end endgenerate
`ifdef FLEXPIO_NO_FIFO
	wire _unused_fifo = &{h_h2c_wr, h_h2c_wdata, h2c_rd, c2h_wr, c2h_data, h_c2h_rd, c2h_empty, 1'b0};
`endif

	// ---- instruction memories (explicit instances: flat macro names u_imem0.u_sram, u_imem1.u_sram) ----
	wire        h_im_wr, h_im_core;
	wire [8:0]  h_im_addr;
	wire [31:0] h_im_data;
	wire [1:0]  im_ack, im_coll0, im_coll1, im_rd_ack;
	wire        h_im_rd, h_im_rcore;
	wire [8:0]  h_im_raddr;
	wire [63:0] im_rdata;
	imem #(.ID(3'd0)) u_imem0 (
		.clk(clk), .rst_n(rst_n), .fetch_addr(fetch_addr[8:0]), .fetch_data(instr[31:0]),
		.cs_we(cs_we), .cs_core(cs_core), .cs_addr(cs_addr), .cs_data(cs_data), .collision(im_coll0),
		.host_wr(h_im_wr && !h_im_core), .host_addr(h_im_addr), .host_data(h_im_data), .host_ack(im_ack[0]),
		.host_rd(h_im_rd && !h_im_rcore), .host_raddr(h_im_raddr), .host_rd_ack(im_rd_ack[0]), .rd_data(im_rdata[31:0])
	);
	imem #(.ID(3'd1)) u_imem1 (
		.clk(clk), .rst_n(rst_n), .fetch_addr(fetch_addr[17:9]), .fetch_data(instr[63:32]),
		.cs_we(cs_we), .cs_core(cs_core), .cs_addr(cs_addr), .cs_data(cs_data), .collision(im_coll1),
		.host_wr(h_im_wr && h_im_core), .host_addr(h_im_addr), .host_data(h_im_data), .host_ack(im_ack[1]),
		.host_rd(h_im_rd && h_im_rcore), .host_raddr(h_im_raddr), .host_rd_ack(im_rd_ack[1]), .rd_data(im_rdata[63:32])
	);

	// ---- shared data memory (flat macro name u_dmem.u_sram) ----
	wire        h_dm_rd, h_dm_wr, h_dm_ack;
	wire [10:0] h_dm_addr;
	wire [7:0]  h_dm_wdata, h_dm_rdata;
	wire [1:0]  dm_coll, wp_fault;
	wire [7:0]  wprot;
	dmem #(.AW(DM_AW)) u_dmem (
		.clk(clk), .rst_n(rst_n), .rd(dm_rd), .wr_req(dm_wr), .addr(dm_addr), .word(dm_word),
		.wdata(dm_wdata), .rdata(dm_rdata), .collision(dm_coll), .wprot(wprot), .wp_fault(wp_fault),
		.host_rd(h_dm_rd), .host_wr(h_dm_wr), .host_addr(h_dm_addr), .host_wdata(h_dm_wdata),
		.host_ack(h_dm_ack), .host_rdata(h_dm_rdata)
	);

	// ---- mailbox ----
	mailbox #(.NUM_CORES(NUM_CORES), .MBOX_DEPTH(2), .W(16)) u_mbox (
		.clk(clk), .rst_n(rst_n), .clear(restart), .send_req(mb_send), .recv_req(mb_recv),
		.core_sel(mb_sel), .send_data(mb_send_data), .send_stall(mb_send_stall), .recv_stall(mb_recv_stall),
		.recv_wr(mb_recv_wr), .recv_data(mb_recv_data), .mbox_in(mb_in_map), .mbox_out(mb_out_map),
		.in_cnt(), .out_cnt()
	);

	// ---- pins ----
	wire        p_cfg_we;
	wire [1:0]  p_cfg_reg;
	wire [7:0]  p_cfg_data, uio_owner, uio_free;
	wire [6:0]  uo_owner, uo_free, uo_core;
	wire [7:0]  uio_core, uio_core_oe;
	wire [1:0]  pin_fault;
	pins u_pins (
		.clk(clk), .rst_n(rst_n), .halted(halted),
		.out_we(out_we), .out_g(out_g), .out_val(out_val), .out_mask(out_mask), .out_mode(out_mode),
		.ss_we(ss_we), .ss_val(ss_val), .ss_base(ss_base),
		.own_we(own_we), .own_g(own_g), .own_mask(own_mask), .own_free(own_free), .own_held(own_held),
		.alt_sel(alt_sel), .alt_out(alt_out), .fault(pin_fault),
		.cfg_we(p_cfg_we), .cfg_reg(p_cfg_reg), .cfg_data(p_cfg_data),
		.uio_owner_q(uio_owner), .uio_free_q(uio_free), .uo_owner_q(uo_owner), .uo_free_q(uo_free),
		.uio_out(uio_core), .uio_oe(uio_core_oe), .uo_out(uo_core), .uo_level(uo_level)
	);

	// ---- host port ----
	wire sdo;
	wire [7:0] dbg_cfg;
	wire [31:0] crc_poly, crc_init;
	host #(.REV(8'd1)) u_host (
		.clk(clk), .rst_n(rst_n), .cs_n(ui_s2[7]), .sck(ui_s2[6]), .sdi(ui_s2[5]), .sdo(sdo),
		.halted(halted), .restart(restart), .dbg_reg(dbg_reg), .dbg_data(dbg_data), .pc_e(pc_e),
		.status0(status0), .stack_depth(stack_depth), .mbox_in_map(mb_in_map), .mbox_out_map(mb_out_map),
		.pins_now(pins_in),
		.im_wr(h_im_wr), .im_core(h_im_core), .im_addr(h_im_addr), .im_data(h_im_data), .im_ack(im_ack),
		.im_rd(h_im_rd), .im_rcore(h_im_rcore), .im_raddr(h_im_raddr), .im_rd_ack(im_rd_ack), .im_rdata(im_rdata), .step(step),
		.dm_rd(h_dm_rd), .dm_wr(h_dm_wr), .dm_addr(h_dm_addr), .dm_wdata(h_dm_wdata), .dm_ack(h_dm_ack),
		.dm_rdata(h_dm_rdata),
		.pins_cfg_we(p_cfg_we), .pins_cfg_reg(p_cfg_reg), .pins_cfg_data(p_cfg_data),
		.uio_owner(uio_owner), .uio_free(uio_free), .uo_owner(uo_owner), .uo_free(uo_free),
		.h2c_wr(h_h2c_wr), .h2c_wdata(h_h2c_wdata), .h2c_full(h2c_full), .c2h_rd(h_c2h_rd),
		.c2h_head(c2h_head), .c2h_level(c2h_level), .irq_set(irq_set), .irq(irq),
		.ss_base(ss_base), .dbg_cfg(dbg_cfg), .crc_poly(crc_poly), .crc_init(crc_init), .wprot(wprot), .ev_wp_fault(wp_fault), .ev_collision(dm_coll | im_coll0 | im_coll1), .ev_pin_fault(pin_fault)
	);

	// ---- DBG live view (config 0x08): uo[6:0] shows one core's state instead of its pins ----
	// [7] core, [1:0] view: 0 off, 1 PC[6:0], 2 {PC[8:7], stack depth (3), halted, stalled},
	// 3 status0[6:0] (stalled, LOAD 2nd cycle, DELAY, WAIT, serial busy, send stall, recv stall).
	// The view is registered before the pad flops, so it adds no path through the cores' late
	// stall logic (it shows the state one clock late).
	reg [6:0] dbg_view;
	wire       dv_c = dbg_cfg[7];
	wire [8:0] dv_pc = dv_c ? pc_e[17:9] : pc_e[8:0];
	wire [7:0] dv_st = dv_c ? status0[15:8] : status0[7:0];
	wire [2:0] dv_sd = dv_c ? stack_depth[5:3] : stack_depth[2:0];
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) dbg_view <= 7'd0;
		else case (dbg_cfg[1:0])
			2'd1:    dbg_view <= dv_pc[6:0];
			2'd2:    dbg_view <= {dv_pc[8:7], dv_sd, dv_st[7], dv_st[6]};
			default: dbg_view <= dv_st[6:0];
		endcase
	end
	wire dbg_on = dbg_cfg[1:0] != 2'd0;

	// ---- pads (registered) ----
	reg [7:0] uo_r, uio_r, uio_oe_r;
	always @(posedge clk or negedge rst_n) begin
		if (!rst_n) begin
			uo_r <= 8'h00; uio_r <= 8'h00; uio_oe_r <= 8'h00;
		end else begin
			uo_r     <= {ui_s2[7] ? irq : sdo, dbg_on ? dbg_view : uo_core};
			uio_r    <= uio_core;
			uio_oe_r <= uio_core_oe;
		end
	end
	assign uo_out  = uo_r;
	assign uio_out = uio_r;
	assign uio_oe  = uio_oe_r;

	wire _unused = &{ena, ui_s2[4:0], 1'b0};
endmodule
