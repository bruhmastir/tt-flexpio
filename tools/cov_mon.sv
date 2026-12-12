// Functional coverage monitor for the RTL cocotb suite (tools/coverage.py). Not part of the design:
// compiled as a second top-level module next to tb, it watches signals by hierarchical name at each
// rising clock and counts how often each coverage point happened. At the end of the simulation it
// writes one line per point, "name count", to cov_counts.txt (appending, so a run of several test
// modules adds up).
`default_nettype none
`timescale 1ns / 1ps

module cov_mon;
	wire clk = tb.clk;
	integer fd;
	initial fd = $fopen("cov_counts.txt", "a");

	// one counter per point; the final block of each point writes its line
`define COV(name, cond) \
	integer cnt_``name = 0; \
	always @(posedge clk) if (tb.rst_n && (cond)) cnt_``name = cnt_``name + 1; \
	final begin $fdisplay(fd, "%s %0d", `"name`", cnt_``name); $fflush(fd); end

	// ---------------- instructions completed, per core, per opcode (LOAD: its first cycle, finish_ld1,
	// since a LOAD never raises finish); ALU ops; branch conditions
	integer op_cnt [0:1][0:63];
	integer alu_cnt [0:1][0:15];
	integer cond_cnt [0:1][0:3];
	integer bits_cnt [0:1][0:15];
	integer i, j;
	initial for (i = 0; i < 2; i = i + 1) begin
		for (j = 0; j < 64; j = j + 1) op_cnt[i][j] = 0;
		for (j = 0; j < 16; j = j + 1) begin alu_cnt[i][j] = 0; bits_cnt[i][j] = 0; end
		for (j = 0; j < 4; j = j + 1) cond_cnt[i][j] = 0;
	end
`define CORE_OPS(c) \
	always @(posedge clk) if (tb.rst_n && (tb.flexpio.g_core[c].u_core.finish || tb.flexpio.g_core[c].u_core.finish_ld1)) begin : ops_``c \
		reg [31:0] ir; ir = tb.flexpio.g_core[c].u_core.ir; \
		op_cnt[c][ir[31:26]] = op_cnt[c][ir[31:26]] + 1; \
		if (ir[31:26] == 6'b100010 || ir[31:26] == 6'b100011) alu_cnt[c][ir[3:0]] = alu_cnt[c][ir[3:0]] + 1; \
		if (ir[31:26] == 6'b110100 || ir[31:26] == 6'b110101 || ir[31:26] == 6'b111000) \
			cond_cnt[c][ir[22:21]] = cond_cnt[c][ir[22:21]] + 1; \
		if (ir[31:26] == 6'b000110 || ir[31:26] == 6'b000111) bits_cnt[c][ir[8:5]] = bits_cnt[c][ir[8:5]] + 1; \
	end
	`CORE_OPS(0)
	`CORE_OPS(1)
	final begin
		for (i = 0; i < 2; i = i + 1) begin
			for (j = 0; j < 64; j = j + 1) $fdisplay(fd, "op.%0d.%0d %0d", i, j, op_cnt[i][j]);
			for (j = 0; j < 16; j = j + 1) $fdisplay(fd, "alu.%0d.%0d %0d", i, j, alu_cnt[i][j]);
			for (j = 0; j < 4; j = j + 1)  $fdisplay(fd, "cond.%0d.%0d %0d", i, j, cond_cnt[i][j]);
			for (j = 0; j < 16; j = j + 1) $fdisplay(fd, "serbits.%0d.%0d %0d", i, j, bits_cnt[i][j]);
		end
		$fflush(fd);
	end

	// ---------------- per-core helper points
`define S(c) tb.flexpio.g_core[c].u_core.u_serial
`define C(c) tb.flexpio.g_core[c].u_core.u_crc
`define CORE_POINTS(c) \
	/* serial transfers: direction x flags */ \
	`COV(c``_ser_out_lsb,     `S(c).take_now && `S(c).is_out_s && !`S(c).flags[0]) \
	`COV(c``_ser_out_msb,     `S(c).take_now && `S(c).is_out_s &&  `S(c).flags[0]) \
	`COV(c``_ser_in_lsb,      `S(c).take_now && `S(c).is_in_s  && !`S(c).flags[0]) \
	`COV(c``_ser_in_msb,      `S(c).take_now && `S(c).is_in_s  &&  `S(c).flags[0]) \
	`COV(c``_ser_clk_mode0,   `S(c).take_now && `S(c).flags[1] && `S(c).flags[3:2] == 2'b00) \
	`COV(c``_ser_clk_mode1,   `S(c).take_now && `S(c).flags[1] && `S(c).flags[3:2] == 2'b10) \
	`COV(c``_ser_clk_mode2,   `S(c).take_now && `S(c).flags[1] && `S(c).flags[3:2] == 2'b01) \
	`COV(c``_ser_clk_mode3,   `S(c).take_now && `S(c).flags[1] && `S(c).flags[3:2] == 2'b11) \
	`COV(c``_ser_rate_1,      `S(c).take_now && `S(c).rate_m1 == 16'd0) \
	`COV(c``_ser_rate_2,      `S(c).take_now && `S(c).rate_m1 == 16'd1) \
	/* line coding: transfers under each code */ \
	`COV(c``_code_plain_out,  `S(c).take_now && `S(c).is_out_s && `S(c).code == 2'd0) \
	`COV(c``_code_nrzi_out,   `S(c).take_now && `S(c).is_out_s && `S(c).code == 2'd1) \
	`COV(c``_code_stuff_out,  `S(c).take_now && `S(c).is_out_s && `S(c).code == 2'd2) \
	`COV(c``_code_manch_out,  `S(c).take_now && `S(c).is_out_s && `S(c).code == 2'd3) \
	`COV(c``_code_plain_in,   `S(c).take_now && `S(c).is_in_s  && `S(c).code == 2'd0) \
	`COV(c``_code_nrzi_in,    `S(c).take_now && `S(c).is_in_s  && `S(c).code == 2'd1) \
	`COV(c``_code_stuff_in,   `S(c).take_now && `S(c).is_in_s  && `S(c).code == 2'd2) \
	`COV(c``_code_manch_in,   `S(c).take_now && `S(c).is_in_s  && `S(c).code == 2'd3) \
	`COV(c``_stuff_bit_sent,  `S(c).active && `S(c).c_out && `S(c).stuff_due && `S(c).at_end) \
	`COV(c``_stuff_bit_dropped, `S(c).active && `S(c).c_in && `S(c).at_mid && `S(c).rx_stuff) \
	`COV(c``_stuff_at_last_bit, `S(c).active && `S(c).c_out && `S(c).at_end && `S(c).tx_stuff_next && `S(c).bits_left == 5'd1) \
	`COV(c``_diff_out,        `S(c).active && `S(c).c_out && `S(c).mode[2] && !`S(c).clk_en) \
	`COV(c``_se0_sent,        `S(c).active && `S(c).se0_tx && `S(c).at_end) \
	`COV(c``_se0_ends_in,     `S(c).se0_now) \
	`COV(c``_linecode_change, `S(c).run && `S(c).is_mode && `S(c).mode_val[1:0] != `S(c).code) \
	/* chaining and resync */ \
	`COV(c``_chain_take_now,  `S(c).take_now && `S(c).chain_out) \
	`COV(c``_chain_take_hold, `S(c).take_hold) \
	`COV(c``_chain_backtoback, `S(c).active && `S(c).at_end && `S(c).last_bit && `S(c).h_valid) \
	`COV(c``_chain_hold_full_stall, `S(c).run && `S(c).chain_out && `S(c).h_valid) \
	`COV(c``_chain_in_s_waits, `S(c).run && `S(c).is_in_s && `S(c).h_valid) \
	`COV(c``_resync_early,    `S(c).rs_edge && `S(c).period_cnt != 16'd0 && `S(c).period_cnt <= `S(c).mid) \
	`COV(c``_resync_late,     `S(c).rs_edge && `S(c).period_cnt > `S(c).mid) \
	/* CRC unit */ \
	`COV(c``_crc_msb,         `C(c).start && !`C(c).lsb) \
	`COV(c``_crc_lsb,         `C(c).start &&  `C(c).lsb) \
	`COV(c``_crc_n16,         `C(c).start && `C(c).n == 4'd0) \
	`COV(c``_crc_n8,          `C(c).start && `C(c).n == 4'd8) \
	`COV(c``_crc_n_other,     `C(c).start && `C(c).n != 4'd0 && `C(c).n != 4'd8) \
	`COV(c``_crc_cfg_poly,    `C(c).cfg_we && !`C(c).cfg_init) \
	`COV(c``_crc_cfg_init,    `C(c).cfg_we &&  `C(c).cfg_init) \
	`COV(c``_crc_clr,         `C(c).clr) \
	`COV(c``_crc_feed_msb,    `C(c).feed && !`C(c).busy && !`C(c).feed_lsb) \
	`COV(c``_crc_feed_lsb,    `C(c).feed && !`C(c).busy &&  `C(c).feed_lsb) \
	`COV(c``_crc_wait_busy,   tb.flexpio.g_core[c].u_core.exec && `C(c).busy && \
	                          (tb.flexpio.g_core[c].u_core.o_crc || tb.flexpio.g_core[c].u_core.o_crcrd)) \
	/* host FIFOs */ \
	`COV(c``_h2c_full,        tb.flexpio.g_core[c].u_h2c.full) \
	`COV(c``_h2c_write_full,  tb.flexpio.g_core[c].u_h2c.wr && tb.flexpio.g_core[c].u_h2c.full) \
	`COV(c``_h2c_rw_same,     tb.flexpio.g_core[c].u_h2c.do_wr && tb.flexpio.g_core[c].u_h2c.do_rd) \
	`COV(c``_h2c_wrap,        tb.flexpio.g_core[c].u_h2c.do_wr && tb.flexpio.g_core[c].u_h2c.wp == 3'd7) \
	`COV(c``_h2c_pull_empty_wait, tb.flexpio.g_core[c].u_core.exec && tb.flexpio.g_core[c].u_core.o_pull && tb.flexpio.g_core[c].u_h2c.empty) \
	`COV(c``_c2h_full,        tb.flexpio.g_core[c].u_c2h.full) \
	`COV(c``_c2h_push_full_wait, tb.flexpio.g_core[c].u_core.exec && tb.flexpio.g_core[c].u_core.o_push && tb.flexpio.g_core[c].u_c2h.full) \
	`COV(c``_c2h_rw_same,     tb.flexpio.g_core[c].u_c2h.do_wr && tb.flexpio.g_core[c].u_c2h.do_rd) \
	`COV(c``_c2h_pop_empty,   tb.flexpio.g_core[c].u_c2h.rd && tb.flexpio.g_core[c].u_c2h.empty) \
	`COV(c``_fifo_clear_nonempty, tb.flexpio.g_core[c].u_h2c.clear && !tb.flexpio.g_core[c].u_h2c.empty) \
	/* write protection */ \
	`COV(c``_wp_fault,        tb.flexpio.u_dmem.wp_fault[c]) \
	`COV(c``_wp_store_ok,     tb.flexpio.u_dmem.wr[c])

	`CORE_POINTS(0)
	`CORE_POINTS(1)

	// ---------------- shared points
	`COV(irq_by_instr,     tb.flexpio.u_host.irq && |(tb.flexpio.u_host.irq_f & tb.flexpio.u_host.irq_cfg[1:0]))
	`COV(irq_by_level,     tb.flexpio.u_host.irq && |(tb.flexpio.u_host.lvl_hit & tb.flexpio.u_host.irq_cfg[3:2]))
	`COV(irq_thr_default8, tb.flexpio.u_host.irq_cfg[3:2] != 2'b00 && tb.flexpio.u_host.irq_cfg[7:4] == 4'd0)
	`COV(irq_thr_set,      tb.flexpio.u_host.irq_cfg[3:2] != 2'b00 && tb.flexpio.u_host.irq_cfg[7:4] != 4'd0)
	`COV(irq_cleared_by_status, tb.flexpio.u_host.byte_in && tb.flexpio.u_host.clr_irq && |tb.flexpio.u_host.irq_f)
	`COV(irq_masked,       |tb.flexpio.u_host.irq_f && !(|(tb.flexpio.u_host.irq_f & tb.flexpio.u_host.irq_cfg[1:0])))
	`COV(host_overrun,     tb.flexpio.u_host.byte_in && tb.flexpio.u_host.n_h2c && tb.flexpio.u_host.h2c_full_t)
	`COV(wp_both_cores_same_cycle, tb.flexpio.u_dmem.wp_fault == 2'b11)
	`COV(wp_fault_and_other_writes, tb.flexpio.u_dmem.wp_fault[0] && tb.flexpio.u_dmem.wr[1] || tb.flexpio.u_dmem.wp_fault[1] && tb.flexpio.u_dmem.wr[0])
	`COV(dmem_collision,   |tb.flexpio.u_dmem.collision)
	`COV(dmem_cross_read,  tb.flexpio.u_dmem.x0 || tb.flexpio.u_dmem.x1)
	`COV(dmem_host_clash,  (tb.flexpio.u_dmem.host_rd || tb.flexpio.u_dmem.host_wr) && tb.flexpio.u_dmem.hclash)
	`COV(dmem_host_on_portB, tb.flexpio.u_dmem.hB)
endmodule
