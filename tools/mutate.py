#!/usr/bin/env python3
"""Mutation runs for the v3 blocks (design-notes decision 18): inject one small RTL bug at a time,
run the cocotb suite against it, and check that some test fails.

Each mutant copies src/ and test/ to a scratch directory, applies one text replacement (the text
must occur exactly once), and runs `make` there with SRC_DIR pointing at the mutated copy (SRC_DIR
must be on the make command line: as an environment variable the Makefile's own value wins).
It first runs the tests for that block (FILTER); a mutant that survives them is run against the full
suite before it counts as missed.

Usage: tools/mutate.py [-j N] [-o report.md] [group or id ...]   (groups: crc line chain host wp; ids: crc3 ...)
Needs cocotb and iverilog on PATH. A full-suite run takes about 6 minutes.
"""
import argparse, os, re, shutil, subprocess, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

FILTER = {
    "crc":   r"test_crc_unit|test_usb_ls|test_crc_16bit|test_crc_feed",
    "line":  r"test_usb_ls|test_uart|test_spi|test_serial|test_eth|test_nrzi|test_crc_feed",
    "chain": r"test_usb_ls|test_uart|test_spi|test_serial|test_chained",
    "host":  r"test_host_fifos|test_host_script|test_selftest|test_irq|test_jmpr_brq|test_faults_and_host_owners|test_write_protect",
    "wp":    r"test_write_protect|test_faults_and_host_owners|test_wp_core1",
}

# (id, group, file, old text, new text, what the bug is)
MUTANTS = [
    # CRC unit
    ("crc1", "crc", "crc_unit.v", "wire fb     = (refl ? crc[0] : crc[31]) ^ in_bit;",
     "wire fb     = (refl ? crc[0] : crc[31]);", "data bit ignored in the feedback"),
    ("crc2", "crc", "crc_unit.v", "wire [31:0] nxt = refl ?", "wire [31:0] nxt = 1'b0 ?",
     "reflected CRCs shift left"),
    ("crc3", "crc", "crc_unit.v", "(n == 4'd0) ? 5'd16 : {1'b0, n}", "(n == 4'd0) ? 5'd15 : {1'b0, n}",
     "n = 0 means 15 bits, not 16"),
    ("crc4", "crc", "crc_unit.v", "if (cfg_init) init <= cfg_val; else poly <= cfg_val;",
     "if (cfg_init) init <= cfg_val;", "CRCCFG POLY ignored"),
    ("crc5", "crc", "crc_unit.v", "end else if (restart || clr) begin", "end else if (restart) begin",
     "CRCRD CLR does not clear"),
    ("crc6", "crc", "crc_unit.v", "crc <= init; left <= 5'd0;", "crc <= 32'd0; left <= 5'd0;",
     "clear goes to 0, not the start value"),
    ("crc7", "crc", "crc_unit.v", "pend <= feed && !restart;", "pend <= 1'b0;",
     "serial feed ignored"),
    ("crc8", "crc", "crc_unit.v", "sr    <= lsb ? data : (data << (5'd16 - nn));", "sr    <= data;",
     "MSB-first data not aligned"),
    ("crc9", "crc", "crc_unit.v", "wire refl   = pend ? plsb : s_lsb;", "wire refl   = pend ? 1'b0 : s_lsb;",
     "serial feed always MSB-first"),
    ("crc10", "crc", "crc_unit.v", "poly <= 32'h0000_A001;", "poly <= 32'h0000_8005;",
     "wrong reset polynomial"),
    # line coding (serial_unit)
    ("line1", "line", "serial_unit.v", "wire       nrzi     = code == 2'd1 || code == 2'd2;",
     "wire       nrzi     = code == 2'd1;", "stuffing mode without NRZI"),
    ("line2", "line", "serial_unit.v", "wire tx_stuff_next = stuffing && raw && ones_tx == 3'd5;",
     "wire tx_stuff_next = stuffing && raw && ones_tx == 3'd6;", "stuff bit after seven 1s (send)"),
    ("line3", "line", "serial_unit.v", "wire rx_stuff = stuffing && ones_rx == 3'd6;",
     "wire rx_stuff = stuffing && ones_rx == 3'd7;", "stuff bit not dropped (receive)"),
    ("line4", "line", "serial_unit.v", "wire dec   = nrzi ? (sample_bit == prev) : sample_bit;",
     "wire dec   = nrzi ? (sample_bit != prev) : sample_bit;", "NRZI receive inverted"),
    ("line5", "line", "serial_unit.v", "((period_cnt < mid) ? !raw : raw)", "((period_cnt < mid) ? raw : !raw)",
     "Manchester halves swapped"),
    ("line6", "line", "serial_unit.v", "at_mid && !sample_bit && !sample_clk;", "at_mid && !sample_bit;",
     "SE0 detected from D+ alone"),
    ("line7", "line", "serial_unit.v", "alt_out[c_cp[3:0]] = se0_tx ? 1'b0 : !line;",
     "alt_out[c_cp[3:0]] = se0_tx ? 1'b0 : line;", "differential pin not complemented"),
    ("line8", "line", "serial_unit.v", "if (mode_val[1:0] != code) begin", "if (1'b0) begin",
     "line state not reset on a new line code"),
    ("line9", "line", "serial_unit.v", "if (c_out && nrzi) lvl <= se0_tx ? 1'b1 : nz;",
     "if (c_out && nrzi) lvl <= nz;", "line not back to J after SE0"),
    ("line10", "line", "serial_unit.v", "(c_out && at_end && !stuff_due)", "(c_out && at_end)",
     "stuff bits fed into the CRC (send)"),
    # chaining and resync (serial_unit)
    ("chain1", "chain", "serial_unit.v", "wire take_hold = run && chain_out && active && !h_valid;",
     "wire take_hold = 1'b0;", "no holding register"),
    ("chain2", "chain", "serial_unit.v", "done   <= !c_chain;", "done   <= 1'b1;",
     "chained OUT_S gets a second done cycle"),
    ("chain3", "chain", "serial_unit.v", "c_align <= 5'd16 - h_cnt; tx_sh <= h_data;",
     "c_align <= 5'd16 - h_cnt; tx_sh <= 16'd0;", "held data lost"),
    ("chain4", "chain", "serial_unit.v", "c_cp <= h_cp; c_fl <= h_fl;", "c_cp <= h_cp;",
     "held transfer keeps the old flags"),
    ("chain5", "chain", "serial_unit.v", "!(chain_out && (take_now || take_hold))", "!(chain_out && take_now)",
     "OUT_S into the holding register still stalls"),
    ("chain6", "chain", "serial_unit.v", "wire rs_edge = mode[6] && c_in && active && sample_bit != last_in;",
     "wire rs_edge = 1'b0;", "no resync"),
    ("chain7", "chain", "serial_unit.v", "period_cnt <= rs_edge ? 16'd1 : 16'd0;", "period_cnt <= 16'd0;",
     "late edge restarts the bit one clock late"),
    ("chain8", "chain", "serial_unit.v", "end else if (rs_edge) period_cnt <= 16'd1;",
     "end else if (rs_edge) period_cnt <= 16'd0;", "early edge restarts the bit one clock late"),
    ("chain9", "chain", "serial_unit.v", "(rs_edge && period_cnt > mid)", "(rs_edge && period_cnt > rate_m1)",
     "late edges ignored"),
    # host FIFOs and IRQ
    ("host1", "host", "fifo8.v", "assign full  = cnt[3];", "assign full  = 1'b0;", "FIFO never full"),
    ("host2", "host", "fifo8.v", "wire do_rd = rd && !empty;", "wire do_rd = rd;", "read of an empty FIFO counts"),
    ("host3", "host", "fifo8.v", "assign head  = mem[rp];", "assign head  = mem[wp];", "head from the write pointer"),
    ("host4", "host", "host.v", "if (ovr || (n_h2c && h2c_full_t)) flags[7] <= 1'b1;",
     "if (ovr) flags[7] <= 1'b1;", "no overrun flag for a full FIFO"),
    ("host5", "host", "host.v", "irq_cfg[7:4] == 4'd0 ? 4'd8 : irq_cfg[7:4]", "irq_cfg[7:4] == 4'd0 ? 4'd0 : irq_cfg[7:4]",
     "threshold 0 means 0, not 8"),
    ("host6", "host", "host.v", "{c2h_level[7:4] >= irq_thr, c2h_level[3:0] >= irq_thr}",
     "{c2h_level[7:4] > irq_thr, c2h_level[3:0] > irq_thr}", "level IRQ one byte late"),
    ("host7", "host", "host.v", "irq_f <= ((byte_in && clr_irq) ? 2'b00 : irq_f) | irq_set;",
     "irq_f <= irq_f | irq_set;", "STATUS does not clear the IRQ flags"),
    ("host8", "host", "host.v", "irq   <= |(irq_f & irq_cfg[1:0]) ||", "irq   <= |(irq_f) ||",
     "IRQ instruction enable ignored"),
    ("host9", "host", "host.v", "assign c2h_rd   = {2{byte_in && n_pop}} & (tcore ? 2'b10 : 2'b01);",
     "assign c2h_rd   = {2{byte_in && n_pop}} & 2'b01;", "POP always from core 0"),
    ("host10", "host", "host.v", "assign h2c_wr   = {2{h2c_go && !h2c_full_t}} & (tcore ? 2'b10 : 2'b01);",
     "assign h2c_wr   = {2{h2c_go && !h2c_full_t}} & 2'b01;", "PUSH always to core 0"),
    # data-memory write protection
    ("wp1", "wp", "dmem.v", "wire [1:0] wr = wr_req & {ok1, ok0};", "wire [1:0] wr = wr_req;",
     "protected STORE still writes"),
    ("wp2", "wp", "dmem.v", "assign wp_fault = wr_req & ~{ok1, ok0};", "assign wp_fault = 2'b00;",
     "no fault pulse"),
    ("wp3", "wp", "dmem.v", "ok0 = wprot[{1'b0, q0}], ok1 = wprot[{1'b1, q1}]",
     "ok0 = wprot[{1'b1, q0}], ok1 = wprot[{1'b0, q1}]", "cores' masks swapped"),
    ("wp4", "wp", "dmem.v", "q0 = addr[AW-1:AW-2]", "q0 = addr[AW-2:AW-3]", "core 0 quarter from the wrong bits"),
    ("wp5", "wp", "dmem.v", "ok1 = wprot[{1'b1, q1}]", "ok1 = 1'b1", "core 1 never protected"),
    ("wp6", "wp", "host.v", "flags[2] <= fl_kept[2] | ev_wp_q[0];", "flags[2] <= fl_kept[2];",
     "core 0 write-protect flag never set"),
    ("wp7", "wp", "host.v", "flags[5] <= fl_kept[5] | ev_wp_q[1];", "flags[5] <= fl_kept[5];",
     "core 1 write-protect flag never set"),
    ("wp8", "wp", "host.v", "wprot <= 8'hFF;", "wprot <= 8'h7F;", "wrong reset mask"),
    # the 2026-12-12 quirk fixes (each mutant puts the old behaviour back)
    ("fix1", "crc", "crc_unit.v", "end else if (shifting && !pend) begin", "end else if (shifting) begin",
     "a CRC instruction shifts while a fed bit goes in (that data bit lost)"),
    ("fix2", "crc", "crc_unit.v", "pend <= feed && !restart;", "pend <= feed && !restart && !shifting;",
     "fed bit dropped while a CRC instruction shifts (old quirk)"),
    ("fix3", "crc", "crc_unit.v", "assign busy = shifting || pend;", "assign busy = shifting;",
     "core does not wait for a pending fed bit"),
    ("fix4", "host", "host.v", "flags[2] <= fl_kept[2] | ev_wp_q[0];", "flags[2] <= (fl_clr[2] ? 1'b0 : fl_kept[2] | ev_wp_q[0]);",
     "flag clear wins over an event in the same clock (old quirk)"),
    ("fix5", "host", "host.v", "wire [7:0] fl_kept = flags & ~fl_clr;", "wire [7:0] fl_kept = flags;",
     "WRITE_CFG 0x06 clears nothing"),
    ("fix6", "host", "core.v", "default: qcond = q_ok && !mbox_out_map[q_k];", "default: qcond = !mbox_out_map[q_k];",
     "BRQ ROOM taken for a missing core or the core itself (old quirk)"),
    ("fix7", "host", "core.v", "&& (q_k != CORE_ID);", ";",
     "BRQ ROOM taken for the core's own number"),
]


def run_suite(srcdir, testdir, filt, tag):
    """Returns (killed, note). killed: some test failed or it did not build."""
    env = dict(os.environ, PWD=testdir)
    env.pop("COCOTB_TEST_FILTER", None)
    if filt:
        env["COCOTB_TEST_FILTER"] = f"'{filt}'"     # the Makefile pastes it into a shell line unquoted
    res = os.path.join(testdir, f"results-{tag}.xml")
    env["COCOTB_RESULTS_FILE"] = res
    mods = "test,test_verif" if os.path.exists(os.path.join(testdir, "test_verif.py")) else "test"
    p = subprocess.run(["make", "-B", f"SRC_DIR={srcdir}", f"SIM_BUILD=sim_build/{tag}", f"COCOTB_TEST_MODULES={mods}"],
                       cwd=testdir, env=env, capture_output=True, text=True, timeout=3600)
    out = p.stdout + p.stderr
    m = re.search(r"TESTS=(\d+) PASS=(\d+) FAIL=(\d+)", out)
    if not m:
        open(os.path.join(os.path.dirname(testdir), "..", f"{os.path.basename(os.path.dirname(testdir))}.log"), "w").write(out)
        return None, "did not build or run (log kept)"
    t, ok, fail = map(int, m.groups())
    if fail:
        names = re.findall(r"test(?:_verif)?\.(test_\w+)\s+FAIL", out)
        return True, "failed: " + ", ".join(names[:4]) + (" ..." if len(names) > 4 else "")
    if t == 0:
        return None, "no tests ran"
    return False, f"{t} tests passed"


def one(mut, work):
    mid, group, fname, old, new, what = mut
    d = tempfile.mkdtemp(prefix=f"mut-{mid}-", dir=work)
    src, test = os.path.join(d, "src"), os.path.join(d, "test")
    shutil.copytree(os.path.join(ROOT, "src"), src)
    shutil.copytree(os.path.join(ROOT, "test"), test,
                    ignore=shutil.ignore_patterns("sim_build", "*.fst", "results*.xml", "__pycache__"))
    path = os.path.join(src, fname)
    text = open(path).read()
    if text.count(old) != 1:
        return mid, None, f"mutation text found {text.count(old)} times in {fname}"
    open(path, "w").write(text.replace(old, new))
    t0 = time.time()
    killed, note = run_suite(src, test, FILTER[group], "focus")
    stage = "block tests"
    if killed is False:
        killed, note = run_suite(src, test, None, "full")
        stage = "full suite"
    shutil.rmtree(d, ignore_errors=True)
    return mid, killed, f"{stage}: {note} ({time.time() - t0:.0f} s)"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("groups", nargs="*")
    ap.add_argument("-j", type=int, default=2)
    ap.add_argument("-o", default=None)
    a = ap.parse_args()
    muts = [m for m in MUTANTS if not a.groups or m[1] in a.groups or m[0] in a.groups]
    work = tempfile.mkdtemp(prefix="flexpio-mut-")
    results = {}
    with ThreadPoolExecutor(a.j) as ex:
        for mid, killed, note in ex.map(lambda m: one(m, work), muts):
            results[mid] = (killed, note)
            print(f"{mid:7s} {'CAUGHT' if killed else ('ERROR ' if killed is None else 'MISSED')} {note}",
                  flush=True)
    lines = ["| id | block | file | bug | result | detail |", "|---|---|---|---|---|---|"]
    for mid, group, fname, _, _, what in muts:
        k, note = results[mid]
        r = "caught" if k else ("error" if k is None else "**missed**")
        lines.append(f"| {mid} | {group} | {fname} | {what} | {r} | {note} |")
    caught = sum(1 for k, _ in results.values() if k)
    errors = sum(1 for k, _ in results.values() if k is None)
    lines.append("")
    lines.append(f"{caught} of {len(muts)} caught" + (f", {errors} did not run." if errors else "."))
    report = "\n".join(lines)
    print(report)
    if a.o:
        open(a.o, "w").write(report + "\n")
    shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    main()
