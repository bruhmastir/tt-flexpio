#!/usr/bin/env python3
"""FlexPIO v3 assembler (32-bit instructions, 16 x 16-bit registers).

    python3 assembler.py prog.asm prog.hex      # $readmemh file, one 32-bit word per line
    from assembler import assemble               # assemble(text) -> list of 32-bit ints

Opcode values and field positions come from src/flexpio_isa.vh (read at import), so they are
defined once. Spec: docs/design-notes.md, "v3: 32-bit ISA, host port, separate data memory".

Syntax (case-insensitive, ';' starts a comment, commas optional, '#' before an immediate optional):

    .equ  TX, 0                 named constant
    .org  200                   continue at word 200 (the gap is filled with NOP = 0)
    .word 0x12345678, label     raw 32-bit words
    loop:                       label (may share a line with an instruction)

  Any instruction may end with  SIDE v  (v = 0..3): side-set, the levels of the core's 2
  side-set pins (bit 0 = the base pin), set at the same edge as the instruction's own pin writes.

  Pins (G = UIO | UO | UI, or 0 | 1 | 2; v2 forms without G mean UIO):
    IN_P   Rd, G, Rmask | #mask          Rd = pins of G & mask (zero-extended)
    OUT_P  Rval, G, Rmask [, mode]       mode: HOLD (default) | ZERO | Z for the core's other pins
    OUT_I  G, #val, #mask [, mode]       every masked pin gets its own bit of val
    OUT_I  val, mask [, mode]            v2 form: every masked uio pin = val (0/1)
    PINOWN Rd, G, CLAIM | FREE, Rmask | #mask   Rd = pins of G this core holds afterwards
    IN_S   Rd, pin, bits [, MSB|LSB] [, CLK [n]] [, CPOL] [, CPHA]
    OUT_S  Rs, pin, bits [, ...same flags] [, PAIR n] [, SE0]   (PAIR: the second pin of SERMODE DIFF;
           SE0: with SERMODE DIFF, both pins low for the bits = USB end of packet)
           pin numbers 0-7 uio, 8-15 uo, 16-23 ui (or UIO3, UO1, UI4); bits 1..16.
           CLK n drives the clock on pin n; plain CLK (the v2 form) means pin + 1 for OUT_S and
           pin - 1 for IN_S, so OUT_S on p and IN_S on p + 2 share one clock pin.
    RATE   Rn | n                        serial bit period N clocks (1..65536)
  Stalls, memory, messages:
    WAIT   Rpat, G, Rmask [, Rt]         stall until (pins & mask) == (pat & mask), or Rt RATE periods
    WAIT   G, #pat, #mask [, Rt]
    WAIT   Rpat, Rmask [, Rt]            v2 form (G = UIO)
    DELAY  N                             N cycles (1..65536); DELAY 0 emits nothing
    LOAD[.W]  Rd, [base + Ra][+]         Rd = byte (zero-extended) / word at (base + Ra[10:0]) mod 2048;
    STORE[.W] Rs, [base + Ra][+]         + adds 1 (byte) or 2 (word) to Ra. Also [Ra], [base], [Ra]+
    CSTORE core, Raddr, Rhi, Rlo         instruction word Raddr of core = {Rhi, Rlo}
    SEND n, Rs      RECV Rd, n      MBOX Rd, IN | OUT
    PUSH Rs         PULL Rd         FSTAT Rd, IN | OUT      IRQ     (host FIFOs: PUSH / PULL stall
                    while full / empty; FSTAT IN = bytes from the host, OUT = free slots to it)
    CRC Rs, n[, LSB]  CRCRD Rd, L|H[, CLR]  (CRC unit: shift n = 1-16 bits of Rs in, 1 per clock in
                    the background, MSB-first or LSB-first (reflected); read 16 bits of the 32-bit
                    register, CLR restarts it)
    CRCCFG Rhi, Rlo, POLY|INIT   the core's CRC polynomial / start value = {Rhi, Rlo}, aligned
                    as crc_unit.v describes (reset: CRC-16/ARC)
    SERMODE PLAIN|NRZI|STUFF|MANCH[, DIFF][, CRC][, SE0][, CHAIN][, RESYNC]   serial line coding (serial_unit.v)
  Data and ALU:
    LDI    Rd, imm16 | label
    MOV    Rd, Ra
    ADD | SUB | AND | OR | XOR      Rd, Ra, Rb | imm   (imm: -1024..1023, sign-extended)
    SHL | SHR | ROL | ROR           Rd, Ra, Rb | n    (n 0..15; Rd, Ra alone = by 1, the v2 form)
    NOT | SWAP | BREV | BREVB | PAR Rd, Ra            (SWAP swaps the two bytes)
  Control (2 cycles each, taken or not):
    JMP t    CALL t    RET
    BR     EQ|NE|LT|GE, Ra, Rb | imm, t (unsigned; imm 0..255)
    BRBIT  Ra, n, 0|1, t
    DJNZ   Ra, t                         Ra -= 1, jump if not 0
    JMPR   Ra, base                      jump to base + Ra (jump tables)
    BRQ    HDATA|HROOM|MSG|ROOM, k, t    jump if host data waiting / room to the host / a message
                                         from core k waiting / room in the queue to core k
    NOP

Numbers: 12, 0x0C, 0b1100, or a .equ name. Every reserved helper
instruction now exists. v2 instructions whose meaning changed
(PAGE, JMPA, JMPB, the 3-register STORE, the L/H LOAD, the 2-register RATE, the v2 PINOWN) are
rejected with a hint.
"""

import os
import re
import sys

MEM_WORDS = 512
HERE = os.path.dirname(os.path.abspath(__file__))
ISA_VH = os.path.join(HERE, "..", "..", "src", "flexpio_isa.vh")


def _read_isa(path=ISA_VH):
    """localparam NAME = N'bVALUE / N'hVALUE / N'dVALUE / VALUE from the RTL header."""
    vals = {}
    with open(path) as f:
        for line in f:
            m = re.match(r"\s*localparam\s+(?:\[[^\]]*\]\s*)?(\w+)\s*=\s*(?:(\d+)'([bdh]))?([0-9A-Fa-f_]+)\s*;", line)
            if m:
                base = {"b": 2, "d": 10, "h": 16, None: 10}[m.group(3)]
                vals[m.group(1)] = int(m.group(4).replace("_", ""), base)
    return vals


ISA = _read_isa()
OP = {k[3:]: v for k, v in ISA.items() if k.startswith("OP_")}
ALU_OPS = {k[4:]: v for k, v in ISA.items() if k.startswith("ALU_")}
CONDS = {k[5:]: v for k, v in ISA.items() if k.startswith("COND_")}
MODES = {k[5:]: v for k, v in ISA.items() if k.startswith("MODE_")}
GROUPS = {"UIO": ISA["G_UIO"], "UO": ISA["G_UO"], "UI": ISA["G_UI"], "G0": 0, "G1": 1, "G2": 2}

DEFERRED = set()
QCONDS = {"HDATA": 0, "HROOM": 1, "MSG": 2, "ROOM": 3}
V2_ONLY = {
    "PAGE": "v3 has no pages: every jump reaches all 512 words",
    "JMPA": "use BR / BRBIT with the target as a label (one instruction, no register)",
    "JMPB": "use BR EQ|NE|LT|GE, Ra, Rb, label",
}
BINARY = ("ADD", "SUB", "AND", "OR", "XOR")
SHIFTS = ("SHL", "SHR", "ROL", "ROR")
UNARY = ("NOT", "SWAP", "BREV", "BREVB", "PAR")
MNEMONICS = {"NOP", "IN_P", "OUT_P", "OUT_I", "PINOWN", "IN_S", "OUT_S", "RATE", "WAIT", "DELAY",
             "LOAD", "LOAD.W", "STORE", "STORE.W", "SEND", "RECV", "MBOX", "CSTORE", "LDI", "MOV",
             "PUSH", "PULL", "FSTAT", "IRQ", "CRC", "CRCRD", "CRCCFG", "SERMODE",
             "JMP", "CALL", "RET", "BR", "BRBIT", "DJNZ", "JMPR", "BRQ"} | set(BINARY) | set(SHIFTS) | set(UNARY)


class AsmError(Exception):
    pass


def _number(tok, symbols):
    t = tok.upper().lstrip("#")
    if t in symbols:
        return symbols[t]
    try:
        return int(tok.lstrip("#"), 0)
    except ValueError:
        return None


def _split(line):
    """Mnemonic and operand tokens. A [ ... ] memory operand stays one token."""
    m = re.match(r"\s*(\S+)\s*(.*)$", line)
    op, rest = m.group(1).upper(), m.group(2)
    toks = []
    for part in re.findall(r"\[[^\]]*\]\+?|[^,\s]+", rest):
        toks.append(part)
    return op, toks


def assemble(text, symbols_out=None):
    """Assemble source text; returns a list of 32-bit words. Raises AsmError with the line number.
    If symbols_out is a dict, it receives every label and .equ (upper-case names)."""
    # ---- pass 1: labels, .equ, word count ----
    lines = []
    symbols = {}
    addr = 0
    for no, raw in enumerate(text.splitlines(), 1):
        line = raw.split(";", 1)[0].strip()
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
        op, args = _split(line)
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
            target = _number(args[0], symbols) if len(args) == 1 else None
            if target is None or not addr <= target <= MEM_WORDS:
                raise AsmError(f"line {no}: .org needs one address between {addr} and {MEM_WORDS}")
            lines.append((no, op, [target - addr]))
            addr = target
            continue
        if op == ".WORD":
            if not args:
                raise AsmError(f"line {no}: .word needs at least one value")
            lines.append((no, op, args))
            addr += len(args)
            continue
        if op in DEFERRED:
            raise AsmError(f"line {no}: {op} is reserved for a later version (deferred) and not built yet")
        if op in V2_ONLY:
            raise AsmError(f"line {no}: {op} is a v2 instruction: {V2_ONLY[op]}")
        if op not in MNEMONICS:
            raise AsmError(f"line {no}: unknown instruction '{op}'")
        lines.append((no, op, args))
        if op == "DELAY" and args and _number(args[0], symbols) == 0:
            continue
        addr += 1

    if addr > MEM_WORDS:
        raise AsmError(f"program is {addr} words; the instruction memory holds {MEM_WORDS}")
    if symbols_out is not None:
        symbols_out.update(symbols)

    # ---- pass 2: encode ----
    words = []
    for no, op, args in lines:
        if op == ".ORG":
            words.extend([0] * args[0])
            continue
        if op == ".WORD":
            for a in args:
                v = _number(a, symbols)
                if v is None or not -0x80000000 <= v <= 0xFFFFFFFF:
                    raise AsmError(f"line {no}: bad .word value '{a}'")
                words.append(v & 0xFFFFFFFF)
            continue
        w = _encode(no, op, list(args), symbols)
        if w is not None:
            words.append(w)
    return words


def _encode(no, op, args, symbols):
    def err(msg):
        raise AsmError(f"line {no} ({op}): {msg}")

    # side-set suffix
    side = 0
    for i, a in enumerate(args):
        if a.upper() == "SIDE":
            if i != len(args) - 2:
                err("SIDE takes one value and must come last")
            v = _number(args[i + 1], symbols)
            if v is None or not 0 <= v <= 3:
                err(f"side-set value '{args[i + 1]}' must be 0..3")
            side = 0b100 | v
            args = args[:i]
            break

    def need(lo, hi=None):
        hi = lo if hi is None else hi
        if not lo <= len(args) <= hi:
            err(f"expected {lo if lo == hi else f'{lo}-{hi}'} operand(s), got {len(args)}")

    def is_reg(tok):
        return re.fullmatch(r"[Rr](1[0-5]|[0-9])", tok) is not None

    def reg(tok):
        if not is_reg(tok):
            err(f"'{tok}' is not a register R0-R15")
        return int(tok[1:])

    def num(tok, lo, hi, what):
        v = _number(tok, symbols)
        if v is None:
            err(f"'{tok}' is not a number or known name")
        if not lo <= v <= hi:
            err(f"{what} {v} out of range {lo}..{hi}")
        return v

    def is_group(tok):
        return tok.upper() in GROUPS

    def group(tok):
        if not is_group(tok):
            err(f"'{tok}' is not a pin group (UIO, UO, UI)")
        return GROUPS[tok.upper()]

    def pin(tok):
        t = tok.upper()
        for name, base in (("UIO", 0), ("UO", 8), ("UI", 16)):
            m = re.fullmatch(name + r"([0-7])", t)
            if m:
                return base + int(m.group(1))
        return num(tok, 0, 23, "pin")

    def mode(i):
        if len(args) <= i:
            return 0
        m = args[i].upper()
        if m not in MODES:
            err(f"unknown mode '{args[i]}' (use HOLD, ZERO, Z)")
        return MODES[m]

    def word(opname, operands):
        return (OP[opname] << 26) | (side << 23) | operands

    RD, RA, RB = 19, 15, 11

    if op == "NOP":
        need(0)
        return word("NOP", 0)

    if op == "IN_P":
        if len(args) == 2:                                  # v2: IN_P Rd, Rmask
            return word("IN_P", (reg(args[0]) << RD) | (reg(args[1]) << RA) | GROUPS["UIO"])
        need(3)
        g = group(args[1])
        if is_reg(args[2]):
            return word("IN_P", (reg(args[0]) << RD) | (reg(args[2]) << RA) | g)
        return word("IN_PI", (reg(args[0]) << RD) | (num(args[2], 0, 255, "mask") << 7) | g)

    if op == "OUT_P":
        if args and not is_group(args[1] if len(args) > 1 else ""):   # v2: OUT_P Rval, Rmask [, mode]
            need(2, 3)
            return word("OUT_P", (reg(args[0]) << RA) | (reg(args[1]) << RB) | (mode(2) << 2) | GROUPS["UIO"])
        need(3, 4)
        return word("OUT_P", (reg(args[0]) << RA) | (reg(args[2]) << RB) | (mode(3) << 2) | group(args[1]))

    if op == "OUT_I":
        if args and is_group(args[0]):
            need(3, 4)
            val = num(args[1], 0, 255, "value")
            mask = num(args[2], 0, 255, "mask")
            return word("OUT_I", (val << 15) | (mask << 7) | (mode(3) << 2) | group(args[0]))
        need(2, 3)                                          # v2: OUT_I val, mask [, mode]
        val = num(args[0], 0, 1, "value (v2 form: 0 or 1)")
        mask = num(args[1], 0, 255, "mask")
        return word("OUT_I", ((mask if val else 0) << 15) | (mask << 7) | (mode(2) << 2) | GROUPS["UIO"])

    if op == "PINOWN":
        if len(args) == 2:
            err("v2 PINOWN Rmask, Rowner is gone: use PINOWN Rd, G, CLAIM|FREE, Rmask|#mask "
                "(the host sets owners directly)")
        need(4)
        g = group(args[1])
        how = args[2].upper()
        if how not in ("CLAIM", "FREE"):
            err(f"'{args[2]}' must be CLAIM or FREE")
        f = (reg(args[0]) << RD) | ((how == "FREE") << 4) | g
        if is_reg(args[3]):
            return word("PINOWN", f | (reg(args[3]) << RA))
        return word("PINOWN", f | (num(args[3], 0, 255, "mask") << 7) | (1 << 5))

    if op in ("IN_S", "OUT_S"):
        if len(args) < 3:
            err("expected Rd/Rs, pin, bits [, flags]")
        r = reg(args[0])
        dpin = pin(args[1])
        bits = num(args[2], 1, 16, "bit count")
        flags, cpin = 0, 0
        rest = args[3:]
        i = 0
        while i < len(rest):
            f = rest[i].upper()
            if f == "MSB":
                flags |= 1 << ISA["SF_MSB"]
            elif f == "LSB":
                pass
            elif f == "CLK":
                flags |= 1 << ISA["SF_CLK"]
                if i + 1 < len(rest) and rest[i + 1].upper() not in ("MSB", "LSB", "CLK", "CPOL", "CPHA", "PAIR", "SE0"):
                    cpin = pin(rest[i + 1])
                    i += 1
                else:                                       # v2 form: OUT_S clocks pin + 1, IN_S pin - 1
                    cpin = dpin + 1 if op == "OUT_S" else dpin - 1
                    if not 0 <= cpin <= 23:
                        err(f"CLK without a pin means pin {'+' if op == 'OUT_S' else '-'} 1 (v2): no such pin")
            elif f == "PAIR":                               # second pin without a clock (SERMODE DIFF / SE0)
                if i + 1 >= len(rest):
                    err("PAIR needs a pin")
                cpin = pin(rest[i + 1])
                i += 1
            elif f in ("CPOL", "SE0"):                      # SE0: SERMODE DIFF, clock off: send SE0
                flags |= 1 << ISA["SF_CPOL"]
            elif f == "CPHA":
                flags |= 1 << ISA["SF_CPHA"]
            else:
                err(f"unknown flag '{rest[i]}' (MSB, LSB, CLK [pin], CPOL, CPHA, PAIR pin, SE0)")
            i += 1
        return word(op, (r << RD) | (dpin << 14) | (cpin << 9) | ((bits & 15) << 5) | flags)

    if op == "RATE":
        if len(args) == 2:
            err("v2 RATE Rhi, Rlo is gone: registers are 16 bits, use RATE Rn or RATE n")
        need(1)
        if is_reg(args[0]):
            return word("RATE", reg(args[0]) << RA)
        return word("RATEI", num(args[0], 1, 65536, "bit period") & 0xFFFF)

    if op == "WAIT":
        if args and is_group(args[0]):                      # WAIT G, #pat, #mask [, Rt]
            need(3, 4)
            f = (num(args[1], 0, 255, "pattern") << 11) | (num(args[2], 0, 255, "mask") << 3) | group(args[0])
            if len(args) == 4:
                f |= (reg(args[3]) << RD) | (1 << 2)
            return word("WAITI", f)
        if len(args) >= 3 and is_group(args[1]):            # WAIT Rpat, G, Rmask [, Rt]
            need(3, 4)
            g, pat, mask, rt = group(args[1]), args[0], args[2], args[3:]
        else:                                               # v2: WAIT Rpat, Rmask [, Rt]
            need(2, 3)
            g, pat, mask, rt = GROUPS["UIO"], args[0], args[1], args[2:]
        f = (reg(pat) << RA) | (reg(mask) << RB) | g
        if rt:
            f |= (reg(rt[0]) << RD) | (1 << 2)
        return word("WAIT", f)

    if op == "DELAY":
        need(1)
        n = num(args[0], 0, 65536, "delay")
        return None if n == 0 else word("DELAY", n - 1)

    if op in ("LOAD", "LOAD.W", "STORE", "STORE.W"):
        need(2)
        base_op, w = op.split(".")[0], op.endswith(".W")
        m = re.fullmatch(r"\[\s*([^\]]*?)\s*\](\+?)", args[1])
        if not m:
            err(f"'{args[1]}' is not a memory operand [base + Ra], [Ra] or [base]")
        inc = m.group(2) == "+"
        base, ra = 0, 0
        for term in [t.strip() for t in m.group(1).split("+") if t.strip()]:
            if is_reg(term):
                if ra:
                    err("only one index register")
                ra = reg(term)
            else:
                base += num(term, 0, 1023, "base")
        if base > 1023:
            err(f"base {base} out of range 0..1023")
        if inc and ra == 0:
            err("+ needs an index register")
        return word(base_op, (reg(args[0]) << RD) | (ra << RA) | (base << 5) | (inc << 4) | (w << 3))

    if op == "CSTORE":
        need(4)
        return word("CSTORE", (reg(args[2]) << RD) | (reg(args[1]) << RA) | (reg(args[3]) << RB)
                    | (num(args[0], 0, 7, "core") << 8))

    if op == "SEND":
        need(2)
        return word("SEND", (num(args[0], 0, 7, "core") << 19) | (reg(args[1]) << RA))

    if op == "RECV":
        need(2)
        return word("RECV", (reg(args[0]) << RD) | (num(args[1], 0, 7, "core") << 15))

    if op == "PUSH":
        need(1)
        return word("PUSH", reg(args[0]) << RA)

    if op == "PULL":
        need(1)
        return word("PULL", reg(args[0]) << RD)

    if op == "FSTAT":
        need(2)
        d = args[1].upper()
        if d not in ("IN", "OUT"):
            err(f"unknown direction '{args[1]}' (use IN, OUT)")
        return word("FSTAT", (reg(args[0]) << RD) | (d == "OUT"))

    if op == "CRC":
        if len(args) not in (2, 3):
            err("needs Rs, bits[, LSB|MSB]")
        lsb = 0
        if len(args) == 3:
            if args[2].upper() not in ("LSB", "MSB"):
                err(f"unknown bit order '{args[2]}' (use LSB, MSB)")
            lsb = args[2].upper() == "LSB"
        return word("CRC", (reg(args[0]) << RA) | (lsb << 4) | (num(args[1], 1, 16, "bit count") & 15))

    if op == "CRCCFG":
        need(3)
        w = args[2].upper()
        if w not in ("POLY", "INIT"):
            err(f"'{args[2]}' must be POLY or INIT")
        return word("CRCCFG", (reg(args[0]) << RA) | (reg(args[1]) << RB) | (w == "INIT"))

    if op == "CRCRD":
        if len(args) not in (2, 3):
            err("needs Rd, L|H[, CLR]")
        h = args[1].upper()
        if h not in ("L", "H"):
            err(f"unknown half '{args[1]}' (use L, H)")
        clr = 0
        if len(args) == 3:
            if args[2].upper() != "CLR":
                err(f"unknown option '{args[2]}' (use CLR)")
            clr = 2
        return word("CRCRD", (reg(args[0]) << RD) | (h == "H") | clr)

    if op == "SERMODE":
        # SERMODE PLAIN|NRZI|STUFF|MANCH[, DIFF][, CRC][, SE0]  or  SERMODE #value
        if not args:
            err("needs a line code (PLAIN, NRZI, STUFF, MANCH) and options, or a number")
        codes = {"PLAIN": 0, "NRZI": 1, "STUFF": 2, "MANCH": 3}
        opts = {"DIFF": 4, "CRC": 8, "SE0": 16, "CHAIN": 32, "RESYNC": 64}
        if args[0].upper() in codes:
            v = codes[args[0].upper()]
            for a in args[1:]:
                if a.upper() not in opts:
                    err(f"unknown SERMODE option '{a}' (use DIFF, CRC, SE0, CHAIN, RESYNC)")
                v |= opts[a.upper()]
        else:
            need(1)
            v = num(args[0].lstrip("#"), 0, 255, "mode")
        return word("SERMODE", v)

    if op == "IRQ":
        need(0)
        return word("IRQ", 0)

    if op == "MBOX":
        need(2)
        d = args[1].upper()
        if d not in ("IN", "OUT"):
            err(f"unknown direction '{args[1]}' (use IN, OUT)")
        return word("MBOX", (reg(args[0]) << RD) | (d == "OUT"))

    if op == "LDI":
        need(2)
        return word("LDI", (reg(args[0]) << RD) | (num(args[1], -32768, 65535, "immediate") & 0xFFFF))

    if op == "MOV":
        need(2)
        return word("MOV", (reg(args[0]) << RD) | (reg(args[1]) << RA))

    if op in BINARY or op in SHIFTS:
        if op in SHIFTS and len(args) == 2:                 # v2: SHR/ROR Rd, Ra = by 1
            args = args + ["1"]
        need(3)
        f = (reg(args[0]) << RD) | (reg(args[1]) << RA) | ALU_OPS[op]
        if is_reg(args[2]):
            return word("ALU", f | (reg(args[2]) << RB))
        lo, hi = (0, 15) if op in SHIFTS else (-1024, 1023)
        return word("ALUI", f | ((num(args[2], lo, hi, "immediate") & 0x7FF) << 4))

    if op in UNARY:
        need(2)
        return word("ALU", (reg(args[0]) << RD) | (reg(args[1]) << RA) | ALU_OPS[op])

    if op in ("JMP", "CALL"):
        need(1)
        return word(op, num(args[0], 0, MEM_WORDS - 1, "address"))

    if op == "RET":
        need(0)
        return word("RET", 0)

    if op == "BR":
        need(4)
        cond = args[0].upper()
        if cond not in CONDS:
            err(f"unknown condition '{args[0]}' (use EQ, NE, LT, GE)")
        t = num(args[3], 0, MEM_WORDS - 1, "target")
        f = (CONDS[cond] << 21) | (reg(args[1]) << 17) | t
        if is_reg(args[2]):
            return word("BR", f | (reg(args[2]) << 13))
        return word("BRI", f | (num(args[2], 0, 255, "immediate") << 9))

    if op == "BRBIT":
        need(4)
        return word("BRBIT", (num(args[2], 0, 1, "value") << 21) | (reg(args[0]) << 17)
                    | (num(args[1], 0, 15, "bit") << 13) | num(args[3], 0, MEM_WORDS - 1, "target"))

    if op == "JMPR":
        need(2)
        return word("JMPR", (reg(args[0]) << 17) | num(args[1], 0, MEM_WORDS - 1, "base"))

    if op == "BRQ":
        need(3)
        q = args[0].upper()
        if q not in QCONDS:
            err(f"unknown queue condition '{args[0]}' (use HDATA, HROOM, MSG, ROOM)")
        return word("BRQ", (QCONDS[q] << 21) | (num(args[1], 0, 7, "core") << 17)
                    | num(args[2], 0, MEM_WORDS - 1, "target"))

    if op == "DJNZ":
        need(2)
        return word("DJNZ", (reg(args[0]) << 17) | num(args[1], 0, MEM_WORDS - 1, "target"))

    err("not handled")


def to_hex(words):
    return "".join(f"{w:08X}\n" for w in words)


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
