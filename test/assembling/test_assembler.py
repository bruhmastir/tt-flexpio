#!/usr/bin/env python3
"""Self-check for the assembler: the hand-assembled programs from test/test.py, written as assembly,
must give exactly the same words. Run: python3 test_assembler.py   (or: pytest test_assembler.py)"""

import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

from assembler import AsmError, assemble  # noqa: E402

LOADER_A = """
    LDI   R4, 0xA5
    LDI   R1, 0x0F
    OUT_P R4, R1          ; pins 3:0 = 0101
    DELAY 1024
    LDI   R4, 0x5A
    OUT_P R4, R1
end: JMP  end
"""

DEBUG = """
        LDI  R1, 5
        LDI  R2, 3
        ADD  R3, R1, R2
        SUB  R4, R1, R2
        AND  R5, R1, R2
        OR   R6, R1, R2
        XOR  R7, R1, R2
        CALL sub1
park:   JMP  park
        NOT  R7, R1
sub1:   CALL sub2
        RET
sub2:   DELAY 1024
        RET
"""

HALT_ADD = """
        LDI   R1, 0x0F
        LDI   R5, 0
        DELAY 1024
        ADD   R5, R5, R1
park:   JMP   park
"""

SERIAL = """
.equ DATA, 0
.equ RX,   2
        LDI   R6, 0
        LDI   R7, 8
        RATE  R6, R7
        LDI   R1, 0xA5
        OUT_I 0, 0b1011
        OUT_S R1, DATA, 8
        OUT_S R1, DATA, 8, MSB, CLK
        LDI   R2, 0x16
        OUT_S R2, DATA, 5, MSB, CLK
        IN_S  R3, RX, 8
        IN_S  R4, RX, 5, MSB, CLK
park:   JMP   park
"""

SERIAL_SLOW = """
        LDI   R6, 0
        LDI   R7, 0
        RATE  R6, R7
        OUT_I 0, 0x01
        LDI   R1, 1
        OUT_S R1, 0, 1
park:   JMP   park
"""


def check_same(name, src, expected):
    got = assemble(src)
    assert got == expected, f"{name}:\n  got      {[f'{w:04X}' for w in got]}\n  expected {[f'{w:04X}' for w in expected]}"


def test_matches_hand_assembled():
    import test as t  # test/test.py
    check_same("loader A", LOADER_A, t.PROG_LOADER_A)
    check_same("debug", DEBUG, t.PROG_DEBUG)
    check_same("halt add", HALT_ADD, t.PROG_HALT_ADD)
    check_same("serial", SERIAL, t.PROG_SERIAL)
    check_same("serial slow", SERIAL_SLOW, t.PROG_SERIAL_SLOW)


def test_other_encodings():
    # one of each remaining form, checked against the field layout by hand
    assert assemble("IN_P R3, R1") == [0x0B20]            # 00001 011 001 000 00
    assert assemble("MOV R2, R5") == [0x8AA0]             # 10001 010 101 000 00
    assert assemble("WAIT R1, R2") == [0x4028]            # 01000 000 001 010 00
    assert assemble("OUT_P R4, R1, Z") == [0x2E84]        # mode 11
    assert assemble("OUT_P R4, R1, ZERO") == [0x2C84]     # mode 10
    assert assemble("OUT_I 1, 0x0F") == [0x390F]
    assert assemble("JMPA R7, R1, EQZ") == [0xE720]       # 11100 111 001 000 00
    assert assemble("JMPA R7, R1, BIT0 5") == [0xE737]    # bit 5, cond 11
    assert assemble("JMPB R6, R1, R2, GE") == [0xEE2B]    # 11101 110 001 010 11
    assert assemble("PINOWN R2, R3") == [0x304C]          # 00110 000 010 011 00
    assert assemble("STORE R1, R2, R4") == [0x6950]       # 01101 001 010 100 00
    assert assemble("SEND 1, R3") == [0x7160]             # 01110 001 011 000 00
    assert assemble("RECV R5, 1") == [0x7D20]             # 01111 101 001 000 00
    assert assemble("MBOX R7, IN") == [0x5700]            # 01010 111 000 000 00
    assert assemble("MBOX R7, OUT") == [0x5701]           # 01010 111 000 000 01
    assert assemble("PAGE CODE, 1") == [0x5801]           # 01011 0 00 0000000 1
    assert assemble("PAGE DATA, 0") == [0x5C00]           # 01011 1 00 0000000 0
    assert assemble("NOP") == [0x0000]
    assert assemble("RET") == [0xC800]


def test_delay_rule():
    assert assemble("DELAY 1") == [0x4800]                # 1 cycle = K 0
    assert assemble("DELAY 2048") == [0x4FFF]
    # DELAY 0 emits nothing, and labels after it must not shift
    assert assemble("DELAY 0\nx: JMP x") == [0xD000]
    assert assemble("a: DELAY 0\nb: JMP b\nJMP a") == [0xD000, 0xD000]


def test_labels_forward_and_ldi():
    assert assemble("JMP fwd\nNOP\nfwd: NOP") == [0xD002, 0x0000, 0x0000]
    assert assemble("LDI R7, tgt\nNOP\ntgt: NOP") == [0x8702, 0x0000, 0x0000]


def expect_error(src, fragment):
    try:
        assemble(src)
    except AsmError as e:
        assert fragment in str(e), f"error '{e}' does not mention '{fragment}'"
        return
    raise AssertionError(f"no error for: {src!r}")


def test_errors():
    expect_error("FOO R1", "unknown instruction")
    expect_error("LDI R8, 1", "not a register")
    expect_error("LDI R1, 256", "out of range")
    expect_error("DELAY 2049", "out of range")
    expect_error("OUT_S R1, 0, 9", "out of range")
    expect_error("OUT_S R1, 0, 8, FAST", "unknown flag")
    expect_error("JMP nowhere", "not a number or known name")
    expect_error("a: NOP\na: NOP", "defined twice")
    expect_error("ADD R1, R2", "expected 3 operand")
    expect_error("NOP\n" * 257, "holds 256")
    expect_error("NOP\nNOP\n.org 1", "must be between")
    w = assemble("JMP far\n.org 200\nfar: JMP far")
    assert len(w) == 201 and w[0] == 0xD0C8 and w[1:200] == [0] * 199 and w[200] == 0xD0C8, w[:2]
    expect_error("NOP\nLDI R1", "line 2")
    expect_error("SEND 8, R1", "out of range")
    expect_error("RECV R1, R2", "not a number")
    expect_error("MBOX R1, BOTH", "unknown direction")
    expect_error("PAGE CODE, 2", "out of range")
    expect_error("PAGE STACK, 0", "unknown page kind")


if __name__ == "__main__":
    tests = [v for k, v in sorted(globals().items()) if k.startswith("test_")]
    for fn in tests:
        fn()
        print(f"PASS  {fn.__name__}")
    print("ALL PASS")
