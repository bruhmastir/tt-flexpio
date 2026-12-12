"""FlexPIO v3 reference model (instruction level, with cycle counts).

Spec: docs/design-notes.md, "v3: 32-bit ISA, host port, separate data memory". Opcode values and
field positions come from src/flexpio_isa.vh through the assembler, so they are defined once.

What it models, for the constrained-random test and for checking examples:
  - NUM_CORES cores: 16 x 16-bit registers (R0 = 0), PC (9 bits), a 4-deep return stack;
  - each core's 512 x 32 instruction memory, and CSTORE into any of them;
  - the shared data memory (2048 bytes on the chip, 1024 with make DM_AW=10) (byte and word LOAD/STORE, base + Ra, the + forms);
  - pins: groups uio / uo / ui, owners with the FREE state, PINOWN with its write-back, OUT_P / OUT_I
    with modes, side-set, the sticky pin-fault flag;
  - the mailbox (SEND / RECV / MBOX) with 2-deep queues;
  - cycle costs: 1 for most, 2 for every control instruction (taken or not), LOAD_CYCLES (2) for
    LOAD, N for DELAY N, plus stalls.
Not modelled (they need pin timing, which the RTL tests check against device models): IN_S, OUT_S,
RATE, WAIT. They raise NotModelled.

Cores run in lock step one cycle at a time: an instruction's effects happen in the cycle it
finishes, so cross-core results match the RTL when programs do not race on the same cycle (the
random test keeps cores on separate pins, memory regions and queues, as v2's did).
"""

import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "assembling"))
from assembler import ISA, OP  # noqa: E402

LOAD_CYCLES = 2
MBOX_DEPTH = 2
OPN = {v: k for k, v in OP.items()}
BASE = {"NOP", "IN_P", "IN_PI", "OUT_P", "OUT_I", "PINOWN", "IN_S", "OUT_S", "RATE", "RATEI",
        "WAIT", "WAITI", "DELAY", "LOAD", "STORE", "SEND", "RECV", "MBOX", "CSTORE", "LDI", "MOV",
        "ALU", "ALUI", "JMP", "CALL", "RET", "BR", "BRI", "BRBIT", "DJNZ", "JMPR", "BRQ"}
CONTROL = {"JMP", "CALL", "RET", "BR", "BRI", "BRBIT", "DJNZ", "JMPR", "BRQ"}
M16 = 0xFFFF


class NotModelled(Exception):
    pass


def bits(w, hi, lo):
    return (w >> lo) & ((1 << (hi - lo + 1)) - 1)


def alu(op, a, b):
    sh = b & 15
    if op == 0x0: return (a + b) & M16, True
    if op == 0x1: return (a - b) & M16, True
    if op == 0x2: return a & b, True
    if op == 0x3: return a | b, True
    if op == 0x4: return a ^ b, True
    if op == 0x5: return (a << sh) & M16, True
    if op == 0x6: return a >> sh, True
    if op == 0x7: return ((a << sh) | (a >> (16 - sh))) & M16, True
    if op == 0x8: return ((a >> sh) | (a << (16 - sh))) & M16, True
    if op == 0x9: return ~a & M16, True
    if op == 0xA: return ((a & 0xFF) << 8) | (a >> 8), True
    if op == 0xB: return int(f"{a:016b}"[::-1], 2), True
    if op == 0xC: return bin(a).count("1") & 1, True
    if op == 0xD: return (int(f"{a >> 8:08b}"[::-1], 2) << 8) | int(f"{a & 0xFF:08b}"[::-1], 2), True
    return 0, False                                      # E, F: no write


class Pins:
    """The 24 pins. uio: level + output enable per pin; uo: level; ui: inputs from the outside.
    Owners: for groups 0 (uio) and 1 (uo, bits 6:0) each pin is free (None) or a core number."""

    def __init__(self):
        self.uio_out = 0
        self.uio_oe = 0
        self.uo = 0
        self.uio_in = 0          # what the outside drives on uio (for pins the chip does not drive)
        self.ui = 0
        self.owner = {0: [None] * 8, 1: [None] * 7 + ["host"]}

    def owns(self, core, g, i):
        return g in (0, 1) and self.owner[g][i] == core

    def read(self, g):
        if g == 0:
            return (self.uio_out & self.uio_oe) | (self.uio_in & ~self.uio_oe & 0xFF)
        if g == 1:
            return self.uo
        if g == 2:
            return self.ui
        return 0

    def held(self, core, g):
        if g not in (0, 1):
            return 0
        return sum(1 << i for i in range(8) if self.owner[g][i] == core)

    def write(self, core, g, value, mask, mode, faults):
        """Pins in mask take their bit of value (if the core owns them, else fault); the core's other
        pins follow mode. Returns nothing; faults is a one-element list set to True on a fault."""
        if g not in (0, 1):
            return
        for i in range(8):
            bit = 1 << i
            if mask & bit:
                if not self.owns(core, g, i):
                    faults[0] = True
                    continue
                self._set(g, i, (value >> i) & 1, drive=True)
            elif self.owns(core, g, i):
                if mode == ISA["MODE_ZERO"]:
                    self._set(g, i, 0, drive=True)
                elif mode == ISA["MODE_Z"]:
                    if g == 0:
                        self.uio_oe &= ~bit
                    # uo has no high-Z: it holds its level

    def _set(self, g, i, v, drive):
        bit = 1 << i
        if g == 0:
            self.uio_out = (self.uio_out & ~bit) | (v << i)
            if drive:
                self.uio_oe |= bit
        else:
            self.uo = (self.uo & ~bit) | (v << i)

    def pin_write(self, core, pin, v, faults):
        """One pin by number (side-set, serial unit): 0-7 uio, 8-15 uo; skipped with a fault if not owned."""
        g, i = divmod(pin, 8)
        if g > 1 or not self.owns(core, g, i):
            faults[0] = True
            return
        self._set(g, i, v, drive=True)


class Core:
    def __init__(self, chip, n):
        self.chip, self.n = chip, n
        self.r = [0] * 16
        self.pc = 0
        self.stack = []
        self.halted = True
        self.busy = 0            # cycles left of the instruction in flight (0 = start the next one)
        self.pending = None      # (function) the effects of the instruction in flight, applied when it finishes
        self.fault = False
        self.side_base = 0
        self.cycles = 0
        self.retired = 0

    def rd(self, i):
        return 0 if i == 0 else self.r[i]

    def wr(self, i, v):
        if i:
            self.r[i] = v & M16

    def restart(self):
        self.r = [0] * 16
        self.pc = 0
        self.stack = []
        self.busy = 0
        self.pending = None
        self.halted = False


class Chip:
    def __init__(self, num_cores=2, dmem_bytes=1024):
        self.imem = [[0] * 512 for _ in range(num_cores)]
        self.dmem = bytearray(dmem_bytes)
        self.dm_mask = dmem_bytes - 1
        self.pins = Pins()
        self.cores = [Core(self, i) for i in range(num_cores)]
        self.queues = {(s, d): [] for s in range(num_cores) for d in range(num_cores)}
        self.cycle = 0

    # ---- host side ----
    def write_imem(self, core, addr, words):
        for i, w in enumerate(words):
            self.imem[core][(addr + i) & 511] = w & 0xFFFFFFFF

    def write_dmem(self, addr, data):
        for i, b in enumerate(data):
            self.dmem[(addr + i) & self.dm_mask] = b & 0xFF

    def set_owner(self, g, i, core):
        self.pins.owner[g][i] = core

    def run(self, mask=None):
        for c in self.cores:
            if mask is None or (mask >> c.n) & 1:
                c.halted = False

    def restart(self, mask=None):
        for c in self.cores:
            if mask is None or (mask >> c.n) & 1:
                c.restart()

    # ---- execution ----
    def step(self):
        """One clock cycle for every core."""
        for c in self.cores:
            if c.halted:
                continue
            if c.busy == 0:
                self._issue(c)
            c.busy -= 1
            c.cycles += 1
            if c.busy == 0 and c.pending:
                fn, c.pending = c.pending, None
                fn()
        self.cycle += 1

    def run_until(self, cond, max_cycles=100000):
        for _ in range(max_cycles):
            if cond():
                return True
            self.step()
        return cond()

    def _issue(self, c):
        w = self.imem[c.n][c.pc]
        name = OPN.get(bits(w, 31, 26), "NOP")
        if name not in BASE:
            name = "NOP"                                         # deferred / free opcodes: 1-cycle NOP
        side = bits(w, 25, 23)
        pc_next = (c.pc + 1) & 511
        cost = 2 if name in CONTROL else 1
        rd, ra, rb = bits(w, 22, 19), bits(w, 18, 15), bits(w, 14, 11)
        p = self.pins
        faults = [False]
        effects = []

        def done():
            for e in effects:
                e()
            if side & 4:
                for k in range(2):
                    p.pin_write(c.n, c.side_base + k, (side >> k) & 1, faults)
            if faults[0]:
                c.fault = True
            c.retired += 1

        def later(fn):
            effects.append(fn)

        if name in ("IN_S", "OUT_S", "RATE", "RATEI", "WAIT", "WAITI"):
            raise NotModelled(f"{name} at core {c.n} pc {c.pc}")
        if name == "NOP":
            pass
        elif name in ("IN_P", "IN_PI"):
            g = bits(w, 1, 0)
            mask = c.rd(ra) & 0xFF if name == "IN_P" else bits(w, 14, 7)
            later(lambda: c.wr(rd, p.read(g) & mask))
        elif name == "OUT_P":
            g, mode = bits(w, 1, 0), bits(w, 3, 2)
            val, mask = c.rd(ra) & 0xFF, c.rd(rb) & 0xFF
            later(lambda: p.write(c.n, g, val, mask, mode, faults))
        elif name == "OUT_I":
            g, mode = bits(w, 1, 0), bits(w, 3, 2)
            val, mask = bits(w, 22, 15), bits(w, 14, 7)
            later(lambda: p.write(c.n, g, val, mask, mode, faults))
        elif name == "PINOWN":
            g = bits(w, 1, 0)
            mask = bits(w, 14, 7) if bits(w, 5, 5) else c.rd(ra) & 0xFF
            free = bits(w, 4, 4)

            def own():
                if g in (0, 1):
                    for i in range(8 if g == 0 else 7):
                        if mask >> i & 1:
                            o = p.owner[g][i]
                            if free and o == c.n:
                                p.owner[g][i] = None
                                if g == 0:
                                    p.uio_oe &= ~(1 << i)        # a free uio pin is high-Z
                            elif not free and o is None:
                                p.owner[g][i] = c.n
                c.wr(rd, p.held(c.n, g))
            later(own)
        elif name == "DELAY":
            cost = bits(w, 15, 0) + 1
        elif name in ("LOAD", "STORE"):
            base, inc, word = bits(w, 14, 5), bits(w, 4, 4), bits(w, 3, 3)
            idx = c.rd(ra)
            a = (base + idx) & self.dm_mask
            if word:
                a &= ~1
            if inc:
                later(lambda: c.wr(ra, idx + (2 if word else 1)))
            if name == "LOAD":
                cost = LOAD_CYCLES
                later(lambda: c.wr(rd, self.dmem[a] | (self.dmem[a + 1] << 8) if word else self.dmem[a]))
            else:
                v = c.rd(rd)

                def st():
                    self.dmem[a] = v & 0xFF
                    if word:
                        self.dmem[a + 1] = v >> 8
                effects.insert(0, st)                           # store before the + write-back
        elif name == "CSTORE":
            core, addr = bits(w, 10, 8), c.rd(ra) & 511
            word32 = (c.rd(rd) << 16) | c.rd(rb)
            if core < len(self.cores):
                later(lambda: self.imem[core].__setitem__(addr, word32))
        elif name == "SEND":
            k, v = bits(w, 21, 19), c.rd(ra)
            if k < len(self.cores):
                q = self.queues[(c.n, k)]
                if len(q) >= MBOX_DEPTH:
                    return self._stall(c)
                later(lambda: q.append(v))
        elif name == "RECV":
            k = bits(w, 17, 15)
            if k < len(self.cores):
                q = self.queues[(k, c.n)]
                if not q:
                    return self._stall(c)
                later(lambda: c.wr(rd, q.pop(0)))
        elif name == "MBOX":
            out = bits(w, 0, 0)
            if out:
                v = sum(1 << k for k in range(len(self.cores)) if len(self.queues[(c.n, k)]) >= MBOX_DEPTH)
            else:
                v = sum(1 << k for k in range(len(self.cores)) if self.queues[(k, c.n)])
            later(lambda: c.wr(rd, v))
        elif name == "LDI":
            later(lambda: c.wr(rd, bits(w, 15, 0)))
        elif name == "MOV":
            later(lambda: c.wr(rd, c.rd(ra)))
        elif name in ("ALU", "ALUI"):
            b = c.rd(rb) if name == "ALU" else (bits(w, 14, 4) - (2048 if bits(w, 14, 14) else 0)) & M16
            v, ok = alu(bits(w, 3, 0), c.rd(ra), b)
            if ok:
                later(lambda: c.wr(rd, v))
        elif name in ("JMP", "CALL"):
            pc_next = bits(w, 8, 0)
            if name == "CALL":
                ret = (c.pc + 1) & 511
                later(lambda: (c.stack.insert(0, ret), c.stack.__delitem__(slice(4, None))))
        elif name == "JMPR":
            pc_next = (bits(w, 8, 0) + c.rd(bits(w, 20, 17))) & 511
        elif name == "BRQ":
            k = bits(w, 19, 17)
            ok = k < len(self.cores) and k != c.n
            cond = bits(w, 22, 21)
            if cond == 2:
                take = ok and bool(self.queues[(k, c.n)])
            elif cond == 3:
                take = ok and len(self.queues[(c.n, k)]) < MBOX_DEPTH   # no queue: never taken
            else:
                take = False                                     # host FIFOs: not modelled yet
            if take:
                pc_next = bits(w, 8, 0)
        elif name == "RET":
            pc_next = c.stack[0] if c.stack else 0
            later(lambda: c.stack.pop(0) if c.stack else None)
        elif name in ("BR", "BRI", "BRBIT", "DJNZ"):
            a = c.rd(bits(w, 20, 17))
            if name == "DJNZ":
                d = (a - 1) & M16
                take = d != 0
                later(lambda: c.wr(bits(w, 20, 17), d))
            elif name == "BRBIT":
                take = (a >> bits(w, 16, 13) & 1) == bits(w, 21, 21)
            else:
                b = c.rd(bits(w, 16, 13)) if name == "BR" else bits(w, 16, 9)
                take = [a == b, a != b, a < b, a >= b][bits(w, 22, 21)]
            if take:
                pc_next = bits(w, 8, 0)

        c.pc = pc_next
        c.busy = cost
        c.pending = done

    def _stall(self, c):
        """The instruction waits (SEND to a full queue, RECV from an empty one): retry next cycle.
        Simplification: its side-set is applied when it finishes, not in its first cycle as in
        the RTL; the random test does not combine side-set with stalling instructions."""
        c.busy = 1
        c.pending = None
