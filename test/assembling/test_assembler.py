#!/usr/bin/env python3
"""Self-check for the v3 assembler: programs written in assembly must give exactly the words that
the hand encoders below build from the spec's field tables, and the v2 forms that are kept must
mean the same thing. Run: python3 test_assembler.py   (or: pytest test_assembler.py)"""

import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

from assembler import AsmError, assemble  # noqa: E402


# ---- hand encodings from the spec's field tables (copied from test/step0/gen.py on v3-step0) ----
def ldi(rd, imm):      return (0b100000<<26)|(rd<<19)|(imm&0xFFFF)
def alui(op, rd, ra, imm): return (0b100011<<26)|(rd<<19)|(ra<<15)|((imm&0x7FF)<<4)|op
def alu(op, rd, ra, rb):   return (0b100010<<26)|(rd<<19)|(ra<<15)|(rb<<11)|op
def djnz(ra, t):       return (0b110111<<26)|(ra<<17)|t
def jmp(t):            return (0b110000<<26)|t
def bri(c, ra, imm, t):return (0b110101<<26)|(c<<21)|(ra<<17)|(imm<<9)|t
def br(c, ra, rb, t):  return (0b110100<<26)|(c<<21)|(ra<<17)|(rb<<13)|t
def brbit(ra, n, v, t):return (0b110110<<26)|(v<<21)|(ra<<17)|(n<<13)|t
def load(rd, ra, base, w=0, inc=0):  return (0b010100<<26)|(rd<<19)|(ra<<15)|(base<<5)|(inc<<4)|(w<<3)
def store(rs, ra, base, w=0, inc=0): return (0b010101<<26)|(rs<<19)|(ra<<15)|(base<<5)|(inc<<4)|(w<<3)
def cstore(core, raddr, rhi, rlo):   return (0b011101<<26)|(rhi<<19)|(raddr<<15)|(rlo<<11)|(core<<8)
def out(ra):           return (0b000011<<26)|(ra<<15)
EQ,NE,LT,GE=0,1,2,3

c0 = [
 ldi(6, 0x5A),            # 0
 ldi(1, 5),               # 1  loop count
 ldi(2, 0),               # 2
 alui(0, 2, 2, 3),        # 3  R2 += 3
 djnz(1, 3),              # 4
 ldi(7, 0x1234),          # 5
 store(7, 0, 0x100, w=1), # 6  word 0x1234 at 0x100
 store(2, 0, 0x101),      # 7  byte 15 at 0x101 (high byte of that word)
 load(3, 0, 0x101),       # 8  R3 = 15 (same-core forward / readback)
 alu(9, 8, 3, 0),         # 9  R8 = ~R3
 alui(0xB, 9, 3, 0),      # 10 R9 = BREV(15) = 0xF000
 brbit(9, 15, 1, 13),     # 11 taken
 out(0),                  # 12 (skipped)
 store(2, 0, 0x002),      # 13 flag for core 1: byte 15 at 2
 jmp(20),                 # 14
]
c0 += [0]*(20-len(c0)) + [jmp(20)]      # 20: spin until core 1 patches it
c1 = [
 ldi(5, 2),               # 0
 load(4, 5, 0),           # 1  R4 = byte at 2
 bri(NE, 4, 15, 1),       # 2  wait for core 0
 load(10, 0, 0x100, w=1), # 3  R10 = 0x0F34 (byte 0x101 overwritten by 15)
 ldi(11, 0x0F34),         # 4
 br(NE, 10, 11, 4),       # 5  hang on mismatch (spins at 4-5)
 out(4),                  # 6  uio = 15
 ldi(12, 20),             # 7  patch core 0 word 20 = OUT R6, word 21 = JMP 21
 ldi(13, (out(6)>>16)&0xFFFF), ldi(14, out(6)&0xFFFF),   # 8, 9
 ldi(15, 21),             # 10
 ldi(1, (jmp(21)>>16)&0xFFFF), ldi(2, jmp(21)&0xFFFF),   # 11, 12
 cstore(0, 15, 1, 2),     # 13 word 21 first
 cstore(0, 12, 13, 14),   # 14 then word 20
 jmp(15),                 # 15
]
c0[10] = alu(0xB, 9, 3, 0)   # gen.py used the immediate form for BREV; unary ops ignore the operand, the assembler emits the register form

STEP0_C0 = """
        LDI   R6, 0x5A
        LDI   R1, 5
        LDI   R2, 0
loop:   ADD   R2, R2, 3
        DJNZ  R1, loop
        LDI   R7, 0x1234
        STORE.W R7, [0x100]
        STORE R2, [0x101]
        LOAD  R3, [0x101]
        NOT   R8, R3
        BREV  R9, R3
        BRBIT R9, 15, 1, skip
        OUT_P R0, UIO, R0
skip:   STORE R2, [2]
        JMP   20
.org 20
        JMP   20
"""

STEP0_C1 = """
        LDI   R5, 2
poll:   LOAD  R4, [R5]
        BR    NE, R4, 15, poll
        LOAD.W R10, [0x100]
check:  LDI   R11, 0x0F34
        BR    NE, R10, R11, check
        OUT_P R4, UIO, R0
        LDI   R12, 20
        LDI   R13, 0x0C03         ; OUT_P R6 (as the stand-in OUT R6), high half
        LDI   R14, 0x0000
        LDI   R15, 21
        LDI   R1, 0xC000
        LDI   R2, 21
        CSTORE 0, R15, R1, R2
        CSTORE 0, R12, R13, R14
here:   JMP   here
"""


def test_step0_programs():
    got0 = assemble(STEP0_C0)
    got1 = assemble(STEP0_C1)
    # gen.py's OUT stand-in is OUT_P with the value in Ra and no mask: same opcode and Ra field
    assert got0 == c0, [f"{i}: {a:08x} {b:08x}" for i, (a, b) in enumerate(zip(got0, c0)) if a != b]
    assert got1 == c1, [f"{i}: {a:08x} {b:08x}" for i, (a, b) in enumerate(zip(got1, c1)) if a != b]


def test_fields():
    w = assemble("OUT_S R3, UO2, 16, MSB, CLK UIO5, CPHA SIDE 2")[0]
    assert w >> 26 == 0b000111 and (w >> 23) & 7 == 0b110
    assert (w >> 19) & 15 == 3 and (w >> 14) & 31 == 10 and (w >> 9) & 31 == 5
    assert (w >> 5) & 15 == 0 and w & 31 == 0b01011
    w = assemble("PINOWN R2, UO, FREE, 0x7F")[0]
    assert w >> 26 == 0b000101 and (w >> 19) & 15 == 2 and (w >> 7) & 255 == 0x7F and (w >> 5) & 1 and (w >> 4) & 1 and w & 3 == 1
    w = assemble("WAIT UI, 0x10, 0x30, R9")[0]
    assert w >> 26 == 0b010001 and (w >> 19) & 15 == 9 and (w >> 11) & 255 == 0x10 and (w >> 3) & 255 == 0x30 and (w >> 2) & 1 and w & 3 == 2
    w = assemble("SUB R1, R2, -1")[0]
    assert w >> 26 == 0b100011 and (w >> 4) & 0x7FF == 0x7FF and w & 15 == 1
    w = assemble("LOAD.W R1, [0x3FE + R4]+")[0]
    assert (w >> 5) & 0x3FF == 0x3FE and (w >> 15) & 15 == 4 and (w >> 4) & 1 and (w >> 3) & 1
    assert assemble("DELAY 65536")[0] & 0xFFFF == 0xFFFF and assemble("DELAY 0") == []
    assert assemble("RATE 65536")[0] & 0xFFFF == 0


def test_v2_forms():
    # same meaning as v2: uio group, one level for every masked pin, shift by 1, CLK on pin - 1
    assert assemble("OUT_I 1, 0b1011, Z") == assemble("OUT_I UIO, 0b1011, 0b1011, Z")
    assert assemble("OUT_I 0, 0b1011") == assemble("OUT_I UIO, 0, 0b1011")
    assert assemble("OUT_P R4, R1") == assemble("OUT_P R4, UIO, R1")
    assert assemble("IN_P R2, R3") == assemble("IN_P R2, UIO, R3")
    assert assemble("WAIT R1, R2, R3") == assemble("WAIT R1, UIO, R2, R3")
    assert assemble("SHR R1, R2") == assemble("SHR R1, R2, 1")
    assert assemble("OUT_S R1, 3, 8, MSB, CLK") == assemble("OUT_S R1, 3, 8, MSB, CLK 4")
    assert assemble("IN_S R1, 3, 8, MSB, CLK") == assemble("IN_S R1, 3, 8, MSB, CLK 2")


def test_errors():
    for src, frag in (("PAGE CODE, 1", "v2 instruction"), ("JMPA R1, R2, EQZ", "v2 instruction"),
                      ("RATE R1, R2", "RATE Rn"), ("PINOWN R1, R2", "CLAIM|FREE"),
                      ("PUSH R1", "deferred"), ("LDI R16, 1", "R0-R15"), ("JMP 512", "out of range"),
                      ("LOAD R1, R2, L", "operand"), ("ADD R1, R2, 1024", "out of range"),
                      ("NOP SIDE 4", "0..3"), (".org 513", ".org")):
        try:
            assemble(src)
        except AsmError as e:
            assert frag in str(e), (src, str(e))
        else:
            raise AssertionError(f"no error for {src!r}")


if __name__ == "__main__":
    for name, fn in list(globals().items()):
        if name.startswith("test_"):
            fn()
            print("ok", name)
