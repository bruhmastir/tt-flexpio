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
