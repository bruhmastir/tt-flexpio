# FlexPIO v3 first-silicon bring-up for the Tiny Tapeout demo board (RP2350, MicroPython).
#
# Copy this file and test/host/flexpio_host.py to the board, then in the REPL:
#     import bringup
#     bringup.run()                 # every step at a slow clock, then the clock sweep
#     bringup.run(sweep=False)      # one clock only (CLOCK_START)
#
# Nothing needs to be wired: every step is checked through the SPI host port, plus (pin step) the
# RP2350 reading back uio[7:0] and uo[6:0], which the demo board connects to it anyway. Keep uio free
# of other devices for the pin step, or skip it (run(pins=False)).
#
# Steps, in the order a fault would show up:
#   1 spi      ID 50 times: the host port answers and every bit arrives (SPI wiring, clock, reset)
#   2 config   walking ones and zeros through the config registers that read back (flops)
#   3 dmem     all of data memory (2 KB): zeros, ones, 55/AA, and each byte's own address (SRAM macro)
#   4 imem     both instruction memories: write and READ_IMEM a pattern in every word (two macros)
#   5 selftest the self-test program on each core (ALU, branches, LOAD/STORE; check_all's check)
#   6 fifo     host FIFOs and IRQ: a core echoes each pushed byte + 1, raises IRQ, the host pops it
#   7 pins     a core drives each byte from the host on uio[7:0] and uo[6:0]; the RP2350 reads them
#   8 sweep    steps 1, 3 (sampled), 5 and 6 again at rising clocks, to find the fastest that works
# The design closes timing at 60 MHz in the slow corner (+2.35 ns setup); expect margin above it at
# room temperature. Runs on the simulated board too (tools/board/test_bringup.py), except the clock
# sweep and the pin read-back, which need the real SDK.

import flexpio_host as fh

CLOCK_START = 1_000_000                 # first contact: slow, so nothing but logic is tested
SWEEP = [10_000_000, 25_000_000, 40_000_000, 50_000_000, 60_000_000, 66_000_000, 75_000_000]
DMEM_BYTES = 2048
IMEM_WORDS = 512

# tools/board/echo.asm: PULL R1; ADD R1, R1, #1; PUSH R1; IRQ; JMP loop
ECHO = [0x68080000, 0x8C088010, 0x64008000, 0x70000000, 0xC0000000]
# tools/board/pinwalk.asm: claims uio[7:0] and uo[6:0]; each byte from the host goes out on both, then back
PINWALK = [0x14007FA0, 0x14003FA1, 0x801000FF, 0x8018007F, 0x68080000, 0x0C009000, 0x0C009801, 0x64008000,
           0xC0000004]


class Bringup:
    def __init__(self, fp=None, log=print):
        self.fp = fp or fh.FlexPIO()
        self.log = log

    # ---- helpers ----
    def _clock(self, hz):
        tt = getattr(self.fp.b, "tt", None)
        if tt is None:
            return False                    # simulated board: fixed clock
        tt.clock_project_PWM(hz)
        return True

    def _pop(self, core, n=8):
        _, b = self.fp.xfer([0x41, core, n], 1 + n)
        return b[1:1 + b[0]]

    def _read_imem(self, core, addr, n):
        b = self.fp.xfer([0x03, core, addr >> 8, addr & 0xFF], 4 * n, marker=True)[1]
        return [(b[4 * i] << 24) | (b[4 * i + 1] << 16) | (b[4 * i + 2] << 8) | b[4 * i + 3] for i in range(n)]

    def _status4(self):
        return self.fp.xfer([0x60], 4)[1]

    def _irq_pin(self):
        # uo[7] carries IRQ while CS_N is high, 3-4 clocks after CS_N rises (2 synchroniser flops and
        # the output flop): set the same lines again first, which waits a little on any board
        self.fp.b.ui(self.fp.lines)
        self.fp.b.ui(self.fp.lines)
        return self.fp.b.uo() >> 7

    # ---- steps: each returns a list of failures (empty = pass) ----
    def spi(self, n=50):
        bad = []
        for i in range(n):
            got = self.fp.id()
            if got != [0x46, 0x58, 3, 1]:
                bad.append("ID #%d: %s" % (i, got))
                if len(bad) > 3:
                    break
        return bad

    def config(self):
        # 0x04/0x05: debug base (5 bits each), 0x07 write protection, 0x08 debug view, 0x09 IRQ enables
        bad = []
        regs = {0x04: 0x1F, 0x05: 0x1F, 0x07: 0xFF, 0x08: 0xFF, 0x09: 0xFF}
        saved = {r: self.fp.read_cfg(r)[0] for r in regs}
        for r, m in regs.items():
            for v in [1 << i for i in range(8)] + [0xFF ^ (1 << i) for i in range(8)]:
                self.fp.write_cfg(r, [v])
                got = self.fp.read_cfg(r)[0]
                if got != v & m:
                    bad.append("cfg %02X wrote %02X read %02X" % (r, v & m, got))
            self.fp.write_cfg(r, [saved[r]])
        return bad[:8]

    def dmem(self, step=1, chunk=64):
        bad = []
        self.fp.halt()
        patterns = [lambda a: 0x00, lambda a: 0xFF, lambda a: 0x55 ^ (a & 1) * 0xFF,
                    lambda a: (a ^ (a >> 8) * 0x5B) & 0xFF]
        for k, pat in enumerate(patterns):
            for base in range(0, DMEM_BYTES, chunk * step):
                data = [pat(base + i) for i in range(chunk)]
                self.fp.write_dmem(base, data)
                got = self.fp.read_dmem(base, chunk)
                if got != data:
                    i = next(j for j in range(chunk) if got[j] != data[j])
                    bad.append("pattern %d @%03X: wrote %02X read %02X" % (k, base + i, data[i], got[i]))
                    if len(bad) > 6:
                        return bad
        return bad

    def imem(self, chunk=16):
        bad = []
        self.fp.halt()
        for core in (0, 1):
            for k, pat in enumerate([lambda a: 0xFFFFFFFF ^ (a * 0x01010101), lambda a: (a * 0x9E3779B1) & 0xFFFFFFFF]):
                for base in range(0, IMEM_WORDS, chunk):
                    words = [pat(base + i) for i in range(chunk)]
                    self.fp.write_imem(core, base, words)
                    got = self._read_imem(core, base, chunk)
                    if got != words:
                        i = next(j for j in range(chunk) if got[j] != words[j])
                        bad.append("core %d pattern %d @%03X: wrote %08X read %08X" % (core, k, base + i, words[i], got[i]))
                        if len(bad) > 6:
                            return bad
        return bad

    def selftest(self):
        return ["%s: %s" % b for b in self.fp.check_all(files=False) if b[0] not in ("ID", "data memory")]

    def fifo(self):
        bad = []
        fp = self.fp
        for core in (0, 1):
            fp.halt()
            fp.give_pins()
            fp.clear_flags()
            fp.write_imem(core, 0, ECHO)
            fp.write_cfg(0x09, [1 << core])     # IRQ pin: this core's IRQ instruction
            self._status4()                     # clear old IRQ flags
            fp.restart(1 << core)
            if self._irq_pin():
                bad.append("core %d: IRQ high before any byte" % core)
            data = [0x10 + core, 0x7F, 0xFE, 0x00, 0xA5, 0x5A, 0x33, 0xC0]   # 8: fills the FIFO
            fp.xfer([0x40, core] + data)
            got = []
            for _ in range(20):
                got += self._pop(core)
                if len(got) >= len(data):
                    break
            want = [(d + 1) & 0xFF for d in data]
            if got != want:
                bad.append("core %d echo: sent %s got %s" % (core, data, got))
            if not self._irq_pin():
                bad.append("core %d: IRQ pin low after IRQ" % core)
            st = self._status4()
            if not st[1] & (1 << core):
                bad.append("core %d: STATUS IRQ flag not set (%s)" % (core, st))
            if self._irq_pin():
                bad.append("core %d: IRQ pin still high after STATUS" % core)
            if fp.flags():
                bad.append("core %d: sticky flags %02X" % (core, fp.flags()))
            fp.write_cfg(0x09, [0])
            fp.halt()
        return bad

    def pins(self):
        tt = getattr(self.fp.b, "tt", None)
        if tt is None:
            return []                           # simulated board: test_bringup checks the pins itself
        bad = []
        fp = self.fp
        fp.halt()
        fp.give_pins()
        fp.clear_flags()
        fp.write_imem(0, 0, PINWALK)
        fp.restart(1)
        for v in [1 << i for i in range(8)] + [0xFF ^ (1 << i) for i in range(8)] + [0x00, 0xFF]:
            fp.xfer([0x40, 0, v])
            if self._pop(0) != [v]:
                bad.append("pinwalk %02X: no echo" % v)
                continue
            uio = int(tt.uio_in.value)
            uo = fp.b.uo() & 0x7F
            if uio != v:
                bad.append("uio wrote %02X read %02X" % (v, uio))
            if uo != v & 0x7F:
                bad.append("uo wrote %02X read %02X" % (v & 0x7F, uo))
        fp.halt()
        fp.give_pins()                          # the halted core's pins go back to high-Z
        return bad[:8]

    # ---- the whole run ----
    def step(self, name, fn, *a):
        try:
            bad = fn(*a)
        except Exception as e:                  # a dead host port shows up as IOError (no marker)
            bad = ["exception: %r" % e]
        self.log("  %-9s %s" % (name, "ok" if not bad else "FAIL"))
        for b in bad:
            self.log("      " + b)
        return not bad

    def run(self, sweep=True, pins=True):
        results = {}
        clocked = self._clock(CLOCK_START)
        self.log("FlexPIO bring-up at %s" % ("%d Hz" % CLOCK_START if clocked else "the simulated clock"))
        steps = [("spi", self.spi), ("config", self.config), ("dmem", self.dmem), ("imem", self.imem),
                 ("selftest", self.selftest), ("fifo", self.fifo)] + ([("pins", self.pins)] if pins else [])
        for name, fn in steps:
            results[name] = self.step(name, fn)
            if name == "spi" and not results[name]:
                self.log("  host port dead: check the project is selected, the clock and reset")
                return results
        if sweep and clocked:
            best = None
            for hz in SWEEP:
                self._clock(hz)
                self.log("at %d MHz" % (hz // 1_000_000))
                ok = all([self.step("spi", self.spi, 10), self.step("dmem", self.dmem, 4),
                          self.step("selftest", self.selftest), self.step("fifo", self.fifo)])
                if not ok:
                    break
                best = hz
            results["fastest_ok_hz"] = best
            self.log("fastest clock with every check passing: %s" % (best and "%d MHz" % (best // 1_000_000)))
            self._clock(fh.CLOCK_HZ)
        self.log("bring-up: " + ("all passed" if all(v for k, v in results.items() if k != "fastest_ok_hz") else "FAILURES above"))
        return results


def run(sweep=True, pins=True):
    return Bringup().run(sweep, pins)
