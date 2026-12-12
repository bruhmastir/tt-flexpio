#!/usr/bin/env python3
"""Directed checks of the v3 reference model. Run: python3 test_model.py (or pytest)."""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "..", "assembling"))
from assembler import assemble          # noqa: E402
from flexpio_model import Chip, alu     # noqa: E402


def chip_with(*progs, owners=()):
    ch = Chip(len(progs))
    for i, p in enumerate(progs):
        ch.write_imem(i, 0, assemble(p))
    for g, i, c in owners:
        ch.set_owner(g, i, c)
    ch.restart()
    return ch


def test_alu():
    assert alu(0x7, 0x8001, 1)[0] == 0x0003           # ROL
    assert alu(0x8, 0x0003, 1)[0] == 0x8001           # ROR
    assert alu(0xA, 0x1234, 0)[0] == 0x3412           # SWAP bytes
    assert alu(0xB, 0x0001, 0)[0] == 0x8000           # BREV
    assert alu(0xD, 0x0180, 0)[0] == 0x8001           # BREVB
    assert alu(0xC, 0x0007, 0)[0] == 1                # PAR
    assert alu(0xE, 1, 1)[1] is False                 # reserved: no write


def test_loop_and_cycles():
    ch = chip_with("""
        LDI  R1, 5
        LDI  R2, 0
loop:   ADD  R2, R2, 3
        DJNZ R1, loop
        SUB  R3, R2, -1
end:    JMP  end
    """)
    ch.run_until(lambda: ch.cores[0].pc == 5 and ch.cores[0].busy == 0, 200)
    c = ch.cores[0]
    assert c.r[2] == 15 and c.r[1] == 0 and c.r[3] == 16
    # 2 LDI + 5 x (ADD 1 + DJNZ 2) + SUB 1 = 18 cycles to reach the JMP
    assert c.cycles == 18, c.cycles


def test_memory_and_cstore():
    ch = chip_with("""
        LDI   R7, 0x1234
        STORE.W R7, [0x100]
        LDI   R2, 15
        STORE R2, [0x101]
        LOAD.W R3, [0x100]
        LDI   R4, 0x3FE
        STORE R2, [R4]+
        STORE R2, [R4]+
        LOAD  R5, [R4]          ; wraps to 0
        LDI   R8, 20                ; patch word 20 of core 1: LDI R9, 0x77 = 0x80480077
        LDI   R9, 0x8048
        LDI   R10, 0x0077
        CSTORE 1, R8, R9, R10
end:    JMP   end
    """, """
spin:   JMP spin
    """)
    ch.write_dmem(0, [0xAB])
    ch.run_until(lambda: ch.cores[0].retired >= 14, 200)
    c = ch.cores[0]
    assert c.r[3] == 0x0F34 and c.r[4] == 0x400 and c.r[5] == 0xAB
    assert ch.dmem[0x3FE] == 15 and ch.dmem[0x3FF] == 15
    assert ch.imem[1][20] == assemble("LDI R9, 0x77")[0]


def test_pins_owners_sideset():
    ch = chip_with("""
        PINOWN R1, UIO, CLAIM, 0x0F
        OUT_I  UIO, 0b0101, 0b1111
        OUT_I  UIO, 0xFF, 0xF0          ; not mine: fault, nothing changes
        NOP SIDE 3                     ; side-set pins 0-1
        PINOWN R2, UIO, FREE, 0x03
end:    JMP end
    """, """
        PINOWN R1, UIO, CLAIM, 0xFF     ; gets only 4-7 if core 0 already holds 0-3
end:    JMP end
    """)
    ch.cores[1].halted = True
    ch.run_until(lambda: ch.cores[0].retired >= 1, 50)
    ch.run(0b10)
    ch.run_until(lambda: ch.cores[0].retired >= 5 and ch.cores[1].retired >= 1, 100)
    c0, c1 = ch.cores
    assert c0.r[1] == 0x0F and c1.r[1] == 0xF0
    assert c0.fault and not c1.fault
    assert ch.pins.uio_out & 0x0F == 0b0111 and ch.pins.uio_oe & 0x0F == 0b1100   # 0-1 freed: high-Z
    assert c0.r[2] == 0x0C


def test_mailbox():
    ch = chip_with("""
        LDI  R1, 0x1234
        SEND 1, R1
        SEND 1, R1
        SEND 1, R1              ; stalls until core 1 takes one
        MBOX R2, OUT
end:    JMP end
    """, """
        DELAY 20
        RECV R3, 0
        RECV R4, 0
end:    JMP end
    """)
    ch.run_until(lambda: ch.cores[0].pc == 5 and ch.cores[1].pc == 3, 200)
    assert ch.cores[1].r[3] == 0x1234 and ch.cores[1].r[4] == 0x1234
    assert ch.cores[0].cycles > 20


if __name__ == "__main__":
    for name, fn in list(globals().items()):
        if name.startswith("test_"):
            fn()
            print("ok", name)
