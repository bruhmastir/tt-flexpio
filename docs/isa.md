# FlexPIO v3 instruction set reference

> **v3 target design, not built yet.** This describes the v3 instruction set as specified in [`design-notes.md`](design-notes.md) ("v3: 32-bit ISA, host port, separate data memory", decided 2026-12-07). The RTL, the assembler and the examples still implement v2; the v2 reference is on the `dual-core` branch (tag `v2-dual-core` once made). Items marked **Deferred** have their encoding reserved but are not in the base build; until they exist they run as 1-cycle `NOP`s and the assembler rejects them.

This is the reference for programs that run on a FlexPIO core: the machine model, every instruction with its encoding and timing, and the assembler syntax. The opcode values will come from [`src/flexpio_isa.vh`](../src/flexpio_isa.vh), the single source of truth in the RTL; the assembler is [`test/assembling/assembler.py`](../test/assembling/assembler.py).

## Machine model

| Item | Per core |
|---|---|
| Registers | `R0`-`R15`, 8 bits each. `R0` always reads 0 and ignores writes |
| Program counter | 9 bits: the whole 512-word instruction memory, no pages |
| Return stack | 4 entries of 9 bits. `RET` with an empty stack goes to address 0 |
| Instruction memory | 512 words of 32 bits, the core's own (one dual-port SRAM per core) |
| Serial unit | one shift register, bit period N set by `RATE`, SPI modes 0-3 |
| Side-set | 2 consecutive pins from a base pin set by the host (config `0x04`/`0x05`) |
| Mailboxes | one 2-deep byte queue to each other core, one from each |

- **Data memory:** 1024 bytes, shared by both cores, separate from the instruction memories. `LOAD`/`STORE` address it as `base + Ra`. Each core has its own port, so the cores never wait for each other, and the host reads and writes it while both cores run.
- **Pins:** three 8-bit groups, chosen by a 2-bit field `G` (see [Pins](#pins)). Every pin of groups 0 and 1 is either **free** or owned by one core. A core only changes the pins it owns. Every core can read every pin. Inputs pass through 2-flop synchronisers, so a core sees a pad change 2 cycles late.
- **Arithmetic** is 8-bit and wraps. There are no flags: branches compare registers directly.
- **After reset** every core is halted and the memories hold random data. The host loads the program through the host port, then starts the core with `RUN` (see [`info.md`](info.md)).

## Pins

| `G` | Pins | Direction | Notes |
|---|---|---|---|
| 0 | `uio[7:0]` | per pin | level, direction and owner per pin |
| 1 | `uo[7:0]` | output only | bit 7 is the host port's SDO and ignores writes. `Z` mode holds the level (`uo` has no high-Z) |
| 2 | `ui[7:0]` | input only | bits 7:5 read the host port pins; writes do nothing |
| 3 | reserved | | reads 0 |

- **Pin numbers** (serial unit, side-set base) are 5 bits: 0-7 = `uio`, 8-15 = `uo`, 16-23 = `ui`.
- **Owners.** After reset every pin is free: a free `uio` pin is high-Z, a free `uo` pin holds its last level.
  - `PINOWN ... CLAIM` takes pins that are free or already the core's own; `PINOWN ... FREE` releases pins the core owns. The host can set any owner at any time.
  - Nothing moves automatically: a halted core keeps its pins until it or the host frees them.
- **Writes to pins the core does not own** (including free pins) are skipped and set the core's sticky **pin-fault** flag. That covers side-set, the pins selected by an `OUT_P`/`OUT_I` mask, and the serial unit's data and clock pins.
- **Modes** (`ZERO`, `Z`) of `OUT_P`/`OUT_I` apply only to the core's own unselected pins and never fault.
- **Halted core:** it runs nothing, so neither `OUT_*` nor side-set changes anything. Its group-0 pins are released (high-Z) while it is halted and its group-1 pins keep their level; it keeps ownership.

## Timing

Timing never depends on data, so a program's cycle count can be read off its listing.

| Instruction | Cycles |
|---|---|
| Everything not listed below | 1 |
| `JMP`, `CALL`, `RET`, `BR`, `BRBIT`, `DJNZ` (and `JMPR`, `BRQ` when added) | 2, taken or not |
| `STORE`, `CSTORE` | 1 (the memories have their own write ports, so no fetch is lost) |
| `LOAD` | 2 expected (address into the data memory in execute, data into `Rd` in the second cycle). To be confirmed by the early GDS run; if it becomes 3, the cost is still fixed |
| `DELAY N` | N, from 1 to 65536 |
| `WAIT` | 1 + cycles until the pins match (with a timeout: at most `Rt` × N + 1) |
| `OUT_S`, `IN_S` of `count` bits | `count x N + 2` |
| `SEND` | 1 + cycles the queue stays full |
| `RECV` | 1 + cycles the queue stays empty. A `SEND` executed at cycle t lets a waiting `RECV` finish at t + 1 |

A pin written by `OUT_P`/`OUT_I` or side-set changes on the pad at the end of that instruction's cycle. `HALT` from the host freezes a core between instructions without repeating any side effect.

## Encoding

Every instruction is one 32-bit word.

| Bits | Field |
|---|---|
| `[31:26]` | opcode (6 bits, 64 opcodes) |
| `[25:23]` | side-set, on every instruction except `CSTORE`: `[25]` enable, `[24:23]` the levels of the 2 side-set pins |
| `[22:19]` | `Rd` (common position) |
| `[18:15]` | `Ra` (common position) |
| `[14:11]` | `Rb` (common position) |
| `[1:0]` | `G`, the pin group, where an instruction has one |

Branches use their own layout: condition `[22:21]`, `Ra` `[20:17]`, operand `[16:9]`, target `[8:0]`.

- **Side-set** takes effect at the same edge as the instruction's own pin writes; for a stalling instruction, in its first cycle. If side-set and `OUT_P`/`OUT_I` drive the same pin in one instruction, side-set wins. Each of its 2 pins is checked against the owner in the cycle it runs; a pin the core does not own is skipped and sets the pin-fault flag.
- **Reserved opcodes** (deferred instructions and the free range) execute as 1-cycle `NOP`s. The all-zero word is the canonical `NOP`.

## Instructions

### Pins and serial (`00xxxx`)

| Opcode | Assembly | Fields | Does | Status |
|---|---|---|---|---|
| `000000` | `NOP` | | | Base |
| `000001` | `IN_P Rd, G, Rmask` | `Rd`, `Ra` = mask, `G` | `Rd` = pins of group G & `Rmask` | Base |
| `000010` | `IN_P Rd, G, #mask` | `Rd`, mask `[14:7]`, `G` | Same with an immediate mask | Base |
| `000011` | `OUT_P Rval, G, Rmask [, mode]` | `Ra` = value, `Rb` = mask, mode `[3:2]`, `G` | Pins in the mask = the matching bits of `Rval`; `mode` sets the core's other own pins | Base |
| `000100` | `OUT_I G, #val, #mask [, mode]` | value `[22:15]`, mask `[14:7]`, mode `[3:2]`, `G` | Every masked pin gets **its own** bit of the value | Base |
| `000101` | `PINOWN Rd, G, CLAIM\|FREE, Rmask\|#mask` | `Rd` `[22:19]`, `Ra` = mask `[18:15]`, immediate mask `[14:7]`, immediate `[5]`, `FREE` `[4]`, `G` | `CLAIM`: pins in the mask that are free or already mine become mine. `FREE`: pins in the mask that are mine become free. Either way `Rd` = the pins of group G this core holds afterwards | Base |
| `000110` | `IN_S Rd, pin, bits [, flags]` | `Rd`, data pin `[18:14]`, clock pin `[13:9]`, bits `[8:6]` (`000` = 8), flags `[5:0]` | Shift `bits` bits in from `pin`, sampled in the middle of each bit period | Base |
| `000111` | `OUT_S Rs, pin, bits [, flags]` | as `IN_S`, `Rs` in `[22:19]` | Shift `bits` bits of `Rs` out on `pin` | Base |
| `001000` | `RATE Rhi, Rlo` | `Ra`, `Rb` | Serial bit period N = `{Rhi, Rlo}` clocks, 0 = 65536. N = f_clk / bit rate | Base |
| `001001` | `RATE #n` | `[15:0]` | Immediate bit period (0 = 65536) | Base |

`mode` for the unselected pins: `HOLD` (`00`, keep level and direction), `ZERO` (`10`, drive 0), `Z` (`11`, release to high-Z; on group 1 it holds the level). `01` is reserved. `OUT_P R0, G, Rlow, Z` pulls the pins in `Rlow` low and releases the core's other pins: that is an open-drain bus such as I2C.

**Serial flags** `[5:0]`:
- `[0]` MSB first (otherwise LSB first).
- `[1]` drive a clock on the clock pin.
- `[2]` CPOL and `[3]` CPHA: **SPI modes 0-3 in hardware**. The clock pin is any pin, not tied to the data pin.
- `[4]` FIFO (Deferred): `OUT_S` takes its byte from the host-to-core FIFO and `IN_S` puts its byte into the core-to-host FIFO. In the base the assembler rejects it and the hardware ignores it.
- `[5]` reserved.

While a transfer runs, the serial unit drives its pins; afterwards they return to their `OUT_P`/`OUT_I` state. Its pins follow the owner rule (skipped and a pin fault if the core does not own them). `IN_S` needs N ≥ 6 (the 2-cycle input lag); `OUT_S` with a clock needs N ≥ 2.

### Stalls, memory and messages (`01xxxx`)

| Opcode | Assembly | Fields | Does | Status |
|---|---|---|---|---|
| `010000` | `WAIT Rpat, G, Rmask [, Rt]` | `Rd` = `Rt`, `Ra` = pattern, `Rb` = mask, timeout on `[2]`, `G` | Stall until `(pins & mask) == (pattern & mask)`. With `Rt`, also stop after `Rt` periods of N clocks; `Rt` is then the periods left (0 = timed out) | Base |
| `010001` | `WAIT G, #pat, #mask [, Rt]` | `Rt` `[22:19]`, pattern `[18:11]`, mask `[10:3]`, timeout on `[2]`, `G` | Immediate pattern and mask: no `LDI`s before a `WAIT` | Base |
| `010010` | `DELAY N` | `[15:0]` = N - 1 | Take N cycles in total, N = 1-65536 | Base |
| `010100` | `LOAD Rd, [base + Ra][+]` | `Rd`, `Ra`, base `[14:5]`, `+` `[4]` | `Rd` = data byte at (base + `Ra`) mod 1024; `+` increments `Ra` (wraps at 255) | Base |
| `010101` | `STORE Rs, [base + Ra][+]` | `Rs` in `[22:19]`, as `LOAD` | Data byte at (base + `Ra`) mod 1024 = `Rs` | Base |
| `010110` | `SEND n, Rs` | n `[21:19]`, `Ra` = `Rs` | Queue `Rs` for core n. Stalls only while that queue (2 deep) is full | Base |
| `010111` | `RECV Rd, n` | `Rd`, n `[17:15]` | `Rd` = the oldest byte from core n. Stalls only while there is none | Base |
| `011000` | `MBOX Rd, IN\|OUT` | `Rd`, `[0]` | `IN`: bit k = a byte from core k is waiting. `OUT`: bit k = the queue to core k is full. Never stalls | Base |
| `011001` | `PUSH Rs` | `Ra` = `Rs` | Into the core-to-host FIFO; stalls while full | Deferred |
| `011010` | `PULL Rd` | `Rd` | From the host-to-core FIFO; stalls while empty | Deferred |
| `011011` | `FSTAT Rd, IN\|OUT` | `Rd`, `[0]` | `IN`: bytes waiting from the host; `OUT`: free slots to the host. Never stalls | Deferred |
| `011100` | `IRQ` | | Sets this core's IRQ flag for the host | Deferred |
| `011101` | `CSTORE core, Raddr [, hi], R3, R2, R1, R0` | **no side-set:** core `[25]`, address bit 8 `[24]`, byte 3 `[22:19]`, `Raddr` `[18:15]`, byte 2 `[14:11]`, byte 1 `[10:7]`, byte 0 `[6:3]`; `[23]` and `[2:0]` are 0 | Instruction word `{hi, Raddr}` of `core`'s memory = `{R3, R2, R1, R0}` | Base |

**`LOAD`/`STORE`.**
- The address is a 10-bit immediate base plus the 8-bit `Ra`, so a table of up to 256 bytes can sit anywhere and be indexed by a register.
- A `LOAD` right after a `STORE` to the same byte sees the new byte.
- Both cores writing the same word in one cycle: different bytes are merged so both land; the same byte, core 0 wins and both cores' collision flags are set. Neither core stalls.

**`CSTORE`** writes code, for this core or the other one:
- The word is any four registers, high byte first, read in one cycle.
- Two cores `CSTORE`ing into the same memory in the same cycle: core 0 wins, the other write is dropped, both collision flags are set, neither core stalls.
- If the word being written is fetched in the same cycle, the new word is forwarded: a `CSTORE` into the word right after itself runs the new word.
- **Hot-swapping:** write a new routine into a part of the memory the core is not executing, then jump to it (for example the two 256-word halves as double buffers).

**`PINOWN`.**
- Both cores claiming the same free pin in the same cycle: core 0 gets it, and core 1's `Rd` shows that it did not.
- A claim sees the owners as they were at the start of the cycle, so a pin the other core frees in the same cycle is not yet free: retry.
- Test the result with `BR`, for example `BR NE, Rd, #mask, retry`.
- In group 2 `PINOWN` does nothing and writes 0. In group 1, bit 7 (the host's pin) always reads as not held.
- To give pins to the other core: one core frees them, the other claims them (or the host sets the owner).

A core number that does not exist (or the core's own number) makes `SEND`/`RECV` a `NOP`. `RESTART` empties a core's queues in both directions; `RUN` after `HALT` keeps them.

### Data and ALU (`10xxxx`)

| Opcode | Assembly | Fields | Does |
|---|---|---|---|
| `100000` | `LDI Rd, #imm` | `Rd`, `[14:7]` | `Rd = imm` |
| `100001` | `MOV Rd, Ra` | `Rd`, `Ra` | `Rd = Ra` |
| `100010` | `op Rd, Ra, Rb` | `Rd`, `Ra`, `Rb`, op `[3:0]` | ALU, register operand |
| `100011` | `op Rd, Ra, #imm` | `Rd`, `Ra`, `[14:7]`, op `[3:0]` | ALU, immediate operand |

| op | Mnemonic | Does |
|---|---|---|
| `0` | `ADD` | `Rd = Ra + B` (mod 256) |
| `1` | `SUB` | `Rd = Ra - B` (mod 256) |
| `2` | `AND` | `Rd = Ra & B` |
| `3` | `OR` | `Rd = Ra \| B` |
| `4` | `XOR` | `Rd = Ra ^ B` |
| `5` | `SHL` | shift left by `B[2:0]`, 0 in |
| `6` | `SHR` | shift right by `B[2:0]`, 0 in |
| `7` | `ROL` | rotate left by `B[2:0]` |
| `8` | `ROR` | rotate right by `B[2:0]` |
| `9` | `NOT` | `Rd = ~Ra` |
| `A` | `SWAP` | swap the nibbles of `Ra` |
| `B` | `BREV` | reverse the bit order of `Ra` (LSB/MSB-first conversion) |
| `C` | `PAR` | `Rd` = parity of `Ra`, 0 or 1 (UART parity, PS/2, SWD) |
| `D`-`F` | reserved | no register write |

`B` is `Rb` or the immediate. Unary ops (`NOT`, `SWAP`, `BREV`, `PAR`) ignore it.

### Control (`11xxxx`, every one 2 cycles, taken or not)

| Opcode | Assembly | Fields | Does | Status |
|---|---|---|---|---|
| `110000` | `JMP t` | `[8:0]` | Jump | Base |
| `110001` | `CALL t` | `[8:0]` | Push the next address, jump. The return stack holds 4 entries; a fifth `CALL` drops the oldest | Base |
| `110010` | `RET` | | Pop and return | Base |
| `110011` | `JMPR Ra, base` | `Ra` `[20:17]`, base `[8:0]` | Jump to base + `Ra` (jump tables, state machines) | Deferred |
| `110100` | `BR cond, Ra, Rb, t` | cond `[22:21]`, `Ra` `[20:17]`, `Rb` `[16:13]`, `[8:0]` | Jump if the unsigned comparison holds | Base |
| `110101` | `BR cond, Ra, #imm, t` | cond, `Ra`, imm `[16:9]`, `[8:0]` | Compare with an immediate | Base |
| `110110` | `BRBIT Ra, n, 0\|1, t` | value `[21]`, `Ra`, bit `[16:14]`, `[8:0]` | Jump if bit n of `Ra` is the value | Base |
| `110111` | `DJNZ Ra, t` | `Ra`, `[8:0]` | `Ra` -= 1, jump if the result is not 0 | Base |
| `111000` | `BRQ cond, k, t` | cond `[22:21]`, k `[19:17]`, `[8:0]` | Jump if: host data waiting / room to the host / a message from core k / room to core k | Deferred |

| cond | `BR` |
|---|---|
| `00` | `EQ`: `Ra == B` |
| `01` | `NE`: `Ra != B` |
| `10` | `LT`: `Ra < B` (unsigned) |
| `11` | `GE`: `Ra >= B` (unsigned) |

Stepping past address 511 wraps to 0. Every target reaches the whole 512 words.

Free opcodes: 22 of 64, kept for optional helpers (a CRC unit, line coding in the serial unit).

## Assembler

```bash
python3 test/assembling/assembler.py prog.asm prog.hex
```

> The v3 assembler is build step 1 and not written yet. It will accept the v2 mnemonics wherever their meaning is unchanged, so most v2 programs port mechanically.

- Case-insensitive; `;` or `#` starts a comment; commas are optional.
- `label:` defines a label (it may share a line with an instruction). Labels are 9-bit addresses.
- `.equ NAME, value` defines a constant; `.org addr` continues at `addr`, filling the gap with `NOP`.
- Numbers: `12`, `0x0C`, `0b1100`. Immediates also take -128..-1.
- `DELAY N` is the total cycle count; the assembler emits N - 1.
- Side-set will be written as a suffix on any instruction (syntax to be fixed in build step 1).
- Deferred mnemonics are rejected until they exist.
- Errors give the line number and the reason.

Output is a `$readmemh` file, one 32-bit word per line, loaded through the host port as described in [`info.md`](info.md).

## Writing cycle-exact code

- Count cycles from one pin change to the next: every path between two pin writes must add up to the bit period. Branches are always 2 cycles, so both sides of a branch can be balanced with `DELAY`.
- Branches carry their target, so a conditional jump is one `BR` (2 cycles, no register). In v2 it was `LDI` + `JMPA`/`JMPB` (3 cycles and a register).
- Put clocks and strobes on side-set: SPI SCK + CS, I2C SCL + SDA, USB D+ / D-, SWD SWCLK + SWDIO. That removes most separate `OUT_I`s and balancing `DELAY`s.
- `WAIT` with an immediate pattern needs no `LDI`s, and loop counters are one `DJNZ`.
- Keep tables in data memory and index them with `LOAD Rd, [table + Ri]+`.
