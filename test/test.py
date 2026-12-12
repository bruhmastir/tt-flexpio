# SPDX-FileCopyrightText: © 2024 Tiny Tapeout
# SPDX-License-Identifier: Apache-2.0
#
# FlexPIO v3 cocotb tests. They use ONLY the top-level pins, never internal signal names, so the
# same tests run on the RTL and on the gate-level netlist (GATES=yes). Everything goes through the
# SPI host port (ui[7] CS_N, ui[6] SCK, ui[5] SDI, uo[7] SDO), as on the real board.
#
# The v2 tests are kept in legacy_v2_test.py (not run) as the reference for porting (v3 step 5).

import os
import random
import re
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, Edge, First, Timer
from cocotb.utils import get_sim_time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "assembling"))
sys.path.insert(0, os.path.join(HERE, "model"))
from assembler import assemble  # noqa: E402
from flexpio_model import Chip  # noqa: E402

HALF = 4          # SCK half period in clocks: SCK = f / 8
DM_BYTES = 1024 if os.environ.get("DM_AW") == "10" else 2048   # as project.v (2 KB); make DM_AW=10: 1 KB


class Host:
    """The SPI host: the commands of the v3 host port (docs/design-notes.md, v3 "Host port")."""

    def __init__(self, dut):
        self.dut = dut
        self.ui = 0x80          # CS_N high; ui[4:0] are the cores' inputs (set_ui)

    def _drive(self):
        self.dut.ui_in.value = self.ui

    # Pad helpers (same names as the v2 tests' Host, so their device models port unchanged)
    uio = 0

    def pad_bit(self, pin):
        return pad(self.dut, pin)

    def set_uio(self, v):
        self.uio = v & 0xFF
        self.dut.uio_in.value = self.uio

    def set_uio_bit(self, pin, v):
        self.set_uio((self.uio & ~(1 << pin)) | ((v & 1) << pin))

    def set_ui(self, v):
        self.ui = (self.ui & 0xE0) | (v & 0x1F)
        self._drive()

    async def xfer(self, out_bytes, n_in=0, until_marker=False, max_wait=64):
        """One transaction: send out_bytes, then clock n_in more bytes (sending 0). With until_marker,
        first skip wait bytes (0x00) up to the 0x01 marker. Returns (status, bytes read)."""
        d = self.dut
        self.ui &= ~0x80; self._drive()
        await ClockCycles(d.clk, HALF)
        got = []

        async def byte(v):
            r = 0
            for i in range(7, -1, -1):
                self.ui = (self.ui & ~0x20) | (((v >> i) & 1) << 5); self._drive()
                await ClockCycles(d.clk, HALF)
                r = (r << 1) | ((int(d.uo_out.value) >> 7) & 1)   # sample SDO at the rising edge
                self.ui |= 0x40; self._drive()
                await ClockCycles(d.clk, HALF)
                self.ui &= ~0x40; self._drive()
            return r

        for v in out_bytes:
            got.append(await byte(v))
        status = got[0] if got else None
        data = []
        if until_marker:
            for _ in range(max_wait):
                b = await byte(0)
                if b == 0x01:
                    break
                assert b == 0x00, f"expected a wait byte or the marker, got {b:#04x}"
            else:
                raise AssertionError("no marker")
        for _ in range(n_in):
            data.append(await byte(0))
        await ClockCycles(d.clk, HALF)
        self.ui |= 0x80; self._drive()
        await ClockCycles(d.clk, 2 * HALF)
        return status, data

    async def id(self):
        return (await self.xfer([0x9F], 4))[1]

    async def write_imem(self, core, addr, words):
        b = [0x02, core, addr >> 8, addr & 0xFF]
        for w in words:
            b += [(w >> 24) & 0xFF, (w >> 16) & 0xFF, (w >> 8) & 0xFF, w & 0xFF]
        await self.xfer(b)
        await ClockCycles(self.dut.clk, 4)

    async def write_dmem(self, addr, data):
        await self.xfer([0x12, addr >> 8, addr & 0xFF] + list(data))
        await ClockCycles(self.dut.clk, 4)

    async def read_dmem(self, addr, n):
        return (await self.xfer([0x13, addr >> 8, addr & 0xFF], n, until_marker=True))[1]

    async def write_cfg(self, reg, data):
        await self.xfer([0x22, reg] + list(data))

    async def read_imem(self, core, addr, n):
        b = (await self.xfer([0x03, core, addr >> 8, addr & 0xFF], 4 * n, until_marker=True))[1]
        return [(b[4 * i] << 24) | (b[4 * i + 1] << 16) | (b[4 * i + 2] << 8) | b[4 * i + 3] for i in range(n)]

    async def step(self, mask=1):
        await self.xfer([0x33, mask])

    async def push(self, core, data):
        await self.xfer([0x40, core] + list(data))

    async def status4(self):
        return (await self.xfer([0x60], 4))[1]

    async def read_cfg(self, reg, n=1):
        return (await self.xfer([0x23, reg], n))[1]

    async def halt(self, mask=3):
        await self.xfer([0x30, mask])

    async def run(self, mask=3):
        await self.xfer([0x31, mask])

    async def restart(self, mask=3):
        await self.xfer([0x32, mask])

    async def status(self):
        return (await self.xfer([0x00]))[0]

    async def peek(self, core):
        b = (await self.xfer([0x50, core], 41))[1]
        pc = (b[0] << 8) | b[1]
        regs = [(b[2 + 2 * i] << 8) | b[3 + 2 * i] for i in range(16)]
        return {"pc": pc, "regs": regs, "status": b[34:38], "pins": b[38:41]}

    async def load(self, core, src_or_words, addr=0):
        words = assemble(src_or_words) if isinstance(src_or_words, str) else src_or_words
        await self.write_imem(core, addr, words)
        return words


async def setup(dut):
    clock = Clock(dut.clk, 10, unit="ns")
    cocotb.start_soon(clock.start())
    dut.ena.value = 1
    dut.ui_in.value = 0x80
    dut.uio_in.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 5)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 5)
    return Host(dut)


async def wait_pc(h, core, pc, max_polls=200):
    """Poll PEEK until the core sits at pc (an end loop)."""
    for _ in range(max_polls):
        p = await h.peek(core)
        if p["pc"] == pc:
            return p
    raise AssertionError(f"core {core} never reached pc {pc} (last {p['pc']})")


@cocotb.test()
async def test_id_and_status(dut):
    h = await setup(dut)
    assert await h.id() == [ord("F"), ord("X"), 3, 1]
    assert await h.status() == 0x03, "both cores halted after reset"
    assert await h.read_cfg(0x00, 7) == [0x00, 0xFF, 0x00, 0x7F, 0x00, 0x00, 0x00], "all pins free"


@cocotb.test()
async def test_dmem_host(dut):
    h = await setup(dut)
    data = [random.Random(3).randrange(256) for _ in range(40)]
    await h.write_dmem(0x3F0, data[:16])          # wraps at 1024
    await h.write_dmem(0x100, data)
    assert await h.read_dmem(0x100, 40) == data
    assert await h.read_dmem(0x3F0, 16) == data[:16]
    assert await h.read_dmem(0x000, 0) == []


ALU_PROG = """
        LDI   R1, 0x1234
        LDI   R2, 0x00F0
        ADD   R3, R1, R2
        SUB   R4, R1, -2
        XOR   R5, R1, R2
        ROL   R6, R1, 4
        ROR   R7, R1, R2           ; by R2 & 15 = 0
        SWAP  R8, R1
        BREV  R9, R1
        BREVB R10, R1
        PAR   R11, R1
        SHR   R12, R1, 3
        NOT   R13, R2
        LDI   R14, 5
loop:   ADD   R15, R15, 7
        DJNZ  R14, loop
        BR    NE, R15, 35, bad
        BRBIT R1, 12, 1, good
bad:    LDI   R2, 0xDEAD
good:   CALL  sub
end:    JMP   end
sub:    OR    R2, R2, 0x30F
        RET
"""


@cocotb.test()
async def test_alu_branches_against_model(dut):
    h = await setup(dut)
    words = await h.load(0, ALU_PROG)
    await h.run(1)
    end = words.index(assemble("end: JMP end")[0]) if False else 20
    p = await wait_pc(h, 0, end)
    ch = Chip(1, DM_BYTES)
    ch.write_imem(0, 0, words)
    ch.restart()
    ch.run_until(lambda: ch.cores[0].pc == end and ch.cores[0].busy == 0, 1000)
    assert p["regs"] == ch.cores[0].r, (
        [f"R{i}: chip {a:04x} model {b:04x}" for i, (a, b) in enumerate(zip(p["regs"], ch.cores[0].r)) if a != b])


@cocotb.test()
async def test_memory_two_cores(dut):
    h = await setup(dut)
    await h.write_dmem(0, [0] * 8)
    await h.write_dmem(0x200, [0] * 16)          # memories start unknown (X in simulation)
    await h.load(0, """
        LDI   R1, 0xBEEF
        STORE.W R1, [0x200]
        LDI   R2, 0x55
        STORE R2, [0x203]
        LDI   R3, 0x204
        STORE R2, [R3]+
        STORE R2, [R3]+
        LOAD.W R4, [0x200]
        LOAD  R5, [0x203]
        LDI   R6, 1
        STORE R6, [2]               ; flag for core 1
end:    JMP   end
    """)
    await h.load(1, """
        LDI   R5, 2
poll:   LOAD  R4, [R5]
        BR    EQ, R4, 0, poll
        LOAD.W R1, [0x202]
        LOAD.W R2, [0x204]
        LOAD  R3, [0x1FF + R5]      ; 0x201
end:    JMP   end
    """)
    await h.run(3)
    p0 = await wait_pc(h, 0, 11)
    p1 = await wait_pc(h, 1, 6)
    assert p0["regs"][4] == 0xBEEF and p0["regs"][5] == 0x55 and p0["regs"][3] == 0x206
    assert p1["regs"][1] == 0x5500 and p1["regs"][2] == 0x5555 and p1["regs"][3] == 0xBE
    assert await h.read_dmem(0x200, 6) == [0xEF, 0xBE, 0x00, 0x55, 0x55, 0x55]


@cocotb.test()
async def test_pins_owners_and_sideset(dut):
    h = await setup(dut)
    await h.write_cfg(0x04, [0x00, 0x08])          # side-set base: core 0 uio0, core 1 uo0
    await h.load(0, """
        PINOWN R1, UIO, CLAIM, 0x0F
        OUT_I  UIO, 0b1010, 0b1111
        OUT_I  UIO, 0xFF, 0xF0          ; not mine: skipped, pin fault
        NOP SIDE 1                      ; uio0 = 1, uio1 = 0
end:    JMP end
    """)
    await h.load(1, """
        PINOWN R1, UIO, CLAIM, 0xFF     ; only 4-7 are free
        PINOWN R2, UO, CLAIM, 0x7F
        OUT_P  R1, UIO, R1              ; uio 7:4 = 1
        OUT_I  UO, 0x55, 0x7F SIDE 2    ; uo = 0x55, then side-set uo0 = 0, uo1 = 1 wins
end:    JMP end
    """)
    await h.run(1)
    await wait_pc(h, 0, 4)
    await h.run(2)
    p1 = await wait_pc(h, 1, 4)
    assert p1["regs"][1] == 0xF0 and p1["regs"][2] == 0x7F
    await ClockCycles(dut.clk, 4)
    assert int(dut.uio_oe.value) == 0xFF
    assert int(dut.uio_out.value) == 0xF0 | 0b1001
    assert int(dut.uo_out.value) & 0x7F == 0x56
    flags = (await h.read_cfg(0x06))[0]
    assert flags == 0b000010, f"core 0 pin fault only, got {flags:#04x}"
    await h.write_cfg(0x06, [0xFF])
    assert (await h.read_cfg(0x06))[0] == 0
    # halting core 1 releases its uio pins, keeps uo
    await h.halt(2)
    await ClockCycles(dut.clk, 4)
    assert int(dut.uio_oe.value) == 0x0F and int(dut.uo_out.value) & 0x7F == 0x56


@cocotb.test()
async def test_cstore_hot_swap(dut):
    h = await setup(dut)
    await h.write_cfg(0x00, [0x00, 0xF0])          # host gives uio 3:0 to core 0
    patch = assemble("OUT_I UIO, 0b0110, 0b1111")[0]
    await h.load(0, """
        OUT_I UIO, 0b0001, 0b1111
spin:   JMP spin                        ; core 1 overwrites this word with the OUT_I
done:   JMP done
    """)
    await h.load(1, f"""
        DELAY 50
        LDI   R1, 1
        LDI   R2, {patch >> 16}
        LDI   R3, {patch & 0xFFFF}
        CSTORE 0, R1, R2, R3            ; core 0, word 1 = the OUT_I
end:    JMP   end
    """)
    await h.run(3)
    await ClockCycles(dut.clk, 20)
    assert int(dut.uio_out.value) & 0xF == 0b0001
    await wait_pc(h, 1, 5)
    await ClockCycles(dut.clk, 10)
    assert int(dut.uio_out.value) & 0xF == 0b0110


@cocotb.test()
async def test_halt_resume_restart(dut):
    h = await setup(dut)
    await h.load(0, """
loop:   ADD R1, R1, 1
        JMP loop
    """)
    await h.run(1)
    await ClockCycles(dut.clk, 100)
    await h.halt(1)
    a = (await h.peek(0))["regs"][1]
    await ClockCycles(dut.clk, 100)
    assert (await h.peek(0))["regs"][1] == a, "halted: no progress"
    await h.run(1)
    await ClockCycles(dut.clk, 30)
    await h.halt(1)
    b = (await h.peek(0))["regs"][1]
    assert b > a
    await h.restart(1)
    await h.halt(1)
    p = await h.peek(0)
    assert p["pc"] <= 1


@cocotb.test()
async def test_read_imem(dut):
    h = await setup(dut)
    w0 = [0x12345678, 0x9ABCDEF0, 0x0F1E2D3C, 0xFFFFFFFF, 0x00000000]
    w1 = [0xA5A55A5A, 0x01020304, 0xDEADBEEF]
    await h.write_imem(0, 0x1FD, w0[:3])          # across the end of memory: wraps to 0
    await h.write_imem(0, 0x000, w0[3:])
    await h.write_imem(1, 0x040, w1)
    assert await h.read_imem(0, 0x1FD, 3) == w0[:3]
    assert await h.read_imem(0, 0x000, 2) == w0[3:]
    assert await h.read_imem(1, 0x040, 3) == w1
    assert await h.read_imem(1, 0x041, 1) == w1[1:2]
    # while core 0 runs (port A fetch every cycle), its port B reads still work
    words = await h.load(0, """
loop:   ADD R1, R1, 1
        JMP loop
    """)
    await h.run(1)
    assert await h.read_imem(0, 0, len(words)) == words
    await h.halt(1)


@cocotb.test()
async def test_step(dut):
    h = await setup(dut)
    await h.load(0, """
        ADD R1, R1, 1
        ADD R1, R1, 2
        DELAY 20
        ADD R1, R1, 4
        ADD R2, R2, 1
        JMP 0
    """)
    p = await h.peek(0)
    assert p["pc"] == 0 and p["regs"][1] == 0
    expect = [(1, 1), (2, 3), (3, 3), (4, 7), (5, 7)]
    for pc, r1 in expect:
        await h.step(1)
        await ClockCycles(dut.clk, 60)             # longer than the DELAY: exactly one instruction
        p = await h.peek(0)
        assert (p["pc"], p["regs"][1]) == (pc, r1), (pc, r1, p["pc"], p["regs"][1])
    assert p["regs"][2] == 1
    await h.load(1, """
        ADD R3, R3, 1
        JMP 0
    """)
    await h.step(2)                                # STEP core 1 alone: core 0 stays put
    await ClockCycles(dut.clk, 20)
    assert (await h.peek(0))["pc"] == 5
    p1 = await h.peek(1)
    assert (p1["pc"], p1["regs"][3]) == (1, 1)
    assert (await h.status()) & 3 == 3, "both cores still halted"
    await h.run(1)                                 # and RUN continues normally after stepping
    await ClockCycles(dut.clk, 100)
    await h.halt(1)
    assert (await h.peek(0))["regs"][2] > 1


@cocotb.test()
async def test_dbg_view(dut):
    h = await setup(dut)
    await h.load(0, """
        ADD R1, R1, 1
        ADD R1, R1, 1
        ADD R1, R1, 1
        CALL sub
        JMP 3
sub:    DELAY 200
        RET
    """)
    assert await h.read_cfg(0x08) == [0x00]
    await h.write_cfg(0x08, [0x01])                 # core 0, PC view
    assert await h.read_cfg(0x08) == [0x01]
    for _ in range(3):
        await h.step(1)
    await ClockCycles(dut.clk, 10)
    assert int(dut.uo_out.value) & 0x7F == 3
    await h.write_cfg(0x08, [0x02])                 # PC high, stack depth, halted, stalled
    await ClockCycles(dut.clk, 10)
    assert int(dut.uo_out.value) & 0x7F == 0b00_000_1_0
    await h.run(1)
    await ClockCycles(dut.clk, 60)                  # inside the DELAY in sub: depth 1, stalled
    assert int(dut.uo_out.value) & 0x7F == 0b00_001_0_1
    await h.write_cfg(0x08, [0x03])                 # status view: stalled + DELAY
    await ClockCycles(dut.clk, 10)
    v = int(dut.uo_out.value) & 0x7F
    assert v & 0x40 and v & 0x10, f"{v:#09b}"
    await h.write_cfg(0x08, [0x81])                 # core 1 (halted at 0): PC 0
    await ClockCycles(dut.clk, 10)
    assert int(dut.uo_out.value) & 0x7F == 0
    await h.write_cfg(0x08, [0x00])                 # off: back to the pins (all low, nothing owned)
    await ClockCycles(dut.clk, 10)
    assert int(dut.uo_out.value) & 0x7F == 0


@cocotb.test()
async def test_jmpr_brq(dut):
    h = await setup(dut)
    # core 0: a jump table on R1 (0..3), then BRQ ROOM / MSG against core 1's mailbox
    await h.load(0, """
        LDI R1, 2
        JMPR R1, tab
tab:    JMP c0
        JMP c1
        JMP c2
        JMP c3
c0:     LDI R2, 10
        JMP q
c1:     LDI R2, 11
        JMP q
c2:     LDI R2, 12
        JMP q
c3:     LDI R2, 13
q:      LDI R4, 0
fill:   BRQ ROOM, 1, more
        JMP full
more:   SEND 1, R2
        ADD R4, R4, 1
        JMP fill
full:   BRQ MSG, 1, got
        JMP full
got:    RECV R5, 1
        BRQ HDATA, 0, bad                 ; no host data
        BRQ HROOM, 0, ok                  ; the empty FIFO to the host has room
        JMP bad
ok:     BRQ ROOM, 5, bad                  ; no core 5: no queue, never room
        BRQ ROOM, 0, bad                  ; nor to itself
        BRQ MSG, 5, bad
        LDI R6, 1
end:    JMP end
bad:    LDI R6, 99
        JMP bad
    """)
    await h.load(1, """
w:      BRQ MSG, 0, r
        JMP w
r:      LDI R7, 3
        DELAY 50
        SEND 0, R7
e:      JMP e
    """)
    await h.run(1)
    await ClockCycles(dut.clk, 200)
    p = await h.peek(0)
    assert p["regs"][2] == 12, "JMPR R1=2 picks the third entry"
    assert p["regs"][4] == 2, "BRQ ROOM let exactly 2 SENDs through (2-deep queue, core 1 halted)"
    assert p["regs"][5] == 0 and p["regs"][6] == 0, "no message yet: still in the MSG loop"
    await h.run(2)
    await ClockCycles(dut.clk, 300)
    p = await h.peek(0)
    assert (p["regs"][5], p["regs"][6]) == (3, 1), p["regs"]


@cocotb.test()
async def test_write_protect(dut):
    h = await setup(dut)
    assert await h.read_cfg(0x07) == [0xFF]
    await h.write_dmem(0x000, [0] * 4)
    await h.write_dmem(0x200, [0] * 4)
    await h.write_dmem(0x400, [0] * 4)
    await h.write_cfg(0x07, [0b1111_1011])          # core 0 may not write quarter 2 (0x400-0x5FF)
    await h.load(0, """
        LDI R1, 0x1234
        LDI R3, 0x400
        STORE.W R1, [0x000]
        STORE.W R1, [0x200]
        STORE.W R1, [R3]
        LOAD.W R2, [R3]
end:    JMP end
    """)
    await h.load(1, """
        LDI R1, 0x5678
        LDI R3, 0x402
        STORE.W R1, [R3]
end:    JMP end
    """)
    await h.run(3)
    await ClockCycles(dut.clk, 100)
    assert await h.read_dmem(0x000, 2) == [0x34, 0x12]
    assert await h.read_dmem(0x200, 2) == [0x34, 0x12]
    assert await h.read_dmem(0x400, 4) == [0, 0, 0x78, 0x56], "core 0 blocked, core 1 allowed"
    assert (await h.peek(0))["regs"][2] == 0
    assert await h.read_cfg(0x06) == [0b0000_0100], "core 0's write-protect fault only"
    await h.write_cfg(0x06, [0xFF])
    assert await h.read_cfg(0x06) == [0]
    await h.write_dmem(0x404, [0xAB])               # the host is never write-protected
    assert await h.read_dmem(0x404, 1) == [0xAB]


async def pop_all(h, core, n=255):
    """POP: the count byte, then that many bytes, in one transaction."""
    _, b = await h.xfer([0x41, core, n], 1 + 8)
    return b[1:1 + b[0]]


@cocotb.test()
async def test_host_fifos(dut):
    h = await setup(dut)
    # core 0 echoes host bytes + 1 back to the host; core 1 counts and reports with FSTAT
    await h.load(0, """
loop:   PULL R1
        ADD R1, R1, 1
        PUSH R1
        JMP loop
    """)
    await h.load(1, """
        LDI R1, 0x41
        LDI R2, 10
fill:   BRQ HROOM, 0, more
        JMP full
more:   PUSH R1
        ADD R1, R1, 1
        DJNZ R2, fill
full:   FSTAT R3, OUT
        FSTAT R4, IN
        IRQ
w:      BRQ HDATA, 0, got
        JMP w
got:    FSTAT R5, IN
        PULL R6
        PULL R7
end:    JMP end
    """)
    assert await pop_all(h, 0) == [], "empty: count 0"
    await h.run(3)
    await h.push(0, [1, 2, 3, 0xFE])
    await ClockCycles(dut.clk, 100)
    assert await pop_all(h, 0, 2) == [2, 3], "max count 2"
    assert await pop_all(h, 0) == [4, 0xFF]
    # core 1 filled its FIFO to the top (8 of 10) and stalls on nothing (BRQ HROOM)
    await ClockCycles(dut.clk, 100)
    p = await h.peek(1)
    assert (p["regs"][3], p["regs"][4]) == (0, 0), "FSTAT OUT: no room left; IN: nothing from host"
    st = await h.status4()
    assert st[0] == 0 and st[1] == 0b10 and st[2] == 0x80, st      # running, core 1 IRQ, levels {8, 0}
    assert (await h.status4())[1] == 0, "STATUS cleared the IRQ flags"
    assert await pop_all(h, 1) == list(range(0x41, 0x49))
    await h.push(1, [7, 8, 9])
    await ClockCycles(dut.clk, 60)
    p = await h.peek(1)
    # FSTAT IN ran as soon as the first byte arrived (an SPI byte takes ~100 clocks)
    assert (p["regs"][5], p["regs"][6], p["regs"][7]) == (1, 7, 8), p["regs"]
    # overflow: core 1 is no longer pulling; 1 byte left + 8 more = 9 > 8, the last is dropped
    await h.push(1, list(range(8)))
    assert await h.read_cfg(0x06) == [0x80], "HOST_OVERRUN"
    await h.write_cfg(0x06, [0xFF])
    # IRQ pin: uo[7] while CS_N = 1; enable core 0's level >= 2
    await h.halt(1)
    await h.write_cfg(0x09, [0x24])
    assert (int(dut.uo_out.value) >> 7) & 1 == 0
    await h.run(1)
    await h.push(0, [10, 20])
    await ClockCycles(dut.clk, 60)
    assert (int(dut.uo_out.value) >> 7) & 1 == 1, "core 0's FIFO holds 2 bytes"
    assert await pop_all(h, 0) == [11, 21]
    await ClockCycles(dut.clk, 5)
    assert (int(dut.uo_out.value) >> 7) & 1 == 0
    # RESTART empties the core's FIFOs
    await h.push(0, [1])
    await h.halt(1)
    await h.push(0, [5, 6])
    await h.restart(1)
    await h.halt(1)
    assert await pop_all(h, 0) == []


def crc_config(poly, width, refl, init_ones):
    """The CRC unit's (polynomial, start value), aligned as crc_unit.v describes."""
    mask = (1 << width) - 1
    if refl:
        return int(f"{poly:0{width}b}"[::-1], 2), (mask if init_ones else 0)
    return poly << (32 - width), ((mask << (32 - width)) if init_ones else 0)


def crc_setup(poly, width, refl, init_ones):
    """Assembly that loads the core's CRC configuration (uses R12-R13)."""
    p, i = crc_config(poly, width, refl, init_ones)
    return f"""
        LDI R12, {p >> 16}
        LDI R13, {p & 0xFFFF}
        CRCCFG R12, R13, POLY
        LDI R12, {i >> 16}
        LDI R13, {i & 0xFFFF}
        CRCCFG R12, R13, INIT
        CRCRD R0, L, CLR
"""


@cocotb.test()
async def test_crc_unit(dut):
    """Standard check values of "123456789" for the CRCs the helper is meant for."""
    h = await setup(dut)
    await h.write_dmem(0x100, list(b"123456789"))
    prog = """{cfgasm}
        LDI R4, 0x100
        LDI R5, 9
l:      LOAD R1, [R4]+
        CRC R1, 8{order}
        DJNZ R5, l
        CRCRD R2, L
        CRCRD R3, H, CLR
        CRCRD R6, L
end:    JMP end
    """
    cases = [  # name, poly, width, reflected, init ones, final XOR, check
        ("CRC-16/ARC", 0x8005, 16, True, False, False, 0xBB3D),
        ("CRC-16/USB", 0x8005, 16, True, True, True, 0xB4C8),
        ("CRC-8/MAXIM", 0x31, 8, True, False, False, 0xA1),
        ("CRC-32", 0x04C11DB7, 32, True, True, True, 0xCBF43926),
        ("CRC-16/CCITT-FALSE", 0x1021, 16, False, True, False, 0x29B1),
        ("CRC-8/SMBUS", 0x07, 8, False, False, False, 0xF4),
        ("CRC-5/USB", 0x05, 5, True, True, True, 0x19),
    ]
    for k, (name, poly, width, refl, ones, xout, check) in enumerate(cases):
        await h.halt(1)
        # the first case uses the reset configuration (CRC-16/ARC) without CRCCFG
        cfgasm = "" if k == 0 else crc_setup(poly, width, refl, ones)
        await h.load(0, prog.format(cfgasm=cfgasm, order=", LSB" if refl else ""))
        await h.restart(1)                         # RESTART puts the CRC at its start value
        await ClockCycles(dut.clk, 400)
        await h.halt(1)
        r = (await h.peek(0))["regs"]
        raw = (r[3] << 16) | r[2]
        mask = (1 << width) - 1
        v = (raw & mask) if refl else (raw >> (32 - width))
        if xout:
            v ^= mask
        assert v == check, f"{name}: {v:#x} != {check:#x}"
        assert r[6] == crc_config(poly, width, refl, ones)[1] & 0xFFFF, f"{name}: CLR restarts the CRC"


@cocotb.test()
async def test_crc_feed_overlap(dut):
    """A CRC instruction while a chained OUT_S feeds the same CRC (SERMODE CRC): no bit is lost.
    OUT_S sends LSB first, so the feed shifts as reflected; with polynomial 0x80000000 (reflected)
    and start value 0 the register is then a plain shift register of the bits that went in, so 8 serial 1s and 16 instruction 0s must leave exactly eight 1s, in
    whatever order they went in (until 2026-12-12 a fed bit was dropped while the CRC shifted)."""
    h = await setup(dut)
    await h.write_cfg(0x00, [0x00, 0xFE])          # uio0 to core 0
    for rate in (2, 3, 4):
        await h.halt(1)
        await h.load(0, f"""
        LDI R12, 0x8000
        LDI R13, 0
        CRCCFG R12, R13, POLY
        CRCCFG R13, R13, INIT
        CRCRD R0, L, CLR
        PINOWN R5, UIO, CLAIM, 0x01
        RATE {rate}
        SERMODE PLAIN, CRC, CHAIN
        LDI R3, 0xFF
        OUT_S R3, 0, 8, PAIR 0
        CRC R0, 16, LSB
        DELAY 60
        CRCRD R1, L
        CRCRD R2, H
end:    JMP end
        """)
        await h.restart(1)
        await ClockCycles(dut.clk, 300)
        r = (await h.peek(0))["regs"]
        v = (r[2] << 16) | r[1]
        assert bin(v).count("1") == 8, f"RATE {rate}: {v:#010x} holds {bin(v).count('1')} of the 8 serial 1s"
        assert (v & 0xFF000000) != 0xFF000000 and (v & 0xFF00) != 0xFF00, f"RATE {rate}: {v:#010x}: no overlap"


@cocotb.test()
async def test_mailbox_16bit(dut):
    h = await setup(dut)
    await h.load(0, """
        LDI  R1, 0xA55A
        SEND 1, R1
        LDI  R1, 0x1234
        SEND 1, R1
        SEND 1, R1                  ; waits: the queue holds 2
        MBOX R2, OUT
end:    JMP end
    """)
    await h.load(1, """
        DELAY 200
        RECV R1, 0
        RECV R2, 0
        RECV R3, 0
        MBOX R4, IN
end:    JMP end
    """)
    await h.run(3)
    p1 = await wait_pc(h, 1, 5)
    assert p1["regs"][1:4] == [0xA55A, 0x1234, 0x1234] and p1["regs"][4] == 0


@cocotb.test()
async def test_serial_spi_modes(dut):
    """OUT_S on uio0 with the clock on uio1 in all 4 SPI modes; IN_S reads uio2 (looped to uio0)."""
    h = await setup(dut)
    await h.write_cfg(0x00, [0x00, 0xF8])          # uio 2:0 to core 0
    for mode in range(4):
        cpol, cpha = mode >> 1, mode & 1
        flags = "MSB, CLK 1" + (", CPOL" if cpol else "") + (", CPHA" if cpha else "")
        words = await h.load(0, f"""
        OUT_I UIO, {cpol << 1}, 0b011   ; clock idle level
        DELAY 60                        ; let the test start watching
        RATE  8
        LDI   R1, 0xA5C3
        OUT_S R1, 0, 16, {flags}
        IN_S  R2, 2, 8, MSB
end:    JMP end
        """)
        await h.restart(1)
        # sample the data line at each "sample" edge: CPHA 0 -> leading edge, CPHA 1 -> trailing edge
        samples = []
        lead = 1 - cpol                    # level of the clock after a leading edge
        prev = cpol
        for _ in range(16 * 8 + 100):
            await ClockCycles(dut.clk, 1)
            v = int(dut.uio_out.value)
            c = (v >> 1) & 1
            if c != prev:
                is_lead = c == lead
                if is_lead != bool(cpha):
                    samples.append(v & 1)
                prev = c
        got = int("".join(map(str, samples[:16])), 2) if len(samples) >= 16 else None
        assert got == 0xA5C3, f"mode {mode}: {samples}"


@cocotb.test()
async def test_wait_timeout_and_inputs(dut):
    h = await setup(dut)
    await h.load(0, """
        RATE  10
        LDI   R3, 5
        WAIT  UI, 0x01, 0x01, R3        ; ui0 stays low: times out, R3 = 0
        LDI   R4, 50
        WAIT  UI, 0x02, 0x02, R4        ; ui1 goes high: R4 > 0
        IN_P  R5, UI, 0x1F
end:    JMP end
    """)
    await h.run(1)
    await ClockCycles(dut.clk, 300)
    h.set_ui(0x02)
    p = await wait_pc(h, 0, 6)
    assert p["regs"][3] == 0 and 0 < p["regs"][4] < 50 and p["regs"][5] == 0x02


# ---------------------------------------------------------------- constrained random vs the model
def random_program(rng, core, n=60):
    """Straight-line random code with forward branches; no pins, its own memory region."""
    lines = []
    for r in range(1, 16):
        lines.append(f"LDI R{r}, {rng.randrange(65536)}")
    base = 0x100 + core * 0x100
    labels = 0
    for i in range(n):
        k = rng.randrange(11)
        rd, ra, rb = rng.randrange(1, 16), rng.randrange(16), rng.randrange(16)
        if k < 3:
            op = rng.choice(["ADD", "SUB", "AND", "OR", "XOR", "SHL", "SHR", "ROL", "ROR"])
            if rng.random() < 0.5:
                imm = rng.randrange(16) if op in ("SHL", "SHR", "ROL", "ROR") else rng.randrange(-1024, 1024)
                lines.append(f"{op} R{rd}, R{ra}, {imm}")
            else:
                lines.append(f"{op} R{rd}, R{ra}, R{rb}")
        elif k == 3:
            lines.append(f"{rng.choice(['NOT', 'SWAP', 'BREV', 'BREVB', 'PAR'])} R{rd}, R{ra}")
        elif k == 4:
            lines.append(f"MOV R{rd}, R{ra}")
        elif k == 5:
            w = rng.random() < 0.5
            lines.append(f"STORE{'.W' if w else ''} R{ra}, [{base + rng.randrange(0, 200, 2)}]")
        elif k == 6:
            w = rng.random() < 0.5
            lines.append(f"LOAD{'.W' if w else ''} R{rd}, [{base + rng.randrange(0, 200, 2)}]")
        elif k == 7:
            labels += 1
            c = rng.choice(["EQ", "NE", "LT", "GE"])
            other = f"R{rb}" if rng.random() < 0.5 else str(rng.randrange(256))
            lines.append(f"BR {c}, R{ra}, {other}, f{labels}")
            lines.append(f"ADD R{rd}, R{rd}, 1")
            lines.append(f"f{labels}:")
        elif k == 8:
            labels += 1
            lines.append(f"BRBIT R{ra}, {rng.randrange(16)}, {rng.randrange(2)}, f{labels}")
            lines.append(f"XOR R{rd}, R{rd}, R{ra}")
            lines.append(f"f{labels}:")
        elif k == 9:
            labels += 1                                  # JMPR into a run of ADDs: skips Rt of them
            rt = rng.choice([r for r in range(1, 16) if r != rd])
            lines.append(f"AND R{rt}, R{ra}, 3")
            lines.append(f"JMPR R{rt}, t{labels}")
            lines.append(f"t{labels}:")
            lines += [f"ADD R{rd}, R{rd}, {1 << j}" for j in range(4)]
        else:
            lines.append(f"LDI R{rd}, {rng.randrange(65536)}")
    lines.append("end: JMP end")
    return "\n".join(lines)


@cocotb.test()
async def test_random_programs(dut):
    seed = int(os.environ.get("RAND_SEED", "1"))
    h = await setup(dut)
    for it in range(3):
        rng = random.Random(seed * 100 + it)
        progs = [assemble(random_program(rng, c)) for c in range(2)]
        init = [rng.randrange(256) for _ in range(512)]
        await h.write_dmem(0x100, init)
        for c in range(2):
            await h.load(c, progs[c])
        await h.restart(3)
        ends = [len(p) - 1 for p in progs]
        ch = Chip(2, DM_BYTES)
        ch.write_dmem(0x100, init)
        for c in range(2):
            ch.write_imem(c, 0, progs[c])
        ch.restart()
        ch.run_until(lambda: all(ch.cores[c].pc == ends[c] and ch.cores[c].busy == 0 for c in range(2)), 5000)
        for c in range(2):
            p = await wait_pc(h, c, ends[c])
            assert p["regs"] == ch.cores[c].r, (it, c, [f"R{i}: chip {a:04x} model {b:04x}"
                                                       for i, (a, b) in enumerate(zip(p["regs"], ch.cores[c].r)) if a != b])
        assert await h.read_dmem(0x100, 512) == list(ch.dmem[0x100:0x300]), it
        await h.halt(3)


@cocotb.test()
async def test_same_cycle_races(dut):
    """Both cores restarted in the same cycle run the same instruction at the same time:
    PINOWN on one free pin (core 0 gets it), CSTORE into one memory (core 0 lands, both flags),
    STOREs to two bytes of one word (merged, no flag), then to one byte (core 0 wins, flag)."""
    h = await setup(dut)
    await h.write_dmem(0x40, [0, 0])
    for c in range(2):
        await h.load(c, f"""
        LDI    R1, {0x1111 * (c + 1)}
        LDI    R2, 9
        LDI    R3, {0x40 + c}
        PINOWN R4, UIO, CLAIM, 0x01
        CSTORE 0, R2, R1, R1          ; both into core 0's word 9
        STORE  R1, [R3]               ; 0x40 / 0x41: one word, two bytes
        STORE  R1, [0x42]             ; the same byte
        DELAY  5
end:    JMP    end
        """)
    await h.restart(3)
    p0 = await wait_pc(h, 0, 8)
    p1 = await wait_pc(h, 1, 8)
    assert p0["regs"][4] == 0x01 and p1["regs"][4] == 0x00, "core 0 gets the pin"
    assert await h.read_dmem(0x40, 3) == [0x11, 0x22, 0x11]
    flags = (await h.read_cfg(0x06))[0]
    assert flags & 0b001001 == 0b001001, f"both collision flags, got {flags:#04x}"


@cocotb.test()
async def test_faults_and_host_owners(dut):
    h = await setup(dut)
    await h.write_cfg(0x04, [0x0F])                # core 0 side-set base uo7 / beyond: faults
    await h.load(0, """
        OUT_I UIO, 0x01, 0x01           ; free pin: fault, nothing driven
        NOP SIDE 3                      ; side-set base 15: fault
end:    JMP end
    """)
    await h.run(1)
    await wait_pc(h, 0, 2)
    assert (await h.read_cfg(0x06))[0] & 0b10 == 0b10
    assert int(dut.uio_oe.value) == 0
    await h.write_cfg(0x06, [0xFF])
    # host gives uo 3:0 to core 1 and uio 7 to core 0, then frees uio 7 again
    await h.write_cfg(0x00, [0x00, 0x7F, 0x0F, 0x70])
    assert await h.read_cfg(0x00, 4) == [0x00, 0x7F, 0x0F, 0x70]
    await h.load(1, """
        PINOWN R1, UO, CLAIM, 0x7F      ; uo 6:4 are free: R1 = 0x7F after
        PINOWN R2, UO, FREE, 0x01       ; R2 = 0x7E
        OUT_I  UO, 0x80, 0x80           ; uo7 is the host's: fault
end:    JMP end
    """)
    await h.run(2)
    p = await wait_pc(h, 1, 3)
    assert p["regs"][1] == 0x7F and p["regs"][2] == 0x7E
    assert (await h.read_cfg(0x06))[0] == 0b010000
    assert await h.read_cfg(0x02, 2) == [0x7F, 0x01]     # a freed pin keeps its last owner bit; the free bit rules


@cocotb.test()
async def test_host_patches_running_core(dut):
    h = await setup(dut)
    await h.write_cfg(0x00, [0x00, 0xFE])          # uio0 to core 0
    await h.load(0, """
loop:   OUT_I UIO, 0, 1
        JMP loop
    """)
    await h.run(1)
    await ClockCycles(dut.clk, 50)
    assert int(dut.uio_out.value) & 1 == 0
    await h.write_imem(0, 0, assemble("OUT_I UIO, 1, 1"))   # while it runs
    await ClockCycles(dut.clk, 20)
    assert int(dut.uio_out.value) & 1 == 1


# ---------------------------------------------------------------- example programs (test/assembling)
ASM_DIR = os.path.join(HERE, "assembling")
UART_BIT = 60e6 / 115200       # 520.8 clocks per bit


def assemble_file(name):
    with open(os.path.join(ASM_DIR, name)) as f:
        return assemble(f.read())


def label_addr(name, label):
    """Word address of a label in an example program (the words assembled before it)."""
    sym = {}
    with open(os.path.join(ASM_DIR, name)) as f:
        assemble(f.read(), sym)
    return sym[label.upper()]


def pad(dut, pin):
    """uio pin as the outside sees it: '0', '1' or 'z'."""
    if not (int(dut.uio_oe.value) >> pin) & 1:
        return "z"
    return "1" if (int(dut.uio_out.value) >> pin) & 1 else "0"


async def record(dut, pin, store, stop):
    while not stop[0]:
        await ClockCycles(dut.clk, 1)
        store.append(pad(dut, pin))


def uart_decode(levels, bit=UART_BIT):
    """Software UART receiver: start bit at a falling edge, each bit sampled in its middle."""
    frames, t = [], 0
    while True:
        while t < len(levels) and levels[t] != "0":
            t += 1
        if t + 10 * bit > len(levels):
            return frames
        mid = lambda k: levels[t + int((k + 0.5) * bit)]
        data = sum(1 << k for k in range(8) if mid(k + 1) == "1")
        frames.append((t, mid(0), data, mid(9)))
        t += int(9.5 * bit)


async def uart_send(dut, pin, byte, bit):
    levels = [0] + [(byte >> k) & 1 for k in range(8)] + [1]
    t = 0.0
    for lvl in levels:
        dut.uio_in.value = (int(dut.uio_in.value) & ~(1 << pin)) | (lvl << pin)
        await ClockCycles(dut.clk, round(t + bit) - round(t))
        t += bit


def worst_edge(levels, frames):
    worst = 0.0
    for t0, *_ in frames:
        for t in range(t0 + 1, min(t0 + int(10 * UART_BIT), len(levels))):
            if levels[t] != levels[t - 1]:
                pos = (t - t0) / UART_BIT
                worst = max(worst, abs(pos - round(pos)))
    return worst


@cocotb.test()
async def test_uart_echo(dut):
    """uart_echo.asm: echoes bytes sent at 115200 (and +-2 %) and keeps them for the host."""
    h = await setup(dut)
    dut.uio_in.value = 0x02                           # RX idles high
    await h.load(0, assemble_file("uart_echo.asm"))
    await h.run(1)
    await ClockCycles(dut.clk, 50)
    sends = [(0x55, 1.00), (0x00, 1.00), (0xFF, 1.00), (0xA5, 1.00), (0x3C, 1.02), (0xC3, 0.98)]
    tx, stop = [], [False]
    rec = cocotb.start_soon(record(dut, 0, tx, stop))
    for byte, speed in sends:
        await uart_send(dut, 1, byte, UART_BIT * speed)
        await ClockCycles(dut.clk, int(12 * UART_BIT))
    stop[0] = True
    await rec
    frames = uart_decode(tx)
    assert [f[2] for f in frames] == [b for b, _ in sends]
    assert all(f[1] == "0" and f[3] == "1" for f in frames)
    assert worst_edge(tx, frames) <= 0.02
    assert await h.read_dmem(0x300, len(sends)) == [b for b, _ in sends]


@cocotb.test()
async def test_uart_tx_host_data(dut):
    """uart_tx_host.asm: the host writes two messages into the data memory while the core runs."""
    h = await setup(dut)
    await h.write_dmem(0, [0, 0])
    await h.load(0, assemble_file("uart_tx_host.asm"))
    await h.run(1)
    tx, stop = [], [False]
    rec = cocotb.start_soon(record(dut, 0, tx, stop))
    got = []
    for msg in (b"Hello", b"v3!\x00\xff"):
        await h.write_dmem(2, list(msg))
        await h.write_dmem(0, [len(msg), 0])          # COUNT last
        for _ in range(200):
            if await h.read_dmem(0, 2) == [0, 0]:
                break
            await ClockCycles(dut.clk, 500)
        else:
            raise AssertionError("COUNT never went back to 0")
        got.append(msg)
    await ClockCycles(dut.clk, int(2 * UART_BIT))
    stop[0] = True
    await rec
    frames = uart_decode(tx)
    assert bytes(f[2] for f in frames) == b"".join(got)
    assert all(f[1] == "0" and f[3] == "1" for f in frames)
    assert worst_edge(tx, frames) <= 0.02


# SPI and I2C device models: ported unchanged from the v2 tests (legacy_v2_test.py)
SPI_REPLY = [0xC2, 0x28]


async def spi_slave(h, reply, log, stop):
    """3-wire SPI mode 0 slave. SIO = slave's bit while it drives, else chip pin 0 (z reads as 1).
    SIO is fed back to the chip on pin 2. Logs the command, rising-edge count, contention count."""
    cmd, rises, contention, prev_sck, prev_cs = 0, 0, 0, "0", "1"
    out_bits = [(b >> (7 - k)) & 1 for b in reply for k in range(8)]
    driving, nxt, my_bit = False, 0, 1
    while not stop[0]:
        await ClockCycles(h.dut.clk, 1)
        await Timer(1, unit="ns")
        sck, cs, chip = h.pad_bit(1), h.pad_bit(3), h.pad_bit(0)
        if cs == "1":
            if prev_cs == "0":
                log["cs_rises"] = log.get("cs_rises", 0) + 1
            driving = False
        else:
            if driving and chip != "z":
                contention += 1
            if prev_sck == "0" and sck == "1":
                rises += 1
                if rises <= 8:
                    cmd = (cmd << 1) | (1 if chip == "1" else 0)
            if prev_sck == "1" and sck == "0" and rises >= 8 and nxt < len(out_bits):
                driving, my_bit = True, out_bits[nxt]
                nxt += 1
        sio = my_bit if driving else (0 if chip == "0" else 1)
        h.set_uio_bit(2, sio)
        prev_sck, prev_cs = sck, cs
    log.update(cmd=cmd, rises=rises, contention=contention)


def pads(dut):
    return "".join(pad(dut, p) for p in range(7, -1, -1))


async def run_to_end(h, core, prog, max_polls=400):
    await h.run(1 << core)
    return await wait_pc(h, core, len(prog) - 1, max_polls)


@cocotb.test()
async def test_spi_read(dut):
    h = await setup(dut)
    prog = await h.load(0, assemble_file("spi_read.asm"))
    log, stop = {}, [False]
    slave = cocotb.start_soon(spi_slave(h, SPI_REPLY, log, stop))
    p = await run_to_end(h, 0, prog)
    await ClockCycles(dut.clk, 10)
    stop[0] = True
    await slave
    assert log["cmd"] == 0x9F and log["rises"] == 24 and log["contention"] == 1
    assert log.get("cs_rises", 0) == 1
    assert pads(dut) == "zzzz1z00"
    assert p["regs"][2:4] == SPI_REPLY


async def spi4_slave(h, reply, log, stop):
    cmd, rises, miso_driven, prev_sck, prev_cs, other_clk = 0, 0, 0, "0", "1", 0
    out_bits = [(b >> (7 - k)) & 1 for b in reply for k in range(8)]
    nxt = 0
    while not stop[0]:
        await ClockCycles(h.dut.clk, 1)
        await Timer(1, unit="ns")
        sck, cs, mosi = h.pad_bit(1), h.pad_bit(3), h.pad_bit(0)
        if h.pad_bit(2) != "z":
            miso_driven += 1
        if h.pad_bit(3) == "0" and any(h.pad_bit(p) not in ("0", "z") for p in (4, 5, 6, 7)):
            other_clk += 1
        if cs == "1" and prev_cs == "0":
            log["cs_rises"] = log.get("cs_rises", 0) + 1
        if cs == "0":
            if prev_sck == "0" and sck == "1":
                rises += 1
                if rises <= 8:
                    cmd = (cmd << 1) | (1 if mosi == "1" else 0)
            if prev_sck == "1" and sck == "0" and rises >= 8 and nxt < len(out_bits):
                h.set_uio_bit(2, out_bits[nxt])
                nxt += 1
        prev_sck, prev_cs = sck, cs
    log.update(cmd=cmd, rises=rises, miso_driven=miso_driven, other_clk=other_clk)


@cocotb.test()
async def test_spi_4wire(dut):
    h = await setup(dut)
    prog = await h.load(0, assemble_file("spi_4wire.asm"))
    log, stop = {}, [False]
    slave = cocotb.start_soon(spi4_slave(h, SPI_REPLY, log, stop))
    p = await run_to_end(h, 0, prog)
    await ClockCycles(dut.clk, 10)
    stop[0] = True
    await slave
    assert log["cmd"] == 0x9F and log["rises"] == 24
    assert log["miso_driven"] == 0 and log["other_clk"] == 0 and log.get("cs_rises", 0) == 1
    assert pads(dut) == "zzzz1z00"
    assert p["regs"][2:4] == SPI_REPLY


I2C_ADDR = 0x50
I2C_STRETCH = 300


async def i2c_bus(h, log, stop, stored=0x00):
    dut = h.dut
    s = dict(state="idle", cnt=0, byte=0, nxt=None, sda_low=False, scl_hold=0, stretched=False)
    prev_sda = prev_scl = 1
    t = 0
    t_scl = 0
    while not stop[0]:
        await ClockCycles(dut.clk, 1)
        await Timer(1, unit="ns")
        t += 1
        oe, out = int(dut.uio_oe.value), int(dut.uio_out.value)
        chip_low = lambda p: (oe >> p) & 1 and not (out >> p) & 1
        for p in (0, 1):
            if (oe >> p) & 1 and (out >> p) & 1:
                log["drove_high"] += 1
        if s["scl_hold"] > 0:
            s["scl_hold"] -= 1
        sda = 0 if chip_low(0) or s["sda_low"] else 1
        scl = 0 if chip_low(1) or s["scl_hold"] > 0 else 1
        h.set_uio((h.uio & ~0x03) | (scl << 1) | sda)
        if scl == 1 and prev_scl == 1 and sda != prev_sda:
            if sda == 0:
                log["starts"] += 1
                s.update(state="addr", cnt=0, byte=0, sda_low=False)
            else:
                log["stops"] += 1
                s.update(state="idle", sda_low=False)
        elif scl != prev_scl:
            width = t - t_scl
            if t_scl and log["starts"]:
                log["high" if prev_scl else "low"].append(width)
            t_scl = t
            if scl == 1:
                if s["state"] in ("addr", "write"):
                    s["byte"] = (s["byte"] << 1) | sda
                    s["cnt"] += 1
                elif s["state"] == "master_ack":
                    log["master_nack"] = sda
                    s["state"] = "wait_stop"
            else:
                st = s["state"]
                if st in ("addr", "write") and s["cnt"] == 8:
                    b = s["byte"]
                    if st == "addr":
                        log["addr"].append(b)
                        if b >> 1 != I2C_ADDR:
                            s["state"] = "idle"
                        else:
                            s["nxt"] = "read" if b & 1 else "write"
                    else:
                        log["written"].append(b)
                        stored = b
                        s["nxt"] = "write"
                    if s["state"] != "idle":
                        s.update(state="ack", sda_low=True)
                elif st == "ack":
                    s["sda_low"] = False
                    if not s["stretched"]:
                        s.update(stretched=True, scl_hold=I2C_STRETCH)
                    if s["nxt"] == "read":
                        s.update(state="read", cnt=0, sda_low=not (stored >> 7) & 1)
                    else:
                        s.update(state="write", cnt=0, byte=0)
                elif st == "read":
                    s["cnt"] += 1
                    if s["cnt"] < 8:
                        s["sda_low"] = not (stored >> (7 - s["cnt"])) & 1
                    else:
                        s.update(state="master_ack", sda_low=False)
        if scl == 1 and prev_scl == 1 and sda != prev_sda and s["state"] not in ("addr", "idle", "wait_stop"):
            log["sda_glitch"] += 1
        prev_sda, prev_scl = sda, scl
    log["stored"] = stored


@cocotb.test()
async def test_i2c(dut):
    h = await setup(dut)
    prog = await h.load(0, assemble_file("i2c_rw.asm"))
    h.set_uio(0x03)
    log = dict(drove_high=0, starts=0, stops=0, addr=[], written=[], high=[], low=[],
               sda_glitch=0, master_nack=None)
    stop = [False]
    bus = cocotb.start_soon(i2c_bus(h, log, stop))
    await h.run(1)
    for _ in range(400):
        if log["stops"] == 2:
            break
        await ClockCycles(dut.clk, 100)
    await ClockCycles(dut.clk, 200)
    stop[0] = True
    await bus
    p = await wait_pc(h, 0, label_addr("i2c_rw.asm", "park"))
    assert log["starts"] == 2 and log["addr"][:2] == [0xA0, 0xA1] and log["written"][:1] == [0x3C]
    assert log["master_nack"] == 1 and log["drove_high"] <= 16 and log["sda_glitch"] == 0
    lows = [w for w in log["low"] if w < I2C_STRETCH]
    assert min(lows) >= 78 and min(log["high"]) >= 36 and max(log["low"]) >= I2C_STRETCH
    assert p["regs"][1] == 0x3C and p["regs"][6] == 0


@cocotb.test()
async def test_uart_tx(dut):
    """test_program.asm: 'H' forever at 115200 on uio0; frame period 10 bits."""
    h = await setup(dut)
    await h.load(0, assemble_file("test_program.asm"))
    tx, stop = [], [False]
    rec = cocotb.start_soon(record(dut, 0, tx, stop))   # from before the start: the first edge is a start bit
    await h.run(1)
    await ClockCycles(dut.clk, int(45 * UART_BIT))
    stop[0] = True
    await rec
    frames = uart_decode(tx)
    assert len(frames) >= 4 and all(f[2] == 0x48 and f[1] == "0" and f[3] == "1" for f in frames)
    assert worst_edge(tx, frames) <= 0.02
    gaps = [b[0] - a[0] for a, b in zip(frames, frames[1:])]
    assert min(gaps) >= 9.98 * UART_BIT and max(gaps) <= 10.5 * UART_BIT


@cocotb.test()
async def test_uart_full_duplex(dut):
    """uart_full_duplex_rx.asm on core 0 (RX uio1) SENDs each byte to uart_full_duplex_tx.asm on
    core 1 (TX uio4). Bytes back to back, some 2 % fast and slow; all must come out in order."""
    h = await setup(dut)
    h.set_uio_bit(1, 1)
    await h.load(0, assemble_file("uart_full_duplex_rx.asm"))
    await h.load(1, assemble_file("uart_full_duplex_tx.asm"))
    await h.run(3)
    await ClockCycles(dut.clk, 50)
    sends = [(0x55, 1.00), (0x00, 1.00), (0xFF, 1.00), (0xA5, 0.98), (0x3C, 0.98), (0xC3, 0.98),
             (0x81, 1.02), (0x7E, 1.02)]
    tx, stop = [], [False]
    rec = cocotb.start_soon(record(dut, 4, tx, stop))
    for byte, speed in sends:
        await uart_send(dut, 1, byte, UART_BIT * speed)
    await ClockCycles(dut.clk, int(25 * UART_BIT))
    stop[0] = True
    await rec
    frames = uart_decode(tx)
    assert [f[2] for f in frames] == [b for b, _ in sends]
    assert all(f[1] == "0" and f[3] == "1" for f in frames)
    assert worst_edge(tx, frames) <= 0.02


@cocotb.test()
async def test_uart_upper(dut):
    """uart_full_duplex_rx.asm on core 0, uart_upper_tx.asm on core 1 (TX uio0): upper-case echo."""
    h = await setup(dut)
    h.set_uio_bit(1, 1)
    await h.load(0, assemble_file("uart_full_duplex_rx.asm"))
    await h.load(1, assemble_file("uart_upper_tx.asm"))
    await h.run(3)
    await ClockCycles(dut.clk, 50)
    text = b"Hi, az@[`{ OK!"
    tx, stop = [], [False]
    rec = cocotb.start_soon(record(dut, 0, tx, stop))
    for i, byte in enumerate(text):
        await uart_send(dut, 1, byte, UART_BIT * (0.98 if i % 3 == 0 else 1.0))
    await ClockCycles(dut.clk, int(25 * UART_BIT))
    stop[0] = True
    await rec
    frames = uart_decode(tx)
    assert bytes(f[2] for f in frames) == text.upper()
    assert all(f[3] == "1" for f in frames)


WS2812_BYTES = [0xFF, 0x00, 0x80, 0x12, 0x34, 0x56, 0xA5, 0x5A, 0x0F]


def ws2812_frames(line):
    rises = [t for t in range(1, len(line)) if line[t] == "1" and line[t - 1] != "1"]
    frames, cur = [], [rises[0]] if rises else []
    for a, b in zip(rises, rises[1:]):
        if b - a > 1000:
            frames.append((cur, b - a))
            cur = []
        cur.append(b)
    out = []
    for r, gap in frames:
        widths = [next(k for k in range(t, len(line)) if line[k] != "1") - t for t in r]
        bits = [int(w == 48) for w in widths]
        out.append(dict(rises=r, gap=gap, widths=widths,
                        bytes=[sum(bits[8 * i + k] << (7 - k) for k in range(8)) for i in range(len(bits) // 8)]))
    return out


@cocotb.test()
async def test_ws2812(dut):
    """ws2812.asm: exact 75-cycle bits with 24/48-cycle pulses; the host changes the colours while
    the core runs, and the next frame shows them."""
    h = await setup(dut)
    await h.write_dmem(0, [len(WS2812_BYTES), 0] + WS2812_BYTES)
    await h.load(0, assemble_file("ws2812.asm"))
    line, stop = [], [False]
    rec = cocotb.start_soon(record(dut, 0, line, stop))
    await h.run(1)
    await ClockCycles(dut.clk, 72 * 75 + 3800)
    new = [0x01, 0x02, 0x03]
    await h.write_dmem(0, [3, 0] + new)               # one LED now, while the core runs
    await ClockCycles(dut.clk, 2 * (72 * 75 + 3800))
    stop[0] = True
    await rec
    frames = ws2812_frames(line)
    assert len(frames) >= 2
    for f in frames:
        r = f["rises"]
        assert all(b - a == 75 for a, b in zip(r, r[1:])), "bit period"
        assert all(w in (24, 48) for w in f["widths"]), "pulse widths"
        assert f["gap"] - f["widths"][-1] > 3000, "reset low > 50 us"
    assert frames[0]["bytes"] == WS2812_BYTES
    assert frames[-1]["bytes"] == new



async def ps2_send(h, byte, half=100, parity_ok=True, stop=1):
    par = 1 ^ (bin(byte).count("1") & 1)
    if not parity_ok:
        par ^= 1
    for b in [0] + [(byte >> k) & 1 for k in range(8)] + [par, stop]:
        h.set_uio_bit(0, b)
        await ClockCycles(h.dut.clk, half // 2)
        h.set_uio_bit(1, 0)
        await ClockCycles(h.dut.clk, half)
        h.set_uio_bit(1, 1)
        await ClockCycles(h.dut.clk, half // 2)
    h.set_uio_bit(0, 1)
    await ClockCycles(h.dut.clk, 4 * half)


@cocotb.test()
async def test_ps2_rx(dut):
    """ps2_rx.asm: frames with good and bad parity and stop bits; the chip never drives a line; the
    host reads the frames from the data memory while the core runs."""
    h = await setup(dut)
    h.set_uio(0x03)
    await h.write_dmem(0x100, [0, 0])
    await h.load(0, assemble_file("ps2_rx.asm"))
    await h.run(1)
    driven, stop = [], [False]

    async def watch():
        while not stop[0]:
            await ClockCycles(dut.clk, 1)
            if int(dut.uio_oe.value) & 3:
                driven.append(1)
    w = cocotb.start_soon(watch())
    await ClockCycles(dut.clk, 20)
    for byte, pok, stp in [(0x1C, True, 1), (0xF0, True, 1), (0x1C, False, 1), (0x5A, True, 0)]:
        await ps2_send(h, byte, parity_ok=pok, stop=stp)
    stop[0] = True
    await w
    assert not driven
    b = await h.read_dmem(0x100, 10)
    words = [b[i] | (b[i + 1] << 8) for i in range(0, 10, 2)]
    assert words == [4, 0x001C, 0x00F0, 0x021C, 0x045A], [hex(x) for x in words]



CLK_NS = 10          # simulation clock period (ns)
IR_MHZ = 0.5         # the NEC decoder is assembled for a 5 MHz clock in simulation (12x fewer cycles)


def assemble_for_mhz(name, pad_name, mhz, overhead):
    """Assemble a timed example for another clock: its `.equ pad_name` becomes mhz - overhead."""
    with open(os.path.join(ASM_DIR, name)) as f:
        src = f.read()
    src, n = re.subn(rf"(\.equ\s+{pad_name}\s*,\s*)\d+", rf"\g<1>{mhz - overhead}", src, flags=re.I)
    assert n == 1, f"{pad_name} not found in {name}"
    return assemble(src)


async def nec_send(h, raw=None, repeat=False, noise=False):
    us = lambda t: Timer(round(t * IR_MHZ * CLK_NS * 1000), unit="ps")  # noqa: E731

    async def mark(t):
        h.set_uio_bit(0, 0)
        await us(t)
        h.set_uio_bit(0, 1)

    if noise:
        await mark(800)
        await us(5000)
        return
    await mark(9000)
    await us(2250 if repeat else 4500)
    if not repeat:
        for b in raw:
            for k in range(8):
                await mark(562.5)
                await us(1687.5 if (b >> k) & 1 else 562.5)
    await mark(562.5)
    await us(20000)


@cocotb.test()
async def test_nec_ir(dut):
    """nec_ir.asm: two frames (one with a failed command check), a repeat code and noise; the host
    reads the result from the data memory while the core keeps running."""
    h = await setup(dut)
    h.set_uio(0x01)
    await h.load(0, assemble_for_mhz("nec_ir.asm", "T10_PAD", round(10 * IR_MHZ), 2))
    await h.run(1)
    await ClockCycles(dut.clk, 20)

    async def result():
        b = await h.read_dmem(0x100, 6)
        return [b[i] | (b[i + 1] << 8) for i in (0, 2, 4)]

    await nec_send(h, [0x04, 0xFB, 0x08, 0xF7])
    assert await result() == [0x0008, 0x0004, 1]
    await nec_send(h, repeat=True)
    await nec_send(h, noise=True)
    await nec_send(h, [0x9A, 0x65, 0x5C, 0xA2])       # ~0x5C = 0xA3: the command check fails
    assert await result() == [0x025C, 0x009A, 2]
    assert await h.read_dmem(0x108, 4) == [0x9A, 0x65, 0x5C, 0xA2]



async def swd_target(h, value, good_parity, log, stop):
    """SWD target answering a DPIDR read (ported unchanged from the v2 tests)."""
    bits = [1, 0, 0] + [(value >> k) & 1 for k in range(32)]
    bits.append((bin(value).count("1") & 1) ^ (0 if good_parity else 1))
    ones, max_ones, req, state, n, prev = 0, 0, [], "reset", 0, "1"
    contention = 0
    while not stop[0]:
        await ClockCycles(h.dut.clk, 1)
        await Timer(1, unit="ns")
        clk, dio = h.pad_bit(1), h.pad_bit(0)
        if state in ("target", "trn2") and dio != "z":
            contention += 1
        if prev == "0" and clk == "1":
            if state == "reset":
                ones = ones + 1 if dio == "1" else 0
                max_ones = max(max_ones, ones)
                if dio == "0" and max_ones >= 50:
                    state = "idle"
            elif state == "idle":
                if dio == "1":
                    req, state = [1], "req"
            elif state == "req":
                req.append(int(dio == "1"))
                if len(req) == 8:
                    state, n = "trn", 0
            elif state == "trn":
                state = "target"
                h.set_uio_bit(0, bits[0])
                n = 1
            elif state == "target":
                if n < len(bits):
                    h.set_uio_bit(0, bits[n])
                    n += 1
                else:
                    state = "trn2"
            elif state == "trn2":
                state = "done"
            elif state == "done":
                log["after"] = log.get("after", 0) + 1
        prev = clk
    log.update(max_ones=max_ones, req=sum(b << k for k, b in enumerate(req)), contention=contention,
               state=state)


@cocotb.test()
async def test_swd_read(dut):
    h = await setup(dut)
    idcode = 0x2BA01477
    park = label_addr("swd_read.asm", "park")
    for good in (True, False):
        await h.halt(1)
        prog = await h.load(0, assemble_file("swd_read.asm"))
        log, stop = {}, [False]
        t = cocotb.start_soon(swd_target(h, idcode, good, log, stop))
        await h.restart(1)
        p = await wait_pc(h, 0, park, 400)
        stop[0] = True
        await t
        assert log["max_ones"] >= 50 and log["req"] == 0xA5 and log["contention"] == 0
        assert log["state"] == "done" and log.get("after", 0) == 8
        assert p["regs"][4] == 0x20 and p["regs"][3] == (0 if good else 1)
        b = await h.read_dmem(0x100, 4)
        assert b[0] | b[1] << 8 | b[2] << 16 | b[3] << 24 == idcode
        h.set_uio_bit(0, 0)



SIM_MHZ = 12                  # the 1-Wire examples are assembled for a 12 MHz clock in simulation
US_NS = SIM_MHZ * CLK_NS      # one microsecond in simulation time


def crc8_maxim(data):
    crc = 0
    for b in data:
        for _ in range(8):
            mix = (crc ^ b) & 1
            crc >>= 1
            if mix:
                crc ^= 0x8C
            b >>= 1
    return crc


async def onewire_device(h, rom, log, present=True):
    """1-Wire device answering Read ROM (ported unchanged from the v2 tests)."""
    dut = h.dut
    pull = [False]
    log.update(high_driven=0, lows=[], cmd=None)

    def line_update():
        m = h.pad_bit(0)
        log["high_driven"] += m == "1"
        h.set_uio_bit(0, 0 if (m == "0" or pull[0]) else 1)

    async def change():
        await First(Edge(dut.uio_oe), Edge(dut.uio_out))
        line_update()

    async def master_low():
        while h.pad_bit(0) != "0":
            await change()
        return get_sim_time("ns")

    async def master_release():
        while h.pad_bit(0) == "0":
            await change()
        return get_sim_time("ns")

    line_update()
    t0 = await master_low()
    log["reset_us"] = (await master_release() - t0) / US_NS
    if present:
        await Timer(30 * US_NS, unit="ns")
        pull[0] = True
        line_update()
        await Timer(120 * US_NS, unit="ns")
        pull[0] = False
        line_update()
    cmd = 0
    for k in range(8):
        t0 = await master_low()
        low = (await master_release() - t0) / US_NS
        log["lows"].append(low)
        cmd |= (low < 15) << k
    log["cmd"] = cmd
    for b in [(rom[i // 8] >> (i % 8)) & 1 for i in range(64)]:
        await master_low()
        if not b:
            pull[0] = True
            line_update()
            await Timer(30 * US_NS, unit="ns")
            pull[0] = False
            line_update()
        await master_release()
    log["done"] = True


@cocotb.test()
async def test_onewire(dut):
    h = await setup(dut)
    rom = [0x28, 0xA2, 0x5C, 0x7E, 0x0B, 0x00, 0x00]
    rom.append(crc8_maxim(rom))
    assert crc8_maxim([0x02, 0x1C, 0xB8, 0x01, 0x00, 0x00, 0x00]) == 0xA2
    await h.load(0, assemble_for_mhz("onewire_rom.asm", "US_PAD", SIM_MHZ, 2))
    log = {}
    dev = cocotb.start_soon(onewire_device(h, rom, log))
    await h.run(1)
    for _ in range(100):
        await ClockCycles(dut.clk, SIM_MHZ * 100)
        if log.get("done"):
            break
    await ClockCycles(dut.clk, SIM_MHZ * 100)
    dev.cancel()
    assert log.get("done") and log["high_driven"] == 0 and log["reset_us"] >= 480 and log["cmd"] == 0x33
    assert all((1 <= t <= 15) or (60 <= t <= 120) for t in log["lows"])
    assert await h.read_dmem(0x100, 9) == rom + [0]


@cocotb.test()
async def test_onewire_no_device(dut):
    """Nothing on the bus: presence = 1, and no slot after the reset pulse."""
    h = await setup(dut)
    await h.load(0, assemble_for_mhz("onewire_rom.asm", "US_PAD", SIM_MHZ, 2))
    lows = []

    async def watch():
        while True:
            await First(Edge(dut.uio_oe), Edge(dut.uio_out))
            m = h.pad_bit(0)
            h.set_uio_bit(0, 0 if m == "0" else 1)
            if m == "0":
                lows.append(get_sim_time("ns"))
    h.set_uio_bit(0, 1)
    w = cocotb.start_soon(watch())
    await h.run(1)
    await ClockCycles(dut.clk, SIM_MHZ * 3000)
    w.cancel()
    assert len(lows) == 1
    assert await h.read_dmem(0x108, 1) == [1]


async def ds18b20_device(h, scratch, log, busy_slots=5):
    """DS18B20 on pin 0: presence after every reset, ROM command (only Skip ROM 0xCC), then a
    function: Convert T (0x44: the next busy_slots read slots answer 0, then 1) or Read
    Scratchpad (0xBE: the 9 bytes, LSB first). Logs every command byte."""
    dut = h.dut
    pull = [False]
    log.update(high_driven=0, cmds=[], resets=0, bad_slots=0)

    def line_update():
        m = h.pad_bit(0)
        log["high_driven"] += m == "1"
        h.set_uio_bit(0, 0 if (m == "0" or pull[0]) else 1)

    async def change():
        await First(Edge(dut.uio_oe), Edge(dut.uio_out))
        line_update()

    async def low_time():
        while h.pad_bit(0) != "0":
            await change()
        t0 = get_sim_time("ns")
        while h.pad_bit(0) == "0":
            await change()
        return (get_sim_time("ns") - t0) / US_NS

    async def send_bit(b):
        while h.pad_bit(0) != "0":
            await change()
        if not b:
            pull[0] = True
            line_update()
            await Timer(30 * US_NS, unit="ns")
            pull[0] = False
            line_update()
        t = await low_time() if h.pad_bit(0) == "0" else 0
        if t > 15:
            log["bad_slots"] += 1

    line_update()
    while True:
        t = await low_time()
        if t < 480:
            log["bad_slots"] += 1                 # a slot where a reset was due
            continue
        log["resets"] += 1
        await Timer(30 * US_NS, unit="ns")
        pull[0] = True
        line_update()
        await Timer(120 * US_NS, unit="ns")
        pull[0] = False
        line_update()
        for _ in range(2):                        # ROM command, function command
            cmd = 0
            for k in range(8):
                low = await low_time()
                if not (1 <= low <= 15 or 60 <= low <= 120):
                    log["bad_slots"] += 1
                cmd |= (low < 15) << k
            log["cmds"].append(cmd)
            if cmd != 0xCC:
                break
        if cmd == 0x44:
            for i in range(busy_slots + 1):
                await send_bit(i == busy_slots)
            log["converted"] = log.get("converted", 0) + 1
        elif cmd == 0xBE:
            for i in range(72):
                await send_bit((scratch[i // 8] >> (i % 8)) & 1)
            log["reads"] = log.get("reads", 0) + 1


def ds18b20_celsius(sp):
    """Temperature from the 9 scratchpad bytes, or None if the CRC is wrong."""
    if crc8_maxim(sp[:8]) != sp[8]:
        return None
    raw = sp[0] | (sp[1] << 8)
    return (raw - 0x10000 if raw & 0x8000 else raw) / 16


@cocotb.test()
async def test_ds18b20(dut):
    """ds18b20_temp.asm against the DS18B20 model at -10.125 C (0xFF5E): commands in order, the
    conversion polled to the end, the 9 scratchpad bytes in the data memory, read while it runs."""
    h = await setup(dut)
    scratch = [0x5E, 0xFF, 0x4B, 0x46, 0x7F, 0xFF, 0x02, 0x10]
    scratch.append(crc8_maxim(scratch))
    await h.load(0, assemble_for_mhz("ds18b20_temp.asm", "US_PAD", SIM_MHZ, 2))
    log = {}
    dev = cocotb.start_soon(ds18b20_device(h, scratch, log))
    await h.run(1)
    for _ in range(200):
        await ClockCycles(dut.clk, SIM_MHZ * 100)
        if log.get("reads"):
            break
    await ClockCycles(dut.clk, SIM_MHZ * 200)
    got = await h.read_dmem(0x100, 10)
    dev.cancel()
    assert log["high_driven"] == 0 and log["bad_slots"] == 0
    assert log["cmds"][:4] == [0xCC, 0x44, 0xCC, 0xBE]
    assert log.get("converted", 0) >= 1 and log.get("reads", 0) >= 1
    assert got == scratch + [0]
    assert ds18b20_celsius(got[:9]) == -10.125
    bad = list(got[:9])
    bad[0] ^= 1
    assert ds18b20_celsius(bad) is None


def crc16_usb(data):
    crc = 0xFFFF
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = (crc >> 1) ^ 0xA001 if crc & 1 else crc >> 1
    return crc ^ 0xFFFF


async def usb_capture(dut, limit=8000):
    """Record (D+, D-) per clock from now until the lines are released after a packet."""
    line, seen = [], False
    for _ in range(limit):
        await ClockCycles(dut.clk, 1)
        line.append(pad(dut, 0) + pad(dut, 1))
        seen = seen or line[-1] == "10"
        if seen and line[-1] == "zz":
            break
    return line


def usb_decode(line):
    """Decode one captured packet: (bytes, stuffed-bit count, errors list)."""
    errs = []
    if line[-1] != "zz":
        errs.append("not released")
    start_t = next(i for i, s in enumerate(line) if s == "10")
    if not all(s == "01" for s in line[start_t - 20:start_t]):
        errs.append("no idle J before")
    if any(line[t] != line[t - 1] and (t - start_t) % 40 for t in range(start_t + 1, len(line))):
        errs.append("edge off the 40-cycle grid")
    states = [line[start_t + 40 * k + 20] for k in range((len(line) - start_t) // 40)]
    bits, prev, ones, n_stuffed, k = [], "01", 0, 0, 0
    while k < len(states) and states[k] in ("01", "10"):
        bit = int(states[k] == prev)
        prev = states[k]
        if ones == 6:
            if bit:
                errs.append("stuffed bit is 1")
            n_stuffed += 1
            ones = 0
        else:
            bits.append(bit)
            ones = ones + 1 if bit else 0
        k += 1
    if states[k:k + 3] != ["00", "00", "01"]:
        errs.append("bad EOP")
    if len(bits) % 8:
        errs.append("not whole bytes")
    got = [sum(bits[i + j] << j for j in range(8)) for i in range(0, len(bits) - 7, 8)]
    return got, n_stuffed, errs


def usb_stuff_count(pid, payload):
    crc = crc16_usb(bytes(payload))
    n = ones = 0
    for b in [0x80, pid] + list(payload) + [crc & 0xFF, crc >> 8]:
        for k in range(8):
            if (b >> k) & 1:
                ones += 1
                if ones == 6:
                    n, ones = n + 1, 0
            else:
                ones = 0
    return n


@cocotb.test()
async def test_usb_ls_tx_helpers(dut):
    """Helper 2 + helper 1: the same low-speed USB packets as test_usb_ls_tx, but the serial unit
    does NRZI, bit stuffing, the D+/D- pair and the EOP, chained byte to byte on the 40-clock grid,
    and the CRC unit computes CRC16 (one program, one core; the payload comes from the host FIFO)."""
    h = await setup(dut)
    await h.load(0, crc_setup(0x8005, 16, True, True) + """   ; CRC-16/USB (final XOR in code)
        PINOWN R6, UIO, CLAIM, 0x03 ; D+ (uio0) and D- (uio1)
        LDI   R5, 3
        RATE  40
        SERMODE STUFF, DIFF, CHAIN
wait:   BRQ   HDATA, 0, go          ; a packet: PID, count, then the payload bytes
        JMP   wait
go:     PULL  R1                    ; PID
        PULL  R2                    ; payload length
        CRCRD R0, L, CLR
        LDI   R3, 0x02
        OUT_P R3, R5                ; idle J (D- high) before SYNC
        DELAY 30
        LDI   R4, 0x80
        OUT_S R4, 1, 8, PAIR 0      ; SYNC: the serial unit drives D- and its complement on D+
        OUT_P R0, R0, Z             ; the core lets go: the pins follow the serial unit until it ends
        OUT_S R1, 1, 8, PAIR 0      ; PID
        BR    EQ, R2, 0, crc
byte:   PULL  R1
        CRC   R1, 8, LSB
        OUT_S R1, 1, 8, PAIR 0
        DJNZ  R2, byte
crc:    CRCRD R7, L
        NOT   R7, R7                ; CRC-16/USB final XOR
        OUT_S R7, 1, 8, PAIR 0
        SWAP  R7, R7
        OUT_S R7, 1, 8, PAIR 0
        OUT_S R0, 1, 2, PAIR 0, SE0 ; EOP: SE0 for 2 bits
        LDI   R4, 1
        OUT_S R4, 1, 1, PAIR 0      ; then J for 1 bit (NRZI 1: the line stays at J); then released
        JMP   wait
    """)
    await h.run(1)
    rng = random.Random(7)
    packets = [(0xC3, [0xFC, 0xFF, 0x48]), (0x4B, []), (0xC3, [0xFF] * 8),
               (0x4B, [rng.randrange(256) for _ in range(6)])]
    for pid, payload in packets:
        cap = cocotb.start_soon(usb_capture(dut, 12000))
        await h.push(0, [pid, len(payload)] + payload)
        line = await cap
        got, n_stuffed, errs = usb_decode(line)
        crc = crc16_usb(bytes(payload))
        assert not errs, (pid, payload, errs)
        assert got == [0x80, pid] + payload + [crc & 0xFF, crc >> 8], (got, pid, payload)
        assert n_stuffed == usb_stuff_count(pid, payload)


def usb_line_bits(pid, payload):
    """Line levels of D- per bit (NRZI from J = 1, stuffed), for SYNC, PID, payload, CRC16."""
    crc = crc16_usb(bytes(payload))
    lvl, ones, out = 1, 0, []
    for b in [0x80, pid] + list(payload) + [crc & 0xFF, crc >> 8]:
        for k in range(8):
            bit = (b >> k) & 1
            if not bit:
                lvl ^= 1
            out.append(lvl)
            ones = ones + 1 if bit else 0
            if ones == 6:
                lvl ^= 1
                out.append(lvl)
                ones = 0
    return out


@cocotb.test()
async def test_usb_ls_rx_helpers(dut):
    """Helper 2 receive: NRZI decode, unstuffing, SE0 end of packet, CRC feed and resync. The
    sender runs at 41 clocks per bit against RATE 40 (2.5 % off): without resync on the line edges
    the sample point would drift out of the bit within a packet."""
    h = await setup(dut)
    await h.load(0, crc_setup(0x8005, 16, True, True) + """   ; CRC-16/USB
        LDI   R4, 0x100
        RATE  40
        SERMODE STUFF, SE0, RESYNC
w:      IN_P  R1, UIO, 2            ; wait for D- low: the first K of SYNC
        BR    NE, R1, 0, w
        IN_S  R1, 1, 8, PAIR 0      ; SYNC (D- data, D+ for SE0)
        STORE R1, [R4]+
        IN_S  R1, 1, 8, PAIR 0      ; PID
        STORE R1, [R4]+
        SERMODE STUFF, SE0, RESYNC, CRC
        CRCRD R0, L, CLR
d:      IN_S  R1, 1, 8, PAIR 0
        BRBIT R1, 15, 1, eop        ; SE0: end of packet
        STORE R1, [R4]+
        JMP   d
eop:    CRCRD R7, L                 ; the CRC over payload + CRC16 (LSB-first transfers: reflected)
        NOT   R7, R7
        SUB   R4, R4, 0x100
end:    JMP   end
    """)
    rng = random.Random(11)
    for pid, payload in [(0xC3, [0xFC, 0xFF, 0x48]), (0x4B, [0xFF] * 8),
                         (0xC3, [rng.randrange(256) for _ in range(8)]), (0x4B, [])]:
        dut.uio_in.value = 0b10                    # idle J (D- high, D+ low) before the core starts
        await ClockCycles(dut.clk, 10)
        await h.restart(1)
        await ClockCycles(dut.clk, 200)
        for lv in usb_line_bits(pid, payload) + ["se0", "se0", 1]:
            dut.uio_in.value = 0b00 if lv == "se0" else (0b10 if lv else 0b01)
            await ClockCycles(dut.clk, int(os.environ.get("USB_BIT", "41")))
        await ClockCycles(dut.clk, 100)
        crc = crc16_usb(bytes(payload))
        want = [0x80, pid] + payload + [crc & 0xFF, crc >> 8]
        r = (await h.peek(0))["regs"]
        assert r[4] == len(want), (pid, payload, r[4])
        assert await h.read_dmem(0x100, len(want)) == want
        assert r[7] == crc16_usb(bytes(payload + [crc & 0xFF, crc >> 8])), f"{r[7]:#x}"


@cocotb.test()
async def test_usb_ls_tx(dut):
    """usb_ls_tx.asm (core 0) + usb_ls_packet.asm (core 1): the host writes four packets into the
    data memory while both cores run; each must come out with NRZI, stuffing, CRC16 and EOP."""
    assert crc16_usb(b"123456789") == 0xB4C8
    h = await setup(dut)
    await h.write_dmem(0, [0, 0])
    await h.load(0, assemble_file("usb_ls_tx.asm"))
    await h.load(1, assemble_file("usb_ls_packet.asm"))
    await h.run(3)
    rng = random.Random(5)
    packets = [(0xC3, [0xFC, 0xFF, 0x48]), (0x4B, []), (0xC3, [0xFF] * 8),
               (0x4B, [rng.randrange(256) for _ in range(8)])]
    for pid, payload in packets:
        await h.write_dmem(2, [pid, len(payload)] + payload)
        cap = cocotb.start_soon(usb_capture(dut))
        await h.write_dmem(0, [1, 0])                     # GO
        line = await cap
        got, stuffed, errs = usb_decode(line)
        crc = crc16_usb(bytes(payload))
        assert not errs, (pid, payload, errs)
        assert got == [0x80, pid] + payload + [crc & 0xFF, crc >> 8], (pid, payload, got)
        assert stuffed == usb_stuff_count(pid, payload)
        assert await h.read_dmem(0, 2) == [0, 0], "GO cleared"


async def spi_mode_slave(h, cpol, cpha, reply, log, stop):
    idle = str(cpol)
    out = [(reply >> (7 - k)) & 1 for k in range(8)]
    got, lead, trail, nxt, unstable = 0, 0, 0, 0, 0
    prev_sck, prev_cs, mosi_hist = idle, "1", ["0", "0", "0"]
    while not stop[0]:
        await ClockCycles(h.dut.clk, 1)
        await Timer(1, unit="ns")
        sck, cs, mosi = h.pad_bit(1), h.pad_bit(3), h.pad_bit(0)
        if cs != prev_cs and {cs, prev_cs} == {"0", "1"}:
            log.setdefault("sck_at_cs", []).append(sck)
            if cs == "0" and cpha == 0:
                h.set_uio_bit(2, out[0])
                nxt = 1
        if cs == "0" and sck != prev_sck:
            leading = prev_sck == idle
            lead += leading
            trail += not leading
            sample = leading if cpha == 0 else not leading
            if sample:
                if len(set(mosi_hist[-2:] + [mosi])) != 1:
                    unstable += 1
                got = (got << 1) | (mosi == "1")
            elif nxt < 8:
                h.set_uio_bit(2, out[nxt])
                nxt += 1
        mosi_hist.append(mosi)
        prev_sck, prev_cs = sck, cs
    log.update(got=got, lead=lead, trail=trail, unstable=unstable)


@cocotb.test()
async def test_spi_modes_firmware(dut):
    """spi_modes.asm (firmware, full duplex) in all four modes against a mode-aware slave."""
    h = await setup(dut)
    src = open(os.path.join(ASM_DIR, "spi_modes.asm")).read()
    for mode, reply in ((0, 0x3C), (1, 0x96), (2, 0x5A), (3, 0xC1)):
        cpol, cpha = mode >> 1, mode & 1
        prog = assemble(src.replace(".equ IDLE, 0", f".equ IDLE, {2 * cpol}")
                           .replace(".equ PHASE, 0", f".equ PHASE, {cpha}"))
        sym = {}
        assemble(src, sym)
        h.set_uio_bit(2, 0)
        await h.halt(1)
        await h.load(0, prog)
        log, stop = {}, [False]
        slave = cocotb.start_soon(spi_mode_slave(h, cpol, cpha, reply, log, stop))
        await h.restart(1)
        p = await wait_pc(h, 0, sym["PARK"], 400)
        stop[0] = True
        await slave
        assert log["got"] == 0xA5 and log["lead"] == 8 and log["trail"] == 8, (mode, log)
        assert log.get("sck_at_cs") == [str(cpol)] * 2 and log["unstable"] == 0, (mode, log)
        assert p["regs"][2] == reply, mode


SELFTEST_REGS = {1: 0x1234, 2: 0x0F0F, 3: 0x2143, 4: 0x1D3B, 5: 0x091A, 6: 0x3412, 7: 0x0012, 8: 0, 9: 0x000F}


@cocotb.test()
async def test_selftest(dut):
    """selftest.asm on each core in turn: the values flexpio_host.py checks on the board."""
    h = await setup(dut)
    prog = assemble_file("selftest.asm")
    park = label_addr("selftest.asm", "park")
    for core in (0, 1):
        await h.load(core, prog)
        await h.restart(1 << core)
        p = await wait_pc(h, core, park)
        assert {r: p["regs"][r] for r in SELFTEST_REGS} == SELFTEST_REGS, (core, p["regs"])
        await h.halt(1 << core)
    assert (await h.read_cfg(0x06))[0] == 0, "no flags"


# ---------------------------------------------------------------- the board host script, simulated
# test/host/flexpio_host.py runs in a thread through cocotb's bridge/resume; its Board is replaced
# by FakeBoard, which writes ui_in and reads uo_out with a few clocks per pin change.
from cocotb.task import bridge, resume  # noqa: E402


def fake_board(dut):
    @resume
    async def settle(n=3):
        await ClockCycles(dut.clk, n)

    class FakeTime:
        @staticmethod
        def sleep_ms(n):
            settle(200)

        @staticmethod
        def sleep_us(n):
            settle(6)

    class FakeBoard:
        def ui(self, v):
            dut.ui_in.value = v
            settle()

        def uo(self):
            return int(dut.uo_out.value)

    return FakeBoard, FakeTime


@cocotb.test()
async def test_host_script(dut):
    import tempfile
    sys.path.insert(0, os.path.join(HERE, "host"))
    import flexpio_host
    from assembler import to_hex
    await setup(dut)
    FakeBoard, FakeTime = fake_board(dut)
    flexpio_host.time = FakeTime
    assert flexpio_host.SELFTEST == assemble_file("selftest.asm")
    assert flexpio_host.SELFTEST_PARK == label_addr("selftest.asm", "park")
    tmp = tempfile.mkdtemp()
    for name in ["uart_tx_host", "usb_ls_tx", "usb_ls_packet"]:
        with open(os.path.join(tmp, name + ".hex"), "w") as f:
            f.write(to_hex(assemble_file(name + ".asm")))
    cwd = os.getcwd()
    os.chdir(tmp)
    try:
        fp = await bridge(lambda: flexpio_host.FlexPIO(FakeBoard()))()
        bad = await bridge(lambda: fp.check_all(["uart_tx_host", "missing"]))()
        assert [n for n, _ in bad] == ["missing"], bad

        # UART text from the host
        await bridge(lambda: (fp.write_dmem(0, [0, 0]), fp.run_one("uart_tx_host")))()
        tx, stop = [], [False]
        rec = cocotb.start_soon(record(dut, 0, tx, stop))
        await bridge(lambda: fp.uart_send("OK"))()
        await ClockCycles(dut.clk, int(3 * UART_BIT))
        stop[0] = True
        await rec
        assert bytes(f[2] for f in uart_decode(tx)) == b"OK"

        # USB: demo_usb, then another packet from the host
        cap = cocotb.start_soon(usb_capture(dut, 20000))
        await bridge(lambda: fp.demo_usb())()
        got, _, errs = usb_decode(await cap)
        crc = crc16_usb(bytes([0xFC, 0xFF, 0x48]))
        assert not errs and got == [0x80, 0xC3, 0xFC, 0xFF, 0x48, crc & 0xFF, crc >> 8]
        await ClockCycles(dut.clk, 500)
        cap = cocotb.start_soon(usb_capture(dut, 20000))
        await bridge(lambda: fp.usb_send(0x4B, [0x12, 0x34]))()
        got, _, errs = usb_decode(await cap)
        crc = crc16_usb(bytes([0x12, 0x34]))
        assert not errs and got == [0x80, 0x4B, 0x12, 0x34, crc & 0xFF, crc >> 8]
    finally:
        os.chdir(cwd)


@cocotb.test()
async def test_halt_resume_exact(dut):
    """A 3000-pass loop (ADD, DJNZ) with HALT / RUN at random moments: every instruction runs
    exactly once (the formal core check found a resume that ran the halted instruction twice,
    which would make R1 > 3000 or end the loop early)."""
    h = await setup(dut)
    await h.load(0, """
        LDI  R2, 3000
loop:   ADD  R1, R1, 1
        DJNZ R2, loop
end:    JMP  end
    """)
    rng = random.Random(7)
    await h.run(1)
    for _ in range(16):
        await ClockCycles(dut.clk, rng.randrange(1, 40))
        await h.halt(1)
        await ClockCycles(dut.clk, rng.randrange(1, 4))
        await h.run(1)
    p = await wait_pc(h, 0, 3)
    assert p["regs"][1] == 3000 and p["regs"][2] == 0, p["regs"][1:3]


@cocotb.test()
async def test_dmem_2k(dut):
    """The 2 KB data memory (the default, as project.v; skipped with make DM_AW=10): the upper KB is
    separate from the lower one, for the host and for LOAD/STORE with an index register above 1023."""
    if DM_BYTES != 2048:
        dut._log.info("1 KB data memory: nothing to check")
        return
    h = await setup(dut)
    await h.write_dmem(0x010, [0x11, 0x22])
    await h.write_dmem(0x410, [0x33, 0x44])
    assert await h.read_dmem(0x010, 2) == [0x11, 0x22]
    assert await h.read_dmem(0x410, 2) == [0x33, 0x44]
    await h.load(0, """
        LDI   R1, 0x7FE
        LDI   R2, 0xBEEF
        STORE.W R2, [R1]
        LDI   R3, 0x400
        LOAD.W R4, [0x10 + R3]
end:    JMP   end
    """)
    await h.run(1)
    p = await wait_pc(h, 0, 5)
    assert p["regs"][4] == 0x4433
    assert await h.read_dmem(0x7FE, 2) == [0xEF, 0xBE]


# ---- Low-speed USB control transfer: the host side, on the pins -------------------------------

USB_LS_BIT = int(os.environ.get("USB_BIT_DEV", "40"))


def usb_crc5(v, n=11):
    crc = 0x1F
    for k in range(n):
        crc = (crc >> 1) ^ 0x14 if (crc ^ (v >> k)) & 1 else crc >> 1
    return crc ^ 0x1F


def usb_token(pid, addr, ep):
    v = (addr & 0x7F) | ((ep & 0xF) << 7)
    v |= usb_crc5(v) << 11
    return [pid, v & 0xFF, v >> 8]


def usb_data(pid, payload):
    crc = crc16_usb(bytes(payload))
    return [pid] + list(payload) + [crc & 0xFF, crc >> 8]


def usb_raw_line_bits(packet):
    """D- level per bit (NRZI from J = 1, stuffed) for SYNC + the packet bytes, then EOP."""
    lvl, ones, out = 1, 0, []
    for b in [0x80] + list(packet):
        for k in range(8):
            bit = (b >> k) & 1
            if not bit:
                lvl ^= 1
            out.append(lvl)
            ones = ones + 1 if bit else 0
            if ones == 6:
                lvl ^= 1
                out.append(lvl)
                ones = 0
    return out + ["se0", "se0", 1]


async def usb_host_send(dut, packet, corrupt_bit=None):
    """Drive one packet on uio_in (J = D- high); return when the EOP's SE0 ends (the J starts)."""
    bits = usb_raw_line_bits(packet)
    if corrupt_bit is not None:                # flip one data level: the CRC must catch it
        bits[corrupt_bit] ^= 1
    for i, lv in enumerate(bits):
        if lv == 1 and i == len(bits) - 1:
            dut.uio_in.value = 0b10
            return
        dut.uio_in.value = 0b00 if lv == "se0" else (0b10 if lv else 0b01)
        await ClockCycles(dut.clk, USB_LS_BIT)


async def usb_device_reply(dut, expect_reply=True):
    """Capture the chip's answer after the host's EOP. Returns (bytes, gap in bit times)."""
    line = await usb_capture(dut, 9000 if expect_reply else 18 * USB_LS_BIT)
    if not expect_reply:
        assert "10" not in line and "01" not in line, "the device answered a packet it must ignore"
        return None, None
    got, _, errs = usb_decode(line)
    assert not errs, errs
    gap = next(i for i, s in enumerate(line) if s == "10") / USB_LS_BIT
    return got, gap


@cocotb.test()
async def test_usb_ls_control_read(dut):
    """usb_ls_device.asm: a full low-speed USB control read. The host sends SETUP + DATA0
    (GET_DESCRIPTOR, device), takes the 18-byte descriptor in three IN transactions (DATA1, DATA0,
    DATA1), and ends with the status stage (OUT + zero-length DATA1). Every device answer must
    start 2 to 7.5 bit times after the host's end of packet. A corrupted DATA0, a token with a bad
    CRC5 and a token for another address get no answer."""
    h = await setup(dut)
    dev_desc = [18, 1, 0x10, 0x01, 0, 0, 0, 8, 0x09, 0x12, 0x34, 0x56, 0x00, 0x01, 1, 2, 0, 1]
    cfg_desc = [9, 2, 18, 0, 1, 1, 0, 0x80, 50]
    await h.write_dmem(0x220, dev_desc)
    await h.write_dmem(0x240, cfg_desc)
    dut.uio_in.value = 0b10                       # idle J
    await h.load(0, assemble_file("usb_ls_device.asm"))
    await h.run(1)
    await ClockCycles(dut.clk, 200)
    gaps = []

    async def transaction(token, data=None, reply=True, corrupt=None):
        await usb_host_send(dut, token)
        if data is not None:
            await ClockCycles(dut.clk, 4 * USB_LS_BIT)
            await usb_host_send(dut, data, corrupt)
        got, gap = await usb_device_reply(dut, reply)
        if got is not None:
            gaps.append(gap)
        await ClockCycles(dut.clk, 4 * USB_LS_BIT)
        return got

    def get_descriptor(dtype, length):
        return usb_data(0xC3, [0x80, 6, 0, dtype, 0, 0, length & 0xFF, length >> 8])

    # A corrupted request: no handshake. A token for address 5: ignored.
    assert await transaction(usb_token(0x2D, 0, 0), get_descriptor(1, 64), reply=False,
                             corrupt=40) is None
    assert await transaction(usb_token(0x2D, 5, 0), get_descriptor(1, 64), reply=False) is None
    bad_crc5 = usb_token(0x2D, 0, 0)
    bad_crc5[2] ^= 0x08                           # one CRC5 bit wrong: the token is ignored
    assert await transaction(bad_crc5, get_descriptor(1, 64), reply=False) is None
    # Setup stage
    assert await transaction(usb_token(0x2D, 0, 0), get_descriptor(1, 64)) == [0x80, 0xD2]
    # Data stage: 18 bytes in 8 + 8 + 2, alternating DATA1 / DATA0, each acknowledged by the host
    got = []
    for k, pid in enumerate([0x4B, 0xC3, 0x4B]):
        r = await transaction(usb_token(0x69, 0, 0))
        chunk = dev_desc[8 * k:8 * k + 8]
        assert r == [0x80] + usb_data(pid, chunk), (k, r)
        got += r[2:-2]
        await usb_host_send(dut, [0xD2])           # host ACK
        await ClockCycles(dut.clk, 4 * USB_LS_BIT)
    assert got == dev_desc
    # Status stage
    assert await transaction(usb_token(0xE1, 0, 0), usb_data(0x4B, [])) == [0x80, 0xD2]
    # A second request, shorter than the descriptor: wLength = 4 of the configuration descriptor
    assert await transaction(usb_token(0x2D, 0, 0), get_descriptor(2, 4)) == [0x80, 0xD2]
    r = await transaction(usb_token(0x69, 0, 0))
    assert r == [0x80] + usb_data(0x4B, cfg_desc[:4]), r
    await usb_host_send(dut, [0xD2])
    await ClockCycles(dut.clk, 4 * USB_LS_BIT)
    assert await read_counters(h) == [2, 4, 1, 1]
    dut._log.info(f"turnaround (bit times): {[round(g, 2) for g in gaps]}")
    assert all(2 <= g <= 7.5 for g in gaps), gaps


async def read_counters(h):
    return await h.read_dmem(0x000, 4)


# ---- 10BASE-T transmit ------------------------------------------------------------------------

def eth_decode(line, start):
    """Manchester at 6 clocks per bit from line[start] (states 'TD+TD-'): every bit cell must be
    3 clocks of the complement of the bit then 3 of the bit, with TD- = not TD+. Returns
    (bits, index after the last cell)."""
    bits, t = [], start
    while t + 6 <= len(line):
        first, second = line[t:t + 3], line[t + 3:t + 6]
        if len(set(first)) != 1 or len(set(second)) != 1 or first[0] not in ("01", "10") \
                or second[0] not in ("01", "10") or first[0] == second[0]:
            break
        bits.append(1 if second[0] == "10" else 0)
        t += 6
    return bits, t


@cocotb.test()
async def test_eth_10bt_tx(dut):
    """eth_10bt_tx.asm: 10BASE-T frames from the data memory, Manchester at 10 Mbit/s with TD- the
    complement of TD+. A receiver model checks every bit cell, no gap from the preamble to the end
    of the FCS, the preamble and SFD, the bytes, the FCS (CRC-32), TP_IDL (TD+ high 250-450 ns,
    then idle) and the normal link pulses between frames (100 ns, at the set period). One frame is
    the 1514-byte maximum, which the 2 KB data memory holds."""
    import zlib
    h = await setup(dut)
    await h.write_dmem(0x000, [0, 0, 2, 0])          # GO = 0, link pulse every 2000 clocks
    await h.load(0, assemble_file("eth_10bt_tx.asm"))
    await h.run(1)
    rng = random.Random(10)
    mac_dst, mac_src = [0xFF] * 6, [0x02, 0x00, 0x00, 0x00, 0x00, 0x01]
    frames = [mac_dst + mac_src + [0x08, 0x00] + [rng.randrange(256) for _ in range(46)],
              mac_dst + mac_src + [0x88, 0xB5] + [rng.randrange(256) for _ in range(1500)]]
    line = []
    stop = [False]

    async def rec():
        while not stop[0]:
            await ClockCycles(dut.clk, 1)
            line.append(pad(dut, 0) + pad(dut, 1))

    cocotb.start_soon(rec())
    await ClockCycles(dut.clk, 5000)                  # link pulses only
    for n, fr in enumerate(frames):
        await h.write_dmem(0x010, fr)
        t0 = len(line)
        await h.write_dmem(0x000, [len(fr) & 0xFF, len(fr) >> 8])   # GO = length
        for _ in range(400):
            await ClockCycles(dut.clk, 500)
            if await h.read_dmem(0x000, 2) == [0, 0]:
                break
        else:
            raise AssertionError("GO never cleared")
        await ClockCycles(dut.clk, 3000)
        start = next(i for i in range(t0, len(line)) if line[i] == "01")   # first half of bit 1
        bits, end = eth_decode(line, start)
        want = fr + list(zlib.crc32(bytes(fr)).to_bytes(4, "little"))
        nbits = 64 + 8 * len(want)
        assert len(bits) == nbits, (n, len(bits), nbits, line[end:end + 8])
        got = [sum(bits[i + j] << j for j in range(8)) for i in range(0, nbits, 8)]
        assert got[:8] == [0x55] * 7 + [0xD5], got[:8]
        assert got[8:] == want, n
        tp = 0
        while line[end + tp] == "10":
            tp += 1
        if bits[-1] == 1:                              # the last half-bit was already high
            tp += 3
        assert 15 <= tp <= 27, f"TP_IDL {tp} clocks"
        assert line[end + tp - (3 if bits[-1] else 0)] == "00", line[end + tp - 3:end + tp + 3]
        dut._log.info(f"frame {n}: {len(fr)} bytes + FCS ok, TP_IDL {tp} clocks")
    stop[0] = True
    assert await h.read_dmem(0x004, 2) == [2, 0]
    # link pulses: 6 clocks of TD+ high between idle, about 2000 clocks apart, outside the frames
    s = "".join("H" if x == "10" else ("0" if x == "00" else "x") for x in line[:5000])
    pulses = [m.start() for m in re.finditer(r"0H{6}0", s)]
    assert len(pulses) >= 2 and "x" not in s, (pulses, s.count("x"))
    gaps = [b - a for a, b in zip(pulses, pulses[1:])]
    assert all(1990 <= g <= 2030 for g in gaps), gaps
