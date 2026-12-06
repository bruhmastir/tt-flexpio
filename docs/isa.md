# FlexPIO instruction set reference

This is the complete reference for programs that run on a FlexPIO core: the machine model, every instruction with its encoding and timing, and the assembler syntax. The opcode values come from [`src/flexpio_isa.vh`](../src/flexpio_isa.vh), the single source of truth in the RTL; the assembler is [`test/assembling/assembler.py`](../test/assembling/assembler.py).

## Machine model

| Item | Per core |
|---|---|
| Registers | `R0`-`R7`, 8 bits each. `R0` always reads 0 and ignores writes |
| Program counter | 8 bits (address inside a 256-word page), plus the code page bit |
| Return stack | 4 entries of 9 bits (address + page). `RET` with an empty stack goes to address 0 of page 0 |
| Pages | code page (where fetch runs) and data page (where `STORE` writes), 1 bit each |
| Serial unit | one shift register, bit period N set by `RATE` |
| Mailboxes | one 2-deep byte queue to each other core, one from each |

- **Memory:** 512 words of 16 bits, shared by both cores as two pages of 256 words. Core 0 starts at address 0 of page 0, core 1 at address 0 of page 1. Every address in an instruction is 8 bits; the page bits pick the half.
- **Pins:** 8 GPIO pins (`uio[7:0]`). Each pin has an owner core (host config register `0x01`, or `PINOWN`). A core's `OUT_P`, `OUT_I` and serial unit change only the pins it owns; `IN_P`, `IN_S` and `WAIT` can read every pin. Inputs pass through 2-flop synchronisers, so a core sees a pad change 2 cycles late.
- **Arithmetic** is 8-bit and wraps. There are no flags: conditional jumps test registers directly.

## Timing

Timing never depends on data, so a program's cycle count can be read off its listing.

| Instruction | Cycles |
|---|---|
| Everything not listed below | 1 |
| `JMP`, `CALL`, `RET`, `JMPA`, `JMPB` | 2, taken or not |
| `STORE` | 3 (execute, write, refetch) |
| `LOAD` | 3 (execute = data read, refetch, register write) |
| `DELAY N` (assembler form) | N, from 1 to 2048 |
| `WAIT` | 1 + cycles until the pins match (with a timeout: at most `Rt` × N + 1) |
| `OUT_S`, `IN_S` of `count` bits | `count x N + 2` |
| `SEND` | 1 + cycles the queue stays full |
| `RECV` | 1 + cycles the queue stays empty. A `SEND` executed at cycle t lets a waiting `RECV` finish at t + 1 |

A pin written by `OUT_P`/`OUT_I` changes on the pad at the end of that instruction's cycle. Halting the core (HALT pin) freezes it between instructions without repeating any side effect.

## Encoding

Every instruction is one 16-bit word. The opcode is `[15:11]`. The common register fields are:

| Bits | Field |
|---|---|
| `[10:8]` | `Rd`: destination, or address / target / data register |
| `[7:5]` | `Ra`: first source register |
| `[4:2]` | `Rb`: second source register |
| `[1:0]` | flags or condition |

Unassigned opcodes (`00000`, `11011`, `11110`, `11111`) execute as 1-cycle NOPs. The word `0x0000` is the canonical `NOP`.

## Instructions

### Pin I/O

| Assembly | Opcode | Encoding `[10:0]` | Does |
|---|---|---|---|
| `IN_P Rd, Rmask` | `00001` | `Rd`, `Ra` = mask | `Rd = pins & Rmask` |
| `IN_S Rd, pin, bits [, MSB] [, CLK]` | `00011` | `Rd`, `[7:5]` pin, `[4:2]` bits (`000` = 8), `[1]` CLK, `[0]` MSB | Shift `bits` bits in from `pin`, sampled in the middle of each bit period. With CLK, an SPI mode-0 clock goes out on `pin - 1` |
| `OUT_S Rs, pin, bits [, MSB] [, CLK]` | `00100` | as `IN_S`, `[10:8]` = `Rs` | Shift `bits` bits of `Rs` out on `pin`. With CLK, the clock goes out on `pin + 1` (low for the first half of each bit, high for the second) |
| `OUT_P Rval, Rmask [, mode]` | `00101` | `[10:9]` mode, `Ra` = value, `Rb` = mask | Pins in `Rmask` = the matching bits of `Rval`; `mode` sets the other owned pins |
| `OUT_I val, mask [, mode]` | `00111` | `[10:9]` mode, `[8]` val, `[7:0]` mask | Pins in `mask` = `val`; `mode` sets the other owned pins |
| `PINOWN Rmask, Rowner` | `00110` | `Ra` = mask, `Rb` = owner | Pins in `Rmask` get owner `Rowner` (a core number) |

`mode` for the unselected pins: `HOLD` (`00`, keep level and direction), `ZERO` (`10`, drive 0), `Z` (`11`, release to high-Z). `01` is reserved. `OUT_P R0, Rlow, Z` pulls the pins in `Rlow` low and releases the rest: that is an open-drain bus such as I2C.

Serial transfers: LSB first unless `MSB` is given. While a transfer runs, the serial unit drives its pins; afterwards they return to their `OUT_P`/`OUT_I` state. `IN_S` needs N ≥ 6 (the 2-cycle input lag); `OUT_S` with CLK needs N ≥ 2. So MOSI = p, SCK = p + 1, MISO = p + 2 share one clock in 4-wire SPI.

### Stalls and timing

| Assembly | Opcode | Encoding `[10:0]` | Does |
|---|---|---|---|
| `WAIT Rpattern, Rmask` | `01000` | `Ra` = pattern, `Rb` = mask | Stall until `(pins & Rmask) == (Rpattern & Rmask)` |
| `WAIT Rpattern, Rmask, Rt` | `01000` | as above, `Rt` in `[10:8]`, `[1]` = 1 | Also stop after `Rt` periods of N clocks (N = the core's `RATE`, so up to 255 × 65536 cycles). `Rt` is then the periods left: 0 = timed out without a match, at least 1 after a match. `Rt` = 0 at the start tests the pins once (1 cycle) |
| `DELAY N` | `01001` | `[10:0]` = N - 1 | Take N cycles in total (N = 1..2048). `DELAY 1` is a 1-cycle NOP, `DELAY 0` emits nothing |
| `RATE Rhi, Rlo` | `01100` | `Ra` = high byte, `Rb` = low byte | Serial bit period N = `{Rhi, Rlo}` clocks, 0 = 65536. N = f_clk / bit rate |

### Data and ALU

| Assembly | Opcode | Does |
|---|---|---|
| `LDI Rd, imm` | `10000` | `Rd = [7:0]`. A label gives its address |
| `MOV Rd, Ra` | `10001` | `Rd = Ra` |
| `XOR Rd, Ra, Rb` | `10010` | `Rd = Ra ^ Rb` |
| `NOT Rd, Ra` | `10011`, `[1:0]` = `00` | `Rd = ~Ra` |
| `SHR Rd, Ra` | `10011`, `[1:0]` = `01` | `Rd = Ra >> 1` (0 into bit 7) |
| `ROR Rd, Ra` | `10011`, `[1:0]` = `10` | Rotate right: bit 0 goes to bit 7 |
| `SWAP Rd, Ra` | `10011`, `[1:0]` = `11` | Swap the nibbles: `{Ra[3:0], Ra[7:4]}` |
| `ADD Rd, Ra, Rb` | `10100` | `Rd = Ra + Rb` (mod 256). `ADD Rx, Rx, Rx` shifts left |
| `SUB Rd, Ra, Rb` | `10101` | `Rd = Ra - Rb` (mod 256) |
| `AND Rd, Ra, Rb` | `10110` | `Rd = Ra & Rb` |
| `OR Rd, Ra, Rb` | `10111` | `Rd = Ra \| Rb` |

### Control flow

| Assembly | Opcode | Encoding | Does |
|---|---|---|---|
| `JMP addr` | `11010` | `[7:0]` = addr | Jump |
| `CALL addr` | `11000` | `[7:0]` = addr | Push the address after the `CALL` (and the page), jump |
| `RET` | `11001` | | Pop and return to the caller's address and page |
| `JMPA Rt, Ra, cond` | `11100` | `Rd` = `Rt`, `Ra`, `[4:2]` bit index, `[1:0]` cond | If the condition on `Ra` holds, jump to the address in `Rt` |
| `JMPB Rt, Ra, Rb, cond` | `11101` | `Rd` = `Rt`, `Ra`, `Rb`, `[1:0]` cond | If the unsigned comparison of `Ra` and `Rb` holds, jump to `Rt` |

| `[1:0]` | `JMPA` | `JMPB` |
|---|---|---|
| `00` | `EQZ`: `Ra == 0` | `EQ`: `Ra == Rb` |
| `01` | `NEZ`: `Ra != 0` | `NE`: `Ra != Rb` |
| `10` | `BIT1 n`: bit n of `Ra` is 1 | `LT`: `Ra < Rb` |
| `11` | `BIT0 n`: bit n of `Ra` is 0 | `GE`: `Ra >= Rb` |

The return stack holds 4 entries; a fifth `CALL` drops the oldest. Stepping past address 255 wraps to 0 in the same page.

### Memory and pages

| Assembly | Opcode | Encoding | Does |
|---|---|---|---|
| `LOAD Rd, Ra, L\|H` | `00010` | `Rd`, `Ra` = address reg, `[0]` = 1 for H | `Rd` = the low (L) or high (H) byte of word `[Ra]` of the data page. 3 cycles; the next instruction can use `Rd` |
| `LOAD Rd, Ra+, L\|H` | `00010` | as above, `[1]` = 1 | Also `Ra` = `Ra` + 1 (written as the `LOAD` executes; if `Rd` = `Ra`, the loaded byte wins). Walks a table without an `ADD` |
| `STORE Ra, Rh, Rl` | `01101` | `Rd` = address reg, `Ra` = high byte, `Rb` = low byte | Word `[Ra]` of the data page = `{Rh, Rl}`. 3 cycles; storing into the next word runs the new word |
| `PAGE CODE, n` | `01011` | `[10]` = 0, `[0]` = n | The next **taken** jump (`JMP`, `CALL`, `JMPA`, `JMPB`) goes to page n. Not-taken jumps and plain stepping stay in the current page. `RET` returns to the caller's page and cancels a pending `PAGE CODE` |
| `PAGE DATA, n` | `01011` | `[10]` = 1, `[0]` = n | `STORE` writes and `LOAD` reads page n from now on |

After a restart each core's code page and data page are its own page. A `STORE` into a page the core's write mask (host config register `0x02`) does not allow is dropped, still takes 3 cycles, and sets the core's sticky fault flag. If both cores write the same word in the same cycle, the core chosen by config register `0x03` wins and both cores' collision flags are set.

### Mailboxes

| Assembly | Opcode | Encoding | Does |
|---|---|---|---|
| `SEND n, Rs` | `01110` | `[10:8]` = n, `Ra` = `Rs` | Queue `Rs` for core n. Stalls only while that queue (2 deep) is full |
| `RECV Rd, n` | `01111` | `Rd`, `[7:5]` = n | `Rd` = the oldest byte from core n. Stalls only while there is none |
| `MBOX Rd, IN` | `01010` | `Rd`, `[0]` = 0 | `Rd` bit k = 1: a byte from core k is waiting. Never stalls |
| `MBOX Rd, OUT` | `01010` | `Rd`, `[0]` = 1 | `Rd` bit k = 1: the queue to core k is full. Never stalls |

A core number that does not exist (or the core's own number) makes `SEND`/`RECV` a NOP. Restarting a core (HALT with RESUME = 0) empties its queues in both directions; resuming keeps them.

## Assembler

```bash
python3 test/assembling/assembler.py prog.asm prog.hex
```

- Case-insensitive; `;` or `#` starts a comment; commas are optional.
- `label:` defines a label (it may share a line with an instruction). Labels are 8-bit addresses inside the file's page.
- `.equ NAME, value` defines a constant; `.org addr` continues at `addr`, filling the gap with `NOP`; `.word a, b, ...` puts raw 16-bit words (tables for `LOAD`; labels allowed).
- Numbers: `12`, `0x0C`, `0b1100`. `LDI` also takes -128..-1.
- `DELAY N` is the total cycle count; the assembler emits N - 1.
- Errors give the line number and the reason (unknown register, field out of range, missing bit index, and so on).

Output is a `$readmemh` file, one 16-bit word per line, loaded through the pins as described in [`info.md`](info.md).

## Writing cycle-exact code

- Count cycles from one pin change to the next: every path between two `OUT_P`/`OUT_I` must add up to the bit period. Jumps are always 2 cycles, so both sides of a branch can be balanced with `DELAY`.
- `JMPA`/`JMPB` take their target from a register, so load it with `LDI Rt, label` first (1 cycle).
- Shift left with `ADD Rx, Rx, Rx`, right with `SHR`. To walk the bits of a byte, test bit 7 (`JMPA ..., BIT1 7`) and shift left, or bit 0 and shift right.
- Keep data in `.word` tables and read it with `LOAD` (two bytes per word: `SHR` the byte index for the word, bit 0 picks `L` or `H`). [`ws2812.asm`](../test/assembling/ws2812.asm) does this inside a 75-cycle bit.
- [`usb_ls_tx.asm`](../test/assembling/usb_ls_tx.asm) shows all of this at 40 cycles per bit, with every path annotated.
