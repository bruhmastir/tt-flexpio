# FlexPIO v3 instruction set reference

> **Status:** this describes FlexPIO v3 as built: the RTL in [`src/`](../src/), taped out from branch `v3-main`. The v2 reference is on the `dual-core` branch (tag `v2-dual-core`). Every instruction listed here exists in the hardware and the assembler.

This is the reference for programs that run on a FlexPIO core: the machine model, every instruction with its encoding and timing, and the assembler syntax. The opcode values come from [`src/flexpio_isa.vh`](../src/flexpio_isa.vh), the single source of truth in the RTL; the assembler is [`test/assembling/assembler.py`](../test/assembling/assembler.py).

## Machine model

| Item | Per core |
|---|---|
| Registers | `R0`-`R15`, 16 bits each. `R0` always reads 0 and ignores writes |
| Program counter | 9 bits: the whole 512-word instruction memory, no pages |
| Return stack | 4 entries of 9 bits. `RET` with an empty stack goes to address 0 |
| Instruction memory | 512 words of 32 bits, the core's own (one dual-port SRAM per core) |
| Serial unit | one shift register, bit period N set by `RATE`, SPI modes 0-3, line coding and chaining set by `SERMODE` |
| CRC unit | one 32-bit CRC register with its own polynomial and start value (`CRC`, `CRCRD`, `CRCCFG`) |
| Side-set | 2 consecutive pins from a base pin set by the host (config `0x04`/`0x05`) |
| Mailboxes | one 2-deep queue of 16-bit messages to each other core, one from each |
| Host FIFOs | an 8-byte FIFO from the host and an 8-byte FIFO to the host (`PULL`, `PUSH`, `FSTAT`, `BRQ`) |

- **Data memory:** 2048 bytes (one 1024 x 16 dual-port SRAM), shared by both cores, separate from the instruction memories, with byte and 16-bit word access. `LOAD`/`STORE` address it as `base + Ra`, so one register reaches all 2048 bytes. Each core has its own port, so the cores never wait for each other, and the host reads and writes it while both cores run.
- **Pins:** three 8-bit groups, chosen by a 2-bit field `G` (see [Pins](#pins)). Pin instructions use the low byte of a register, and `IN_P` zero-extends. Every pin of groups 0 and 1 is either **free** or owned by one core. A core only changes the pins it owns. Every core can read every pin. Inputs pass through 2-flop synchronisers, so a core sees a pad change 2 cycles late.
- **Arithmetic** is 16-bit and wraps. There are no flags (no carry): branches compare registers directly, and 32-bit values such as CRC32 go to the CRC unit.
- **After reset** every core is halted and the memories hold random data. The host loads the program through the host port, then starts the core with `RUN` (see [`info.md`](info.md)).

## Pins

| `G` | Pins | Direction | Notes |
|---|---|---|---|
| 0 | `uio[7:0]` | per pin | level, direction and owner per pin |
| 1 | `uo[7:0]` | output only | bit 7 is the host port's SDO: it ignores writes and reads 0. `Z` mode holds the level (`uo` has no high-Z) |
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
| `JMP`, `CALL`, `RET`, `JMPR`, `BR`, `BRBIT`, `DJNZ`, `BRQ` | 2, taken or not |
| `STORE`, `CSTORE` | 1 (the memories have their own write ports, so no fetch is lost) |
| `LOAD` | 2 (address into the data memory in execute, data into `Rd` in the second cycle) |
| `DELAY N` | N, from 1 to 65536 |
| `WAIT` | 1 + cycles until the pins match (with a timeout: at most `Rt` × N + 1) |
| `OUT_S`, `IN_S` of `count` bits | `count x N + 2`. A chained `OUT_S` (`SERMODE` `CHAIN`) takes 1 cycle once the unit accepts it |
| `SEND` | 1 + cycles the queue stays full |
| `RECV` | 1 + cycles the queue stays empty. A `SEND` executed at cycle t lets a waiting `RECV` finish at t + 1 |
| `PUSH` | 1 + cycles the FIFO to the host stays full |
| `PULL` | 1 + cycles the FIFO from the host stays empty |
| `CRC`, `CRCRD`, `CRCCFG` | 1 + cycles the CRC unit is still shifting an earlier `CRC` (1 bit per clock, at most 16) |

A pin written by `OUT_P`/`OUT_I` or side-set changes on the pad at the end of that instruction's cycle. `HALT` from the host freezes a core between instructions without repeating any side effect; `STEP` lets a halted core run exactly one instruction, with its stalls.

## Encoding

Every instruction is one 32-bit word.

| Bits | Field |
|---|---|
| `[31:26]` | opcode (6 bits, 64 opcodes) |
| `[25:23]` | side-set, on every instruction: `[25]` enable, `[24:23]` the levels of the 2 side-set pins |
| `[22:19]` | `Rd` (common position) |
| `[18:15]` | `Ra` (common position) |
| `[14:11]` | `Rb` (common position) |
| `[1:0]` | `G`, the pin group, where an instruction has one |

Branches use their own layout: condition `[22:21]`, `Ra` `[20:17]`, operand `[16:9]`, target `[8:0]`.

- **Side-set** takes effect at the same edge as the instruction's own pin writes; for a stalling instruction, in its first cycle. If side-set and `OUT_P`/`OUT_I` drive the same pin in one instruction, side-set wins. Each of its 2 pins is checked against the owner in the cycle it runs; a pin the core does not own is skipped and sets the pin-fault flag.
- **Free opcodes** (see the end of [Instructions](#instructions)) execute as 1-cycle `NOP`s. The all-zero word is the canonical `NOP`.

## Instructions

### Pins and serial (`00xxxx`)

| Opcode | Assembly | Fields | Does | Status |
|---|---|---|---|---|
| `000000` | `NOP` | | | Built |
| `000001` | `IN_P Rd, G, Rmask` | `Rd`, `Ra` = mask, `G` | `Rd` = pins of group G & `Rmask`, zero-extended | Built |
| `000010` | `IN_P Rd, G, #mask` | `Rd`, mask `[14:7]`, `G` | Same with an immediate mask | Built |
| `000011` | `OUT_P Rval, G, Rmask [, mode]` | `Ra` = value, `Rb` = mask, mode `[3:2]`, `G` | Pins in the mask = the matching bits of `Rval`; `mode` sets the core's other own pins | Built |
| `000100` | `OUT_I G, #val, #mask [, mode]` | value `[22:15]`, mask `[14:7]`, mode `[3:2]`, `G` | Every masked pin gets **its own** bit of the value | Built |
| `000101` | `PINOWN Rd, G, CLAIM\|FREE, Rmask\|#mask` | `Rd` `[22:19]`, `Ra` = mask `[18:15]`, immediate mask `[14:7]`, immediate `[5]`, `FREE` `[4]`, `G` | `CLAIM`: pins in the mask that are free or already mine become mine. `FREE`: pins in the mask that are mine become free. Either way `Rd` = the pins of group G this core holds afterwards | Built |
| `000110` | `IN_S Rd, pin, bits [, flags]` | `Rd`, data pin `[18:14]`, clock pin `[13:9]`, bits `[8:5]` (`0000` = 16), flags `[4:0]` | Shift 1-16 bits in from `pin`, sampled in the middle of each bit period | Built |
| `000111` | `OUT_S Rs, pin, bits [, flags]` | as `IN_S`, `Rs` in `[22:19]` | Shift 1-16 bits of `Rs` out on `pin` | Built |
| `001000` | `RATE Rn` | `Ra` = `Rn` | Serial bit period N = `Rn` clocks, 0 = 65536. N = f_clk / bit rate | Built |
| `001001` | `RATE #n` | `[15:0]` | Immediate bit period (0 = 65536) | Built |
| `001010` | `SERMODE #mode` | `[7:0]` | Sets the core's serial mode register: line code, differential output, CRC feed, SE0 detection, chaining, resync (see [Helpers](#helpers)) | Built |
| `001011` | `CRCCFG Ra, Rb, POLY\|INIT` | `Ra` `[18:15]`, `Rb` `[14:11]`, `INIT` `[0]` | The core's CRC polynomial (`POLY`) or start value (`INIT`) = `{Ra, Rb}` (32 bits) | Built |

`mode` for the unselected pins: `HOLD` (`00`, keep level and direction), `ZERO` (`10`, drive 0), `Z` (`11`, release to high-Z; on group 1 it holds the level). `01` is reserved and acts as `HOLD`. `OUT_P R0, G, Rlow, Z` pulls the pins in `Rlow` low and releases the core's other pins: that is an open-drain bus such as I2C.

**Serial flags** `[4:0]`:
- `[0]` MSB first (otherwise LSB first).
- `[1]` drive a clock on the clock pin.
- `[2]` CPOL and `[3]` CPHA: **SPI modes 0-3 in hardware**. The clock pin is any pin, not tied to the data pin. With `SERMODE` `DIFF` and no clock, `[2]` on an `OUT_S` sends SE0 instead of data (see [Helpers](#helpers)).
- `[4]` reserved (planned as a host-FIFO source/sink). The hardware ignores it and the assembler has no syntax for it; use `PULL`/`PUSH` around the transfer.
- Line coding, CRC feeding, SE0 detection, chaining and resync are not per-instruction flags: they live in the serial mode register set by `SERMODE`.

While a transfer runs, the serial unit drives its pins; afterwards they return to their `OUT_P`/`OUT_I` state. Its pins follow the owner rule (skipped and a pin fault if the core does not own them). Outputs reach pins 0-15 only; input is read from any of the 24 pins. `IN_S` needs N ≥ 6 (the 2-cycle input lag); `OUT_S` with a clock needs N ≥ 2.

### Stalls, memory and messages (`01xxxx`)

| Opcode | Assembly | Fields | Does | Status |
|---|---|---|---|---|
| `010000` | `WAIT Rpat, G, Rmask [, Rt]` | `Rd` = `Rt`, `Ra` = pattern, `Rb` = mask, timeout on `[2]`, `G` | Stall until `(pins & mask) == (pattern & mask)`. With `Rt`, also stop after `Rt` periods of N clocks; `Rt` is then the periods left (0 = timed out) | Built |
| `010001` | `WAIT G, #pat, #mask [, Rt]` | `Rt` `[22:19]`, pattern `[18:11]`, mask `[10:3]`, timeout on `[2]`, `G` | Immediate pattern and mask: no `LDI`s before a `WAIT` | Built |
| `010010` | `DELAY N` | `[15:0]` = N - 1 | Take N cycles in total, N = 1-65536 | Built |
| `010100` | `LOAD[.W] Rd, [base + Ra][+]` | `Rd`, `Ra`, base `[14:5]`, `+` `[4]`, `W` `[3]` | `Rd` = the byte (zero-extended) or, with `.W`, the 16-bit word at (base + `Ra`) mod 2048; `+` adds 1 (byte) or 2 (word) to `Ra` | Built |
| `010101` | `STORE[.W] Rs, [base + Ra][+]` | `Rs` in `[22:19]`, as `LOAD` | The byte at (base + `Ra`) = low byte of `Rs`; with `.W`, the word = `Rs` | Built |
| `010110` | `SEND n, Rs` | n `[21:19]`, `Ra` = `Rs` | Queue the 16-bit `Rs` for core n. Stalls only while that queue (2 deep) is full | Built |
| `010111` | `RECV Rd, n` | `Rd`, n `[17:15]` | `Rd` = the oldest message from core n. Stalls only while there is none | Built |
| `011000` | `MBOX Rd, IN\|OUT` | `Rd`, `[0]` | `IN`: bit k = a message from core k is waiting. `OUT`: bit k = the queue to core k is full. Never stalls | Built |
| `011001` | `PUSH Rs` | `Ra` = `Rs` | Low byte of `Rs` into the core-to-host FIFO; stalls while full | Built |
| `011010` | `PULL Rd` | `Rd` | A byte (zero-extended) from the host-to-core FIFO; stalls while empty | Built |
| `011011` | `FSTAT Rd, IN\|OUT` | `Rd`, `[0]` | `IN`: bytes waiting from the host (0-8); `OUT`: free slots to the host (0-8). Never stalls | Built |
| `011100` | `IRQ` | | Sets this core's IRQ flag for the host | Built |
| `011101` | `CSTORE core, Raddr, Rhi, Rlo` | `Rhi` `[22:19]`, `Raddr` `[18:15]`, `Rlo` `[14:11]`, core `[10:8]` | Instruction word `Raddr[8:0]` of `core`'s memory = `{Rhi, Rlo}` | Built |
| `011110` | `CRC Rs, bits [, LSB]` | `Ra` = `Rs`, bits `[3:0]` (`0000` = 16), `LSB` `[4]` | Shift 1-16 bits of `Rs` through the core's CRC register, MSB-first (from bit `bits` - 1 down) or, with `LSB`, reflected (from bit 0 up) | Built |
| `011111` | `CRCRD Rd, L\|H [, CLR]` | `Rd`, `H` `[0]`, `CLR` `[1]` | `Rd` = the low or high 16 bits of the CRC register; `CLR` then sets the register to the start value | Built |

**`LOAD`/`STORE`.**
- The address is a 10-bit immediate base (0-1023) plus `Ra[10:0]`, mod 2048 (`Ra[15:11]` are ignored): a table can sit anywhere and be indexed by a register, and a register alone (base 0) reaches all 2048 bytes.
- A word access (`.W`) uses one 16-bit word of the memory, so its address must be even (bit 0 is ignored).
- A `LOAD` right after a `STORE` to the same byte sees the new byte. A `LOAD` of a word the other core writes in the same cycle returns the word with that write (the SRAM's read-during-write behaviour in its simulation model; not confirmed on silicon).
- Both cores writing the same word in one cycle: different bytes are merged so both land; the same byte, core 0 wins and both cores' collision flags are set. A word write counts as both bytes. Neither core stalls.
- **Write protection** (config `0x07`, host-set, reset `FF` = all allowed): bit 4i + q lets core i write quarter q, where a quarter is 512 bytes (the top 2 address bits). A `STORE` into a quarter its core may not write is dropped and sets that core's sticky write-protect fault flag. Reads and host writes are never protected.

**`CSTORE`** writes code, for this core or the other one:
- The word is two 16-bit registers `{Rhi, Rlo}`; the address is `Raddr[8:0]` (bits 15:9 ignored). A core number that does not exist makes it a `NOP`.
- Side-set works on `CSTORE` like on every other instruction.
- Two cores `CSTORE`ing into the same memory in the same cycle: core 0 wins, the other write is dropped, both collision flags are set, neither core stalls.
- If the word being written is fetched in the same cycle, the new word is forwarded: a `CSTORE` into the word right after itself runs the new word.
- **Hot-swapping:** write a new routine into a part of the memory the core is not executing, then jump to it (for example the two 256-word halves as double buffers).

**`PINOWN`.**
- Both cores claiming the same free pin in the same cycle: core 0 gets it, and core 1's `Rd` shows that it did not.
- A claim sees the owners as they were at the start of the cycle, so a pin the other core frees in the same cycle is not yet free: retry.
- Test the result with `BR`, for example `BR NE, Rd, #mask, retry`.
- In group 2 `PINOWN` does nothing and writes 0. In group 1, bit 7 (the host's pin) always reads as not held.
- To give pins to the other core: one core frees them, the other claims them (or the host sets the owner).

**Host FIFOs** (`PUSH`, `PULL`, `FSTAT`, `IRQ`): each core has an 8-byte FIFO from the host (filled by the host's `PUSH` command) and an 8-byte FIFO to the host (emptied by its `POP` command). `IRQ` sets the core's IRQ flag; the host reads and clears it with `STATUS`, and can route it to the IRQ output on `uo[7]` (config `0x09`, see [`info.md`](info.md)).

A core number that does not exist (or the core's own number) makes `SEND`/`RECV` a `NOP`. `RESTART` empties a core's mailbox queues in both directions and its host FIFOs, sets its CRC register to the start value and its serial mode to 0; `RUN` after `HALT` keeps them. The CRC polynomial, the start value and `RATE` survive `RESTART`.

### Data and ALU (`10xxxx`)

| Opcode | Assembly | Fields | Does |
|---|---|---|---|
| `100000` | `LDI Rd, #imm` | `Rd`, `[15:0]` | `Rd` = the 16-bit immediate |
| `100001` | `MOV Rd, Ra` | `Rd`, `Ra` | `Rd = Ra` |
| `100010` | `op Rd, Ra, Rb` | `Rd`, `Ra`, `Rb`, op `[3:0]` | ALU, register operand |
| `100011` | `op Rd, Ra, #imm` | `Rd`, `Ra`, imm `[14:4]` (11 bits, sign-extended: -1024 to 1023), op `[3:0]` | ALU, immediate operand |

| op | Mnemonic | Does |
|---|---|---|
| `0` | `ADD` | `Rd = Ra + B` (mod 65536) |
| `1` | `SUB` | `Rd = Ra - B` (mod 65536) |
| `2` | `AND` | `Rd = Ra & B` |
| `3` | `OR` | `Rd = Ra \| B` |
| `4` | `XOR` | `Rd = Ra ^ B` |
| `5` | `SHL` | shift left by `B[3:0]` (0-15), 0 in |
| `6` | `SHR` | shift right by `B[3:0]`, 0 in |
| `7` | `ROL` | rotate left by `B[3:0]` |
| `8` | `ROR` | rotate right by `B[3:0]` |
| `9` | `NOT` | `Rd = ~Ra` |
| `A` | `SWAP` | swap the two bytes of `Ra` |
| `B` | `BREV` | reverse all 16 bits of `Ra` (LSB/MSB-first conversion, CRC-16/USB) |
| `C` | `PAR` | `Rd` = parity of `Ra`, 0 or 1 (UART parity, PS/2, SWD) |
| `D` | `BREVB` | reverse the bits inside each byte of `Ra` |
| `E`-`F` | reserved | no register write |

`B` is `Rb` or the immediate. Unary ops (`NOT`, `SWAP`, `BREV`, `PAR`, `BREVB`) ignore it.

### Control (`11xxxx`, every one 2 cycles, taken or not)

| Opcode | Assembly | Fields | Does | Status |
|---|---|---|---|---|
| `110000` | `JMP t` | `[8:0]` | Jump | Built |
| `110001` | `CALL t` | `[8:0]` | Push the next address, jump. The return stack holds 4 entries; a fifth `CALL` drops the oldest | Built |
| `110010` | `RET` | | Pop and return | Built |
| `110011` | `JMPR Ra, base` | `Ra` `[20:17]`, base `[8:0]` | Jump to (base + `Ra[8:0]`) mod 512 (jump tables, state machines) | Built |
| `110100` | `BR cond, Ra, Rb, t` | cond `[22:21]`, `Ra` `[20:17]`, `Rb` `[16:13]`, `[8:0]` | Jump if the unsigned comparison holds | Built |
| `110101` | `BR cond, Ra, #imm, t` | cond, `Ra`, imm `[16:9]`, `[8:0]` | Compare with an immediate 0-255 (zero-extended; larger constants with `LDI` and the register form) | Built |
| `110110` | `BRBIT Ra, n, 0\|1, t` | value `[21]`, `Ra`, bit `[16:13]` (0-15), `[8:0]` | Jump if bit n of `Ra` is the value | Built |
| `110111` | `DJNZ Ra, t` | `Ra`, `[8:0]` | `Ra` -= 1 (16-bit), jump if the result is not 0 | Built |
| `111000` | `BRQ cond, k, t` | cond `[22:21]`, k `[19:17]`, `[8:0]` | Jump if the queue condition holds (table below) | Built |

| cond | `BR` | `BRQ` |
|---|---|---|
| `00` | `EQ`: `Ra == B` | `HDATA`: the FIFO from the host holds a byte |
| `01` | `NE`: `Ra != B` | `HROOM`: the FIFO to the host has room |
| `10` | `LT`: `Ra < B` (unsigned) | `MSG`: a message from core k is waiting |
| `11` | `GE`: `Ra >= B` (unsigned) | `ROOM`: the queue to core k has room |

`BRQ` ignores k for `HDATA`/`HROOM`. For a core k that does not exist (or the core's own number), neither `MSG` nor `ROOM` is ever taken (there is no queue).

Stepping past address 511 wraps to 0. Every target reaches the whole 512 words.

Free opcodes: 24 of 64 (`001100`-`001111`, `010011`, `100100`-`101111`, `111001`-`111111`). They execute as 1-cycle `NOP`s.

## Helpers

The CRC unit and the serial unit's line coding are built into every core. Together they let a core send and receive low-speed USB packets (NRZI, bit stuffing, SE0, CRC5/CRC16) with one instruction per byte.

### CRC unit

- One per core: a 32-bit shift register with a 32-bit polynomial and a 32-bit start value, set by `CRCCFG Ra, Rb, POLY|INIT` (`{Ra, Rb}` = the value). Reset: polynomial `0x0000A001`, start value 0, which is CRC-16/ARC (reflected).
- `CRCCFG ... INIT` only sets the start value; `CRCRD Rd, L|H, CLR` or `RESTART` loads it into the register.
- Any width up to 32 bits; the program aligns the values once (an assembler constant or a host-computed value):
  - **Normal (MSB-first) CRCs:** polynomial and start value left-aligned at bit 31 (CRC-16 `0x8005` → `0x80050000`, CRC-8 `0x07` → `0x07000000`). Shift with `CRC Rs, bits`. The CRC is the top `width` bits of the register (16 bits: `CRCRD H`; 8 bits: `CRCRD H`, then `SHR 8`).
  - **Reflected (LSB-first) CRCs:** the polynomial bit-reversed within its width, right-aligned (CRC-16/USB `0x8005` → `0xA001`, CRC-32 → `0xEDB88320`). Shift with `CRC Rs, bits, LSB`. The CRC is the low `width` bits.
  - A final XOR is done by the program (`NOT`, `XOR`).
- Checked in the tests against the standard check values: CRC-16/ARC, CRC-16/USB, CRC-8/MAXIM (1-Wire, DS18B20), CRC-32 (Ethernet), CRC-16/CCITT-FALSE, CRC-8/SMBUS and CRC-5/USB.
- **Timing:** `CRC` completes in 1 cycle and the unit then shifts 1 bit per clock in the background. A `CRC`, `CRCRD` or `CRCCFG` issued while it is still shifting waits until it is done.
- **Serial feed:** with `SERMODE` `CRC` set, every data bit the serial unit sends or receives (not stuff bits) also goes through the CRC register, in the transfer's own bit order (an LSB-first transfer shifts as reflected). A `CRC` may run during a fed transfer: each fed bit goes in one clock after it arrives, ahead of the `CRC`'s own bits (which wait that clock), so bits go in in the order they arrive and none is lost. `CRC`, `CRCRD` and `CRCCFG` wait while a fed bit is still waiting.

### Serial mode (`SERMODE`)

`SERMODE #mode` sets the core's 8-bit serial mode register. Reset and `RESTART`: 0 (plain, no options).

| Bits | Assembler | Does |
|---|---|---|
| `[1:0]` | `PLAIN` (0), `NRZI` (1), `STUFF` (2), `MANCH` (3) | Line code (below) |
| `[2]` | `DIFF` | Differential output: on an `OUT_S` without a clock, the clock pin carries the complement of the data line (USB D+/D-, Ethernet TD+/TD-) |
| `[3]` | `CRC` | CRC feed: every data bit sent or received also goes into the CRC unit |
| `[4]` | `SE0` | SE0 ends `IN_S`: the data pin and the clock pin both low at a sample point end the transfer at once and set bit 15 of the result (USB end of packet; receive 15 bits or fewer) |
| `[5]` | `CHAIN` | Chaining: an `OUT_S` completes as soon as the unit takes it (at once when idle, or into a one-deep holding register while a transfer runs), and a held transfer starts in the clock after the previous one ends: back-to-back bytes with no gap. `IN_S` is not chained |
| `[6]` | `RESYNC` | Receive resync: every change of the data pin during an `IN_S` starts a new bit period, so the receiver follows the sender's clock (an edge in the second half of a bit ends that bit at once) |
| `[7]` | | reserved |

Line codes:
- **`PLAIN`:** the data bit is the line level.
- **`NRZI`:** a 0 toggles the line, a 1 keeps it (USB). Receive decodes the same way.
- **`STUFF`:** NRZI with bit stuffing: after six 1s a 0 is inserted when sending and dropped when receiving. With NRZI and stuffing there is an edge at least every 7 bits, which `RESYNC` uses.
- **`MANCH`:** Manchester when sending: the first half of each bit period is the inverted bit, the second half the bit (IEEE 802.3). Receive samples the plain level at mid-bit; there is no Manchester decoder.

Further rules:
- The NRZI and stuffing state (line level, count of 1s, a stuff bit still due) carries over between transfers, so a packet can be sent byte by byte. `RESTART` and a `SERMODE` that changes the line code reset it (line level 1, J).
- **SE0 send:** with `DIFF`, an `OUT_S` with no clock and the CPOL flag (assembler `SE0`) drives both lines low for its bits, then resets the line code to idle (J).
- The second pin for `DIFF` and for SE0 detection is the clock-pin field `[13:9]`; the assembler writes it as `PAIR pin` (no clock).
- There is no sampling on both clock edges; `RESYNC` is the receive clock recovery.

### More cores

Every core field is 3 bits wide, but this chip has 2 cores. A core number from 2 to 7 makes `SEND`, `RECV` and `CSTORE` `NOP`s, and `BRQ` treats it as described above.

## Assembler

```bash
python3 test/assembling/assembler.py prog.asm prog.hex
```

It accepts the v2 mnemonics wherever their meaning is unchanged, so most v2 programs port mechanically. v2 instructions whose meaning changed (for example `PAGE`, `JMPA`, `JMPB`, the 2-register `RATE`, the v2 `PINOWN`) are rejected with a hint.

- Case-insensitive; `;` starts a comment; commas are optional; `#` before an immediate is optional.
- `label:` defines a label (it may share a line with an instruction). Labels are 9-bit addresses.
- `.equ NAME, value` defines a constant; `.org addr` continues at `addr`, filling the gap with `NOP`; `.word v, ...` emits raw 32-bit words.
- Numbers: `12`, `0x0C`, `0b1100`, or a `.equ` name. `LDI` takes -32768..65535; ALU immediates -1024..1023; shift amounts 0..15.
- `DELAY N` is the total cycle count; the assembler emits N - 1 (`DELAY 0` emits nothing).
- Side-set is a suffix on any instruction: `SIDE v`, v = 0..3 (bit 0 = the base pin), written last.
- Serial flags: `MSB` | `LSB`, `CLK [pin]` (without a pin: the v2 form, pin + 1 for `OUT_S` and pin - 1 for `IN_S`), `CPOL`, `CPHA`, `PAIR pin`, `SE0`. Pins are numbers 0-23 or names `UIO0`-`UIO7`, `UO0`-`UO7`, `UI0`-`UI7`.
- `SERMODE` takes a line code and options (`SERMODE STUFF, DIFF, CHAIN`) or a number.
- Errors give the line number and the reason.

Output is a `$readmemh` file, one 32-bit word per line, loaded through the host port as described in [`info.md`](info.md).

## Writing cycle-exact code

- Count cycles from one pin change to the next: every path between two pin writes must add up to the bit period. Branches are always 2 cycles, so both sides of a branch can be balanced with `DELAY`.
- Branches carry their target, so a conditional jump is one `BR` (2 cycles, no register). In v2 it was `LDI` + `JMPA`/`JMPB` (3 cycles and a register).
- Put clocks and strobes on side-set: SPI SCK + CS, I2C SCL + SDA, USB D+ / D-, SWD SWCLK + SWDIO. That removes most separate `OUT_I`s and balancing `DELAY`s.
- `WAIT` with an immediate pattern needs no `LDI`s, and loop counters are one `DJNZ`.
- Keep tables in data memory and index them with `LOAD Rd, [table + Ri]+` (or `LOAD.W` for 16-bit entries).
- For streams with no gap between bytes, use `SERMODE ... CHAIN`: each `OUT_S` then returns at once and the next byte can be prepared while the previous one shifts out.
