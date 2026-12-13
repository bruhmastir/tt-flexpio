"""Tests added after the decision-18 mutation runs (tools/mutate.py, verif/mutation.md): each one
closes a gap a surviving mutant showed. The mutant ids are in the docstrings.
"""
import cocotb
from cocotb.triggers import ClockCycles

from test import setup, pop_all  # noqa: F401  (test/test.py helpers)


def crc16_arc_lsb(value, bits, crc=0):
    """The CRC unit's reset configuration (CRC-16/ARC, reflected 0xA001), bits of value LSB first."""
    for i in range(bits):
        fb = (crc ^ (value >> i)) & 1
        crc >>= 1
        if fb:
            crc ^= 0xA001
    return crc


async def irq_pin(dut, settle=8):
    await ClockCycles(dut.clk, settle)
    return (int(dut.uo_out.value) >> 7) & 1


@cocotb.test()
async def test_wp_core1(dut):
    """Write protection on core 1 (mutants wp5, wp7): its STORE into a protected quarter is dropped
    and sets core 1's flag (bit 5) only; core 0 may still write that quarter."""
    h = await setup(dut)
    await h.write_dmem(0x400, [0] * 4)
    await h.write_cfg(0x07, [0b1011_1111])          # core 1 may not write quarter 2 (0x400-0x5FF)
    await h.load(0, """
        LDI R1, 0x1234
        LDI R3, 0x400
        STORE.W R1, [R3]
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
    assert await h.read_dmem(0x400, 4) == [0x34, 0x12, 0, 0], "core 0 allowed, core 1 blocked"
    assert await h.read_cfg(0x06) == [0b0010_0000], "core 1's write-protect fault only"


@cocotb.test()
async def test_irq_enable_and_threshold(dut):
    """IRQ pin sources (mutants host5, host8): an IRQ instruction of a core whose enable is off
    does not raise the pin (but sets its STATUS flag); the level source with threshold 0 means 8
    bytes, not 0."""
    h = await setup(dut)
    await h.load(0, """
        IRQ
end:    JMP end
    """)
    await h.write_cfg(0x09, [0x02])                 # only core 1's IRQ instruction
    await h.run(1)
    await ClockCycles(dut.clk, 40)
    assert await irq_pin(dut) == 0, "core 0's IRQ is not enabled"
    st = await h.status4()
    assert st[1] & 1, f"core 0's IRQ flag is set anyway: {st}"
    await h.halt(1)
    await h.write_cfg(0x09, [0x01])                 # now core 0's: the next IRQ raises the pin
    await h.restart(1)
    await ClockCycles(dut.clk, 40)
    assert await irq_pin(dut) == 1, "core 0's IRQ, enabled"
    await h.status4()
    assert await irq_pin(dut) == 0, "STATUS clears it"
    await h.halt(1)

    # level source, threshold field 0 = 8 bytes
    await h.load(0, """
        LDI R1, 7
        LDI R2, 0x40
loop:   PUSH R2
        ADD R2, R2, #1
        DJNZ R1, loop
        PULL R3             ; wait for the host
        PUSH R3
end:    JMP end
    """)
    await h.restart(1)
    await h.write_cfg(0x09, [0x04])                 # core 0's FIFO level, threshold 0 (= 8)
    await ClockCycles(dut.clk, 80)
    assert (await h.status4())[2] & 0x0F == 7
    assert await irq_pin(dut) == 0, "7 bytes are below the default threshold of 8"
    await h.push(0, [0x99])
    await ClockCycles(dut.clk, 40)
    assert await irq_pin(dut) == 1, "8 bytes reach it"
    assert await pop_all(h, 0) == [0x40, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x99]
    assert await irq_pin(dut) == 0


@cocotb.test()
async def test_crc_16bit_instruction(dut):
    """CRC Rs, 16 (n field 0) shifts all 16 bits (mutant crc3), and equals two 8-bit steps."""
    h = await setup(dut)
    await h.load(0, """
        LDI R1, 0xB4C7
        CRC R1, 16, LSB
        CRCRD R2, L, CLR
        LDI R3, 0xC7
        CRC R3, 8, LSB
        LDI R3, 0xB4
        CRC R3, 8, LSB
        CRCRD R4, L, CLR
end:    JMP end
    """)
    await h.run(1)
    await ClockCycles(dut.clk, 120)
    r = (await h.peek(0))["regs"]
    want = crc16_arc_lsb(0xB4C7, 16)
    assert r[2] == want, f"CRC 16 bits: {r[2]:04X}, expected {want:04X}"
    assert r[4] == want, f"two 8-bit CRCs: {r[4]:04X}, expected {want:04X}"


@cocotb.test()
async def test_crc_feed_skips_stuff_bits(dut):
    """SERMODE STUFF, CRC: the CRC of a sent word counts its data bits only, not the stuff bits
    the line code inserts (mutant line10); it matches CRC over the same word."""
    h = await setup(dut)
    await h.write_cfg(0x00, [0x00, 0xFE])           # uio 0 to core 0
    await h.load(0, """
        RATE 4
        SERMODE STUFF, CRC
        CRCRD R0, L, CLR
        LDI R1, 0xFFFF          ; sixteen 1s: two stuff bits go out
        OUT_S R1, 0, 16
        CRCRD R2, L, CLR
        SERMODE PLAIN
        CRC R1, 16, LSB
        CRCRD R3, L, CLR
end:    JMP end
    """)
    await h.run(1)
    await ClockCycles(dut.clk, 200)
    r = (await h.peek(0))["regs"]
    want = crc16_arc_lsb(0xFFFF, 16)
    assert r[3] == want, f"CRC instruction: {r[3]:04X}, expected {want:04X}"
    assert r[2] == want, f"serial feed: {r[2]:04X}, expected {want:04X}"


@cocotb.test()
async def test_nrzi_restarts_after_code_change(dut):
    """A SERMODE that changes the line code puts NRZI back at idle (line high) (mutant line8):
    after a 0 bit left the line low, PLAIN then NRZI again sends eight 1s as a high line."""
    h = await setup(dut)
    await h.write_cfg(0x00, [0x00, 0xFE])
    await h.load(0, """
        RATE 4
        SERMODE NRZI
        LDI R1, 0
        OUT_S R1, 0, 1          ; one 0: the line toggles low
        SERMODE PLAIN
        SERMODE NRZI
        LDI R1, 0xFF
        OUT_S R1, 0, 8          ; 1s keep the line where it is
end:    JMP end
    """)
    await h.run(1)
    trace = []
    for _ in range(150):
        await ClockCycles(dut.clk, 1)
        trace.append(int(dut.uio_out.value) & 1)
    t = "".join(map(str, trace))
    dut._log.info(t)
    # the 0 bit: low at the start; then the eight 1s from idle: 32 clocks high (low if NRZI kept the old level)
    assert "1" * 32 in t, t
    assert t.index("1" * 32) > 0 and t[0] == "0", t


@cocotb.test()
async def test_chained_out_then_in(dut):
    """An IN_S right after a chained OUT_S waits for that transfer, then runs its own (mutant chain2:
    a done cycle at the end of the chained transfer completed the waiting IN_S with no bits read)."""
    h = await setup(dut)
    await h.write_cfg(0x00, [0x00, 0xFE])
    dut.uio_in.value = 0x02                         # uio 1 high: IN_S reads all 1s
    await h.load(0, """
        RATE 4
        SERMODE PLAIN, CHAIN
        LDI R1, 0x55
        OUT_S R1, 0, 8          ; completes at once; the transfer runs on
        IN_S R2, 1, 8           ; waits for it, then runs its own transfer
end:    JMP end
    """)
    await h.run(1)
    await ClockCycles(dut.clk, 250)
    r = (await h.peek(0))["regs"]
    assert r[2] == 0xFF, f"IN_S read {r[2]:04X}"


@cocotb.test()
async def test_serial_every_length(dut):
    """IN_S of every length 1-16 (the bit count field, 0 = 16) reads that many bits, right-aligned
    (LSB first) or left-to-right (MSB first); OUT_S runs at the fastest rates, N = 1 and 2."""
    h = await setup(dut)
    await h.write_cfg(0x00, [0x00, 0xFE])
    dut.uio_in.value = 0x02                         # uio 1 high: every bit read is 1
    src = ["        RATE 6", "        LDI R5, 0x100"]
    for n in range(1, 17):
        src += [f"        IN_S R1, 1, {n}", "        STORE.W R1, [R5]+"]
    for n in range(1, 17):
        src += [f"        IN_S R1, 1, {n}, MSB", "        STORE.W R1, [R5]+"]
    src += ["        LDI R2, 0xA5", "        RATE 1", "        OUT_S R2, 0, 8",
            "        RATE 2", "        OUT_S R2, 0, 8, MSB", "        LDI R3, 1", "end:    JMP end"]
    await h.load(0, "\n".join(src))
    await h.run(1)
    await ClockCycles(dut.clk, 32 * (16 * 6 + 4) + 200)
    r = (await h.peek(0))["regs"]
    assert r[3] == 1, "the program did not finish"
    got = await h.read_dmem(0x100, 64)
    words = [got[2 * i] | (got[2 * i + 1] << 8) for i in range(32)]
    want = [(1 << n) - 1 for n in range(1, 17)] * 2
    assert words == want, [f"{w:04X}" for w in words]


@cocotb.test()
async def test_crc_feed_overlap_ones(dut):
    """Like test.py's test_crc_feed_overlap, but the CRC instruction's 16 bits are 1s too (mutant
    fix1: the instruction's shift register moved on while a fed bit went in, losing one of its
    bits, which the all-0 data there could not show). Polynomial 0x80000000 reflected, start 0: the
    register is a plain shift register, so all 8 + 16 ones must be in it."""
    h = await setup(dut)
    await h.write_cfg(0x00, [0x00, 0xFE])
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
        LDI R4, 0xFFFF
        OUT_S R3, 0, 8, PAIR 0
        CRC R4, 16, LSB
        DELAY 60
        CRCRD R1, L
        CRCRD R2, H
end:    JMP end
        """)
        await h.restart(1)
        await ClockCycles(dut.clk, 300)
        r = (await h.peek(0))["regs"]
        v = (r[2] << 16) | r[1]
        assert bin(v).count("1") == 24, f"RATE {rate}: {v:#010x} holds {bin(v).count('1')} of 24 ones"


# ---------------------------------------------------------------------------------------------
# Tests added after the second challenge review (2026-12-13): each closes a coverage point that
# no test reached (verif/coverage.md). They check behaviour, so they also run on the gate-level
# netlist; where an internal signal shows that the case really happened, that check runs on the
# RTL only (the netlist has no such names).

from cocotb.triggers import RisingEdge  # noqa: E402
from test import wait_pc, record  # noqa: E402


def rtl_signal(dut, path, module=False):
    """An internal RTL object (dotted path under tb, "g_core[0]" style indices allowed), or None
    on the gate-level netlist."""
    obj = dut
    try:
        for p in path.split("."):
            if p.endswith("]"):
                name, idx = p[:-1].split("[")
                obj = getattr(obj, name)[int(idx)]
            else:
                obj = getattr(obj, p)
        if not module:
            int(obj.value)
    except (AttributeError, ValueError, TypeError, IndexError, KeyError):
        return None
    return obj


class Seen:
    """Counts the clocks in which an internal signal (or a function of it) is 1. RTL only."""

    def __init__(self, dut, path, pred=lambda v: v != 0):
        self.sig, self.n, self.pred = rtl_signal(dut, path), 0, pred
        self.stop = False
        if self.sig is not None:
            cocotb.start_soon(self._run(dut))

    async def _run(self, dut):
        while not self.stop:
            await RisingEdge(dut.clk)
            try:
                if self.pred(int(self.sig.value)):
                    self.n += 1
            except ValueError:
                pass

    def check(self, what):
        self.stop = True
        if self.sig is not None:
            assert self.n > 0, f"{what} never happened"


@cocotb.test()
async def test_dmem_cross_read(dut):
    """One core reads the data-memory word the other core writes in the same clock (dmem.v
    "write-through", decision N2): the reader gets the old word before and the new word from that
    clock on, never anything else. Each core is the reader once. The coincidence is made by
    starting both cores in the same clock with programs of the same length; the reader repeats
    its LOAD so one of them lands in the writer's clock."""
    h = await setup(dut)
    for writer in (0, 1):
        reader = 1 - writer
        seen = Seen(dut, f"flexpio.u_dmem.x{reader}")
        for k in range(4):                          # where the STORE sits among the reader's LOADs
            await h.halt(3)
            await h.write_dmem(0x60, [0x34, 0x12])
            nops_before, nops_after = "NOP\n" * k, "NOP\n" * (4 - k)
            await h.load(writer, f"""
        LDI R1, 0xBEEF
        {nops_before}
        STORE.W R1, [0x60]
        {nops_after}
end:    JMP end
            """)
            await h.load(reader, """
        LDI R1, 0
        LOAD.W R4, [0x60]
        LOAD.W R5, [0x60]
        LOAD.W R6, [0x60]
        LOAD.W R7, [0x60]
        LOAD.W R8, [0x60]
end:    JMP end
            """)
            await h.restart(3)
            p = await wait_pc(h, reader, 6)
            await wait_pc(h, writer, 6)
            got = p["regs"][4:9]
            j = next((i for i, v in enumerate(got) if v != 0x1234), len(got))
            assert all(v == 0x1234 for v in got[:j]) and all(v == 0xBEEF for v in got[j:]), \
                f"reader core {reader}, offset {k}: {[hex(v) for v in got]} (old words, then only new)"
            assert await h.read_dmem(0x60, 2) == [0xEF, 0xBE]
        seen.check(f"core {reader} reading the word core {writer} writes in the same clock")


@cocotb.test()
async def test_wp_both_cores_same_cycle(dut):
    """Both cores STORE into a quarter neither may write, in the same clock: both STOREs are
    dropped and both cores' write-protect flags (config 0x06 bits 2 and 5) are set."""
    h = await setup(dut)
    seen = Seen(dut, "flexpio.u_dmem.wp_fault", lambda v: v == 3)
    await h.write_dmem(0x400, [0] * 4)
    await h.write_cfg(0x06, [0xFF])
    await h.write_cfg(0x07, [0b1011_1011])          # quarter 2 (0x400-0x5FF) closed to both cores
    for c in range(2):
        await h.load(c, f"""
        LDI R1, {0x1111 * (c + 1)}
        LDI R3, {0x400 + 2 * c}
        STORE.W R1, [R3]
end:    JMP end
        """)
    await h.restart(3)
    await wait_pc(h, 0, 3)
    await wait_pc(h, 1, 3)
    assert await h.read_dmem(0x400, 4) == [0, 0, 0, 0], "both STOREs dropped"
    flags = (await h.read_cfg(0x06))[0]
    assert flags & 0x24 == 0x24, f"both cores' write-protect flags, got {flags:#04x}"
    seen.check("both cores faulting in the same clock")


@cocotb.test()
async def test_rate_register(dut):
    """RATE Rn (the register form; every program used RATE #n): the bit period comes from the
    register. OUT_S of 0x0F, LSB first, holds the line high for exactly 4 bit periods."""
    h = await setup(dut)
    await h.write_cfg(0x00, [0x00, 0xFE])          # uio0 to core 0
    for n in (6, 9):
        await h.halt(1)
        await h.load(0, f"""
        PINOWN R5, UIO, CLAIM, 0x01
        OUT_I UIO, 0, 0x01
        LDI R1, {n}
        RATE R1
        LDI R3, 0x0F
        OUT_S R3, 0, 8, LSB
        DELAY 20
end:    JMP end
        """)
        lv, stop = [], [False]
        rec = cocotb.start_soon(record(dut, 0, lv, stop))
        await h.restart(1)
        await ClockCycles(dut.clk, 8 * n + 120)
        stop[0] = True
        await rec
        runs = [len(r) for r in "".join(lv).split("0") if r and "z" not in r]
        assert 4 * n in runs, f"RATE R1 = {n}: high runs {runs}, expected one of {4 * n} clocks"


def nrzi_levels(byte, line=1):
    """NRZI, LSB first: a 0 toggles the line, a 1 keeps it (USB)."""
    out = []
    for k in range(8):
        if not (byte >> k) & 1:
            line ^= 1
        out.append(line)
    return out


@cocotb.test()
async def test_serial_in_nrzi_and_manch(dut):
    """IN_S under the NRZI and MANCH line codes (only stuffed NRZI was ever received).
    NRZI: the receiver undoes NRZI (a level change is a 0). MANCH: there is no Manchester decoder
    (docs/isa.md); the receiver samples the plain level at mid-bit, so plain levels come back as
    they are. The sender is the test, on uio2; the core waits for the first falling edge."""
    N = 16
    h = await setup(dut)
    for code, byte in (("NRZI", 0xB4), ("NRZI", 0x52), ("MANCH", 0xA6)):
        h.set_uio(0x04)                              # line idle high (NRZI: J)
        await h.halt(1)
        await h.load(0, f"""
        SERMODE PLAIN
        SERMODE {code}
        RATE {N}
        WAIT UIO, 0, 0x04
        IN_S R1, 2, 8, LSB
end:    JMP end
        """)
        await h.restart(1)
        await ClockCycles(dut.clk, 20)
        levels = nrzi_levels(byte) if code == "NRZI" else [(byte >> k) & 1 for k in range(8)]
        assert levels[0] == 0, "the first bit must make the falling edge the core waits for"
        for lvl in levels:
            h.set_uio_bit(2, lvl)
            await ClockCycles(dut.clk, N)
        h.set_uio_bit(2, 1)
        p = await wait_pc(h, 0, 5)
        got = p["regs"][1] & 0xFF
        assert got == byte, f"{code}: sent {byte:#04x}, received {got:#04x}"


@cocotb.test()
async def test_crc_feed_msb(dut):
    """The serial CRC feed on an MSB-first transfer. With polynomial 0x00000001 (normal, MSB-first
    form) and start value 0, the register is a plain left shift register of the fed bits, so after
    OUT_S of one byte MSB first it holds exactly that byte (an LSB-first feed would reverse it)."""
    h = await setup(dut)
    await h.write_cfg(0x00, [0x00, 0xFE])          # uio0 to core 0
    for byte in (0xA5, 0x1E):
        await h.halt(1)
        await h.load(0, f"""
        LDI R12, 0
        LDI R13, 1
        CRCCFG R12, R13, POLY
        CRCCFG R12, R12, INIT
        CRCRD R0, L, CLR
        PINOWN R5, UIO, CLAIM, 0x01
        RATE 3
        SERMODE PLAIN, CRC
        LDI R3, {byte}
        OUT_S R3, 0, 8, MSB
        CRCRD R1, L
        CRCRD R2, H
end:    JMP end
        """)
        await h.restart(1)
        p = await wait_pc(h, 0, 12)
        assert (p["regs"][2], p["regs"][1]) == (0, byte), \
            f"MSB-first feed of {byte:#04x}: CRC register {p['regs'][2]:04x}{p['regs'][1]:04x}"


@cocotb.test()
async def test_c2h_push_full_wait(dut):
    """A core's PUSH into a full core-to-host FIFO (8 bytes) waits until the host pops: 12 bytes
    pushed with the host idle stop the core at the ninth; after POPs all 12 arrive, in order."""
    h = await setup(dut)
    await h.load(0, """
        LDI R1, 0x30
        LDI R2, 12
loop:   PUSH R1
        ADD R1, R1, 1
        DJNZ R2, loop
end:    JMP end
    """)
    await h.run(1)
    await ClockCycles(dut.clk, 200)
    p = await h.peek(0)
    assert p["pc"] != 5 and p["regs"][2] == 4, f"waiting at the ninth PUSH: pc {p['pc']}, R2 {p['regs'][2]}"
    got = await pop_all(h, 0, 8)
    await ClockCycles(dut.clk, 100)
    await wait_pc(h, 0, 5)
    got += await pop_all(h, 0)
    assert got == list(range(0x30, 0x3C)), [hex(v) for v in got]


DELAY_BY_R6 = """
        MOV R2, R6                  ; wait R6 + a constant clocks (R6 >= 2)
        SHR R2, R2, 1
        BRBIT R6, 0, 0, even
        NOP
even:
d:      DJNZ R2, d
"""


@cocotb.test()
async def test_fifo_read_write_same_clock(dut):
    """Each host FIFO read and written in the same clock, with no byte lost, duplicated or
    reordered. The core watches the host's chip select (ui[7]) and acts a sweep of delays after
    each transaction starts, one clock apart, so one of its PUSHes lands in the clock of a host
    POP's read (core to host) and one of its PULLs in the clock of a host PUSH's write (host to
    core)."""
    h = await setup(dut)
    c2h = rtl_signal(dut, "flexpio.g_core[0].u_c2h", module=True)
    h2c = rtl_signal(dut, "flexpio.g_core[0].u_h2c", module=True)
    same = {"c2h": 0, "h2c": 0}

    async def watch():
        while True:
            await RisingEdge(dut.clk)
            for name, f in (("c2h", c2h), ("h2c", h2c)):
                if int(f.do_wr.value) and int(f.do_rd.value):
                    same[name] += 1
    if c2h is not None:
        cocotb.start_soon(watch())
    first, n = 120, 300

    # core to host: one PUSH per host POP transaction, R6 clocks after the transaction starts
    await h.load(0, f"""
        LDI R1, 0
        LDI R6, {first}
next:   WAIT UI, 0, 0x80            ; CS_N low: a host transaction starts
{DELAY_BY_R6}
        PUSH R1
        ADD R1, R1, 1
        WAIT UI, 0x80, 0x80         ; CS_N high: it ended
        ADD R6, R6, 1
        JMP next
    """)
    await h.run(1)
    got = []
    for _ in range(n):
        got += await pop_all(h, 0, 8)
    got += await pop_all(h, 0, 8)
    assert got == [v & 0xFF for v in range(len(got))] and len(got) >= n - 2, \
        f"core to host: {len(got)} bytes, first wrong at {next((i for i, v in enumerate(got) if v != i & 0xFF), None)}"

    # host to core: two bytes per host PUSH transaction; the core's first PULL comes R6 clocks
    # after the transaction starts, the second after the transaction
    await h.halt(1)
    await h.load(0, f"""
        LDI R3, 0
        LDI R4, 0
        LDI R5, 0
        LDI R6, {first}
next:   WAIT UI, 0, 0x80
{DELAY_BY_R6}
        PULL R1
        ADD R3, R3, R1
        XOR R4, R4, R1
        SHL R4, R4, 1
        ADD R5, R5, 1
        PULL R1
        ADD R3, R3, R1
        XOR R4, R4, R1
        SHL R4, R4, 1
        ADD R5, R5, 1
        WAIT UI, 0x80, 0x80
        ADD R6, R6, 1
        JMP next
    """)
    await h.restart(1)
    sent = []
    for i in range(180):                            # delays 120-299: inside the 4-byte transaction
        pair = [(7 * i + 1) & 0xFF, (13 * i + 5) & 0xFF]
        await h.push(0, pair)
        sent += pair
        await ClockCycles(dut.clk, 320)             # the core is done before the next one
    await ClockCycles(dut.clk, 200)
    p = await h.peek(0)
    x = 0
    for v in sent:
        x = ((x ^ v) << 1) & 0xFFFF
    assert (p["regs"][5], p["regs"][3], p["regs"][4]) == (len(sent), sum(sent) & 0xFFFF, x), \
        f"host to core: count/sum/xor {p['regs'][5]}, {p['regs'][3]:#06x}, {p['regs'][4]:#06x}"
    assert (await h.read_cfg(0x06))[0] & 0x80 == 0, "no host-to-core overrun"

    if c2h is not None:
        assert same["c2h"] > 0, "the core-to-host FIFO was never read and written in one clock"
        assert same["h2c"] > 0, "the host-to-core FIFO was never read and written in one clock"


@cocotb.test()
async def test_in_s_behind_two_chained(dut):
    """IN_S issued while a chained OUT_S runs and a second one is held (SERMODE CHAIN): IN_S is not
    chained, so it waits for both to finish, then receives. The test holds uio2 at 1 and checks
    that uio0 sent both bytes in full before the IN_S completed with 0xFF."""
    h = await setup(dut)
    seen = Seen(dut, "flexpio.g_core[0].u_core.u_serial.h_valid")
    run = rtl_signal(dut, "flexpio.g_core[0].u_core.u_serial.is_in_s")
    await h.write_cfg(0x00, [0x00, 0xFE])          # uio0 to core 0
    h.set_uio_bit(2, 1)
    await h.load(0, """
        PINOWN R5, UIO, CLAIM, 0x01
        OUT_I UIO, 0, 0x01
        RATE 4
        SERMODE PLAIN, CHAIN
        LDI R3, 0x0F
        LDI R4, 0xF0
        OUT_S R3, 0, 8, LSB
        OUT_S R4, 0, 8, LSB
        IN_S R1, 2, 8, LSB
end:    JMP end
    """)
    lv, stop = [], [False]
    rec = cocotb.start_soon(record(dut, 0, lv, stop))
    await h.restart(1)
    p = await wait_pc(h, 0, 9)
    stop[0] = True
    await rec
    assert p["regs"][1] & 0xFF == 0xFF, f"IN_S got {p['regs'][1]:#06x}"
    line = "".join(lv).replace("z", "")
    sent = line.lstrip("0")                         # LSB first: 1111 0000, then 0000 1111
    assert sent.startswith("1" * 16 + "0" * 32 + "1" * 16 + "0"), \
        f"0x0F then 0xF0 sent back to back: {sent[:80]}"
    seen.check("a held chained transfer")
