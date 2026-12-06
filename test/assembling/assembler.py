#!/usr/bin/env python3
"""FlexPIO assembler.

    python3 assembler.py prog.asm prog.hex      # write a $readmemh file (one 16-bit word per line)
    from assembler import assemble               # assemble(text) -> list of 16-bit ints

Syntax (case-insensitive, ';' or '#' starts a comment, commas optional):

    .equ  TX, 0                 named constant
    .org  200                   continue at address 200 (the gap is filled with NOP = 0x0000)
    .word 0x1234, 7, label      raw 16-bit data words (for LOAD tables)
    loop:                       label (may share a line with an instruction)

    IN_P  Rd, Rmask             Rd = pins & Rmask
    IN_S  Rd, pin, bits [, MSB] [, CLK]
    OUT_S Rs, pin, bits [, MSB] [, CLK]
    OUT_P Rval, Rmask [, mode]  mode: HOLD (default) | ZERO | Z  (unselected pins)
    OUT_I val, mask [, mode]    val 0/1, mask 8-bit immediate
    WAIT  Rpattern, Rmask       stall until (pins & mask) == (pattern & mask)
    WAIT  Rpattern, Rmask, Rt   ... or until Rt periods of the RATE clock pass; Rt = periods left
                                (0 = timed out). Rt = 0 at the start: test the pins once
    DELAY N                     N cycles in total (1..2048); DELAY 1 = one-cycle NOP, DELAY 0 = nothing
    RATE  Rhi, Rlo              serial bit period N = {Rhi, Rlo} clocks (0 = 65536)
    PINOWN Rmask, Rowner        pins in Rmask get owner Rowner (core number; 2 cores: bit 0)
    STORE Raddr, Rhi, Rlo       mem[Raddr] = {Rhi, Rlo} (3 cycles: execute, write, refetch the next word)
    SEND  n, Rs                 queue Rs to core n (stalls while that queue is full)
    RECV  Rd, n                 Rd = oldest message from core n (stalls while there is none)
    MBOX  Rd, IN | OUT          IN: bit k = message from core k waiting; OUT: bit k = queue to core k full
    PAGE  CODE | DATA, n        CODE: the next taken JMP/CALL/JMPA/JMPB goes to page n; DATA: STORE writes page n
    LDI   Rd, imm|label         8-bit immediate (a label gives its address)
    MOV   Rd, Rs
    ADD/SUB/AND/OR/XOR Rd, Ra, Rb
    NOT   Rd, Ra                SHR / ROR / SWAP Rd, Ra: shift right, rotate right, swap nibbles
    LOAD  Rd, Ra, L | H         Rd = low / high byte of word [Ra] of the data page (3 cycles)
    LOAD  Rd, Ra+, L | H        ... and Ra = Ra + 1 (Rd wins if Rd = Ra)
    JMP   label|addr            CALL label|addr     RET
    JMPA  Rtarget, Ra, EQZ | NEZ | BIT1 n | BIT0 n  (target address is in Rtarget)
    JMPB  Rtarget, Ra, Rb, EQ | NE | LT | GE        (unsigned compare)
    NOP

bits = 1..8; pins and bit indexes 0..7; numbers: 12, 0x0C, 0b1100.
"""

import re
import sys

MEM_WORDS = 256

OPCODES = {
    "LOAD": 0b00010, "IN_P": 0b00001, "IN_S": 0b00011, "OUT_S": 0b00100, "OUT_P": 0b00101, "PINOWN": 0b00110, "OUT_I": 0b00111,
    "WAIT": 0b01000, "DELAY": 0b01001, "MBOX": 0b01010, "PAGE": 0b01011, "RATE": 0b01100, "STORE": 0b01101,
    "SEND": 0b01110, "RECV": 0b01111,
    "LDI": 0b10000, "MOV": 0b10001,
    "XOR": 0b10010, "NOT": 0b10011, "SHR": 0b10011, "ROR": 0b10011, "SWAP": 0b10011, "ADD": 0b10100, "SUB": 0b10101, "AND": 0b10110, "OR": 0b10111,
    "CALL": 0b11000, "RET": 0b11001, "JMP": 0b11010, "JMPA": 0b11100, "JMPB": 0b11101,
}
UNARY = {"NOT": 0b00, "SHR": 0b01, "ROR": 0b10, "SWAP": 0b11}
OUT_MODES = {"HOLD": 0b00, "ZERO": 0b10, "Z": 0b11}
JMPA_CONDS = {"EQZ": 0b00, "NEZ": 0b01, "BIT1": 0b10, "BIT0": 0b11}
JMPB_CONDS = {"EQ": 0b00, "NE": 0b01, "LT": 0b10, "GE": 0b11}


class AsmError(Exception):
    pass


def _fields(op, r0=0, r1=0, r2=0, low=0):
    """Standard layout: opcode[15:11] reg0[10:8] reg1[7:5] reg2[4:2] low[1:0]."""
    return (OPCODES[op] << 11) | (r0 << 8) | (r1 << 5) | (r2 << 2) | low


def _size(op, args, symbols):
    """Words an instruction emits (known in pass 1, before labels are resolved)."""
    if op == "DELAY":
        n = _number(args[0], symbols) if args else None
        return 0 if n == 0 else 1
    return 1


def _number(tok, symbols):
    t = tok.upper()
    if t in symbols:
        return symbols[t]
    try:
        return int(tok, 0)
    except ValueError:
        return None


def assemble(text):
    """Assemble source text; returns a list of 16-bit words. Raises AsmError with the line number."""
    # ---- pass 1: strip comments, collect labels and .equ, count words ----
    lines = []          # (line_no, mnemonic, args)
    symbols = {}
    addr = 0
    for no, raw in enumerate(text.splitlines(), 1):
        line = re.split(r"[;#]", raw, maxsplit=1)[0].strip()
        while True:
            m = re.match(r"^([A-Za-z_]\w*)\s*:\s*(.*)$", line)
            if not m:
                break
            name = m.group(1).upper()
            if name in symbols:
                raise AsmError(f"line {no}: '{m.group(1)}' defined twice")
            symbols[name] = addr
            line = m.group(2)
        if not line:
            continue
        parts = [p for p in re.split(r"[,\s]+", line) if p]
        op, args = parts[0].upper(), parts[1:]
        if op == ".EQU":
            if len(args) != 2:
                raise AsmError(f"line {no}: .equ needs a name and a value")
            name = args[0].upper()
            if name in symbols:
                raise AsmError(f"line {no}: '{args[0]}' defined twice")
            val = _number(args[1], symbols)
            if val is None:
                raise AsmError(f"line {no}: bad value '{args[1]}'")
            symbols[name] = val
            continue
        if op == ".ORG":
            if len(args) != 1:
                raise AsmError(f"line {no}: .org needs one address")
            target = _number(args[0], symbols)
            if target is None or not addr <= target <= MEM_WORDS:
                raise AsmError(f"line {no}: .org {args[0]} must be between {addr} and {MEM_WORDS}")
            lines.append((no, op, [target - addr]))
            addr = target
            continue
        if op == ".WORD":
            if not args:
                raise AsmError(f"line {no}: .word needs at least one value")
            lines.append((no, op, args))
            addr += len(args)
            continue
        if op not in OPCODES and op != "NOP":
            raise AsmError(f"line {no}: unknown instruction '{parts[0]}'")
        lines.append((no, op, args))
        addr += _size(op, args, symbols)

    if addr > MEM_WORDS:
        raise AsmError(f"program is {addr} words; the instruction memory holds {MEM_WORDS}")

    # ---- pass 2: encode ----
    words = []
    for no, op, args in lines:
        if op == ".ORG":
            words.extend([0] * args[0])   # pad with NOP (0x0000) up to the .org address
            continue
        if op == ".WORD":
            for a in args:
                v = _number(a, symbols)
                if v is None or not -0x8000 <= v <= 0xFFFF:
                    raise AsmError(f"line {no}: bad .word value '{a}'")
                words.append(v & 0xFFFF)
            continue

        def err(msg):
            raise AsmError(f"line {no} ({op}): {msg}")

        def need(n_min, n_max=None):
            n_max = n_min if n_max is None else n_max
            if not n_min <= len(args) <= n_max:
                want = n_min if n_min == n_max else f"{n_min}-{n_max}"
                err(f"expected {want} operand(s), got {len(args)}")

        def reg(tok):
            m = re.fullmatch(r"[Rr]([0-7])", tok)
            if not m:
                err(f"'{tok}' is not a register R0-R7")
            return int(m.group(1))

        def num(tok, lo, hi, what):
            v = _number(tok, symbols)
            if v is None:
                err(f"'{tok}' is not a number or known name")
            if not lo <= v <= hi:
                err(f"{what} {v} out of range {lo}..{hi}")
            return v

        def serial():
            need(3, 5)
            r = reg(args[0])
            pin = num(args[1], 0, 7, "pin")
            bits = num(args[2], 1, 8, "bit count")
            flags = 0
            for f in args[3:]:
                fu = f.upper()
                if fu == "MSB":
                    flags |= 0b01
                elif fu == "LSB":
                    pass
                elif fu == "CLK":
                    flags |= 0b10
                else:
                    err(f"unknown flag '{f}' (use MSB, LSB, CLK)")
            return _fields(op, r, pin, bits & 7, flags)   # 8 bits encodes as 000

        def mode(i):
            if len(args) <= i:
                return 0
            m = args[i].upper()
            if m not in OUT_MODES:
                err(f"unknown mode '{args[i]}' (use HOLD, ZERO, Z)")
            return OUT_MODES[m]

        if op == "NOP":
            need(0)
            words.append(0x0000)
        elif op == "IN_P":
            need(2)
            words.append(_fields(op, reg(args[0]), reg(args[1])))
        elif op in ("IN_S", "OUT_S"):
            words.append(serial())
        elif op == "OUT_P":
            need(2, 3)
            words.append((OPCODES[op] << 11) | (mode(2) << 9) | (reg(args[0]) << 5) | (reg(args[1]) << 2))
        elif op == "OUT_I":
            need(2, 3)
            val = num(args[0], 0, 1, "value")
            mask = num(args[1], 0, 255, "mask")
            words.append((OPCODES[op] << 11) | (mode(2) << 9) | (val << 8) | mask)
        elif op == "WAIT":
            need(2, 3)
            if len(args) == 3:
                words.append(_fields(op, reg(args[2]), reg(args[0]), reg(args[1]), low=0b10))
            else:
                words.append(_fields(op, 0, reg(args[0]), reg(args[1])))
        elif op == "DELAY":
            need(1)
            n = num(args[0], 0, 2048, "delay")
            if n > 0:
                words.append((OPCODES[op] << 11) | (n - 1))
        elif op == "PINOWN":
            need(2)
            words.append(_fields(op, 0, reg(args[0]), reg(args[1])))
        elif op == "RATE":
            need(2)
            words.append(_fields(op, 0, reg(args[0]), reg(args[1])))
        elif op == "STORE":
            need(3)
            words.append(_fields(op, reg(args[0]), reg(args[1]), reg(args[2])))
        elif op == "SEND":
            need(2)
            words.append(_fields(op, num(args[0], 0, 7, "core"), reg(args[1])))
        elif op == "RECV":
            need(2)
            words.append(_fields(op, reg(args[0]), num(args[1], 0, 7, "core")))
        elif op == "MBOX":
            need(2)
            d = args[1].upper()
            if d not in ("IN", "OUT"):
                err(f"unknown direction '{args[1]}' (use IN, OUT)")
            words.append(_fields(op, reg(args[0]), low=1 if d == "OUT" else 0))
        elif op == "PAGE":
            need(2)
            which = args[0].upper()
            if which not in ("CODE", "DATA"):
                err(f"unknown page kind '{args[0]}' (use CODE, DATA)")
            words.append((OPCODES[op] << 11) | ((which == "DATA") << 10) | num(args[1], 0, 1, "page"))
        elif op == "LDI":
            need(2)
            words.append((OPCODES[op] << 11) | (reg(args[0]) << 8) | num(args[1], -128, 255, "immediate") & 0xFF)
        elif op == "MOV":
            need(2)
            words.append(_fields(op, reg(args[0]), reg(args[1])))
        elif op in UNARY:
            need(2)
            words.append(_fields(op, reg(args[0]), reg(args[1]), low=UNARY[op]))
        elif op == "LOAD":
            need(3)
            half = args[2].upper()
            if half not in ("L", "H"):
                err(f"unknown byte '{args[2]}' (use L, H)")
            ra, inc = args[1], args[1].endswith("+")
            words.append(_fields(op, reg(args[0]), reg(ra[:-1] if inc else ra),
                                 low=(1 if half == "H" else 0) | (0b10 if inc else 0)))
        elif op in ("ADD", "SUB", "AND", "OR", "XOR"):
            need(3)
            words.append(_fields(op, reg(args[0]), reg(args[1]), reg(args[2])))
        elif op in ("JMP", "CALL"):
            need(1)
            words.append((OPCODES[op] << 11) | num(args[0], 0, MEM_WORDS - 1, "address"))
        elif op == "RET":
            need(0)
            words.append(OPCODES[op] << 11)
        elif op == "JMPA":
            need(3, 4)
            cond = args[2].upper()
            if cond not in JMPA_CONDS:
                err(f"unknown condition '{args[2]}' (use EQZ, NEZ, BIT1 n, BIT0 n)")
            bit = 0
            if cond in ("BIT1", "BIT0"):
                if len(args) != 4:
                    err(f"{cond} needs a bit index")
                bit = num(args[3], 0, 7, "bit index")
            elif len(args) != 3:
                err(f"{cond} takes no bit index")
            words.append(_fields(op, reg(args[0]), reg(args[1]), bit, JMPA_CONDS[cond]))
        elif op == "JMPB":
            need(4)
            cond = args[3].upper()
            if cond not in JMPB_CONDS:
                err(f"unknown condition '{args[3]}' (use EQ, NE, LT, GE)")
            words.append(_fields(op, reg(args[0]), reg(args[1]), reg(args[2]), JMPB_CONDS[cond]))

    return words


def to_hex(words):
    return "".join(f"{w:04X}\n" for w in words)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        print("usage: python3 assembler.py <input.asm> <output.hex>")
        sys.exit(1)
    with open(sys.argv[1]) as f:
        src = f.read()
    try:
        words = assemble(src)
    except AsmError as e:
        print(f"{sys.argv[1]}: {e}")
        sys.exit(1)
    with open(sys.argv[2], "w") as f:
        f.write(to_hex(words))
    print(f"{len(words)} words -> {sys.argv[2]}")
