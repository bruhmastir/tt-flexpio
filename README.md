![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg) ![](../../workflows/fpga/badge.svg)

# FlexPIO: a programmable protocol-emulator core

FlexPIO is a small programmable I/O processor for **Tiny Tapeout on IHP 130 nm CMOS5L**, built for the Jane Street [protocol-emulator ASIC challenge](https://blog.janestreet.com/protocol-emulator-asic-competition/). Instead of hard-wiring one protocol, the chip runs short programs that drive and sample its pins with cycle-exact timing, so the same silicon can speak UART, SPI, I2C, USB or a custom protocol, chosen **after fabrication** by loading a different program.

> **Status (2026-12-07): this branch is v3, specified but not built yet.** The docs describe the v3 target design ([`docs/design-notes.md`](docs/design-notes.md), "v3"); the RTL, tests and examples are still v2 until the build steps replace them. **v2 is the fallback submission** (branch `dual-core`): two cores sharing a 512 x 16 SRAM, 15 example protocols, every test passing on RTL and gate level, and GDS at 60 MHz with +4.5 ns setup slack. Checkpoint 2027-01-04: if v3 is not running UART, SPI and I2C with host data by then, v2 is submitted. These v3 docs stay off `main` and the submission link until the RTL matches them.

## Why v3

In v2, programs could use only 8 of the 24 pins, the host could not move data in or out without halting a core or reloading a program, 16-bit words had no room for an immediate branch target, and the design used about 16 % of the 8x4 area. v3 fixes all four.

## At a glance

| | |
|---|---|
| Process / size | IHP SG13CMOS5L, 8x4 Tiny Tapeout tiles |
| Cores | 2, each with its own registers, PC, return stack, serial unit and instruction memory; mailboxes between them |
| Clock | 60 MHz (`CLOCK_PERIOD` 16.7 ns) |
| Instructions | 32 bits; one per clock, every jump and branch exactly 2 clocks, taken or not |
| Instruction memory | 512 x 32 per core (one dual-port IHP SRAM macro each); writable by the host and by either core (`CSTORE`) while running |
| Data memory | 1024 bytes shared by both cores (a port each), byte and 16-bit word access, read and written by the host while the cores run |
| Registers | 16 x 16-bit per core, `R0` reads 0 |
| Pins | 20 for programs: `uio[7:0]` bidirectional, `uo[6:0]` outputs, `ui[4:0]` inputs. Each pin free or owned by one core |
| Side-set | any instruction can also set 2 pins in the same cycle |
| Serial | hardware shift of 1-16 bits, LSB or MSB first, SPI modes 0-3 on any clock pin, bit period 1-65536 clocks |
| Host port | SPI target on 4 pins: load, run, halt, restart, read registers and data memory, write config, without stalling a core |

## How it works

```
                 ui[7:5] CS_N SCK SDI ──► host port ──► uo[7] SDO
                                            │  load, run/halt, PEEK, config
             ┌──────────────────────────────┼───────────────────────────┐
             ▼                              ▼                           ▼
   ┌───────────────────┐        ┌───────────────────┐        ┌───────────────────┐
   │ instr mem 512x32  │◄─CSTORE┤ instr mem 512x32  │        │ data mem 1024 x 8 │
   │ (core 0, SRAM)    ├CSTORE─►│ (core 1, SRAM)    │        │ (shared, SRAM)    │
   └─────────┬─────────┘        └─────────┬─────────┘        └──┬─────────────┬──┘
             ▼ fetch                      ▼ fetch          port A│        port B│
   ┌───────────────────┐        ┌───────────────────┐           │             │
   │ core 0            │◄─mbox─►│ core 1            │           │             │
   │ IR + decode, ALU, │        │ IR + decode, ALU, │◄──────────┼─────────────┘
   │ 16 regs, stack,   │────────┼───────────────────┼───────────┘ LOAD/STORE
   │ serial, side-set  │        │ serial, side-set  │
   └─────────┬─────────┘        └─────────┬─────────┘
             └──────────┬─────────────────┘
                        ▼
        pin controller (owners, free pins, faults) ──► uio[7:0], uo[6:0]   ◄── ui[4:0]
```

- **Cycle-exact.** One instruction per clock. Every jump-type instruction takes exactly 2 clocks, taken or not, so timing never depends on data, and a program's timing can be counted off its listing.
- **Branches carry their target.** `BR cond, Ra, Rb|#imm, label` replaces v2's `LDI` + `JMPB` (3 cycles and a register) with one 2-cycle instruction. `DJNZ` makes a loop counter one instruction.
- **Side-set.** Clocks and strobes (SPI SCK + CS, I2C SCL + SDA, USB D+ / D-, SWD SWCLK + SWDIO) move into side-set, so most separate pin writes and balancing delays disappear.
- **Per-pin `OUT_I`.** An immediate value and mask give every selected pin its own level in one instruction.
- **Pin ownership.** Every pin is free after reset. `PINOWN` claims free pins and frees the core's own; nothing moves automatically, so a running core never loses a pin. Writes to pins a core does not own are skipped and flagged.
- **Hot-swapping.** The host or the other core writes a new routine into a part of a running core's instruction memory, then the core jumps to it.
- **Host data path.** The host writes a USB payload, a colour table or a packet straight into data memory while both cores run, and a core reads it with `LOAD`. No program is generated or reloaded per packet.
- **The host never stalls a core.** Wherever the host shares a memory port with a core, the core wins and the host waits; reads tell the host with wait bytes when the data is ready.

## Pinout

| Pin | Use |
|---|---|
| `ui[7]` | host port CS_N |
| `ui[6]` | host port SCK (at most f_clk / 6) |
| `ui[5]` | host port SDI |
| `ui[4:0]` | core inputs |
| `uo[7]` | host port SDO while CS_N = 0 |
| `uo[6:0]` | core outputs |
| `uio[7:0]` | core bidirectional pins |

The host port's commands, config registers and timing are in [`docs/info.md`](docs/info.md).

## Instruction set

The complete reference, with every encoding, cycle count and the assembler syntax, is [`docs/isa.md`](docs/isa.md). Summary (6-bit opcode in `[31:26]`, side-set in `[25:23]`):

| Group | Instructions |
|---|---|
| Pins and serial | `IN_P`, `OUT_P`, `OUT_I` (per-pin values), `PINOWN`, `IN_S`, `OUT_S`, `RATE` |
| Stalls, memory, messages | `WAIT` (register or immediate pattern, optional timeout), `DELAY` (1-65536), `LOAD`/`STORE` (byte or `.W` word), `CSTORE`, `SEND`, `RECV`, `MBOX` |
| Data and ALU | `LDI` (16-bit), `MOV`, `ADD SUB AND OR XOR SHL SHR ROL ROR NOT SWAP BREV BREVB PAR`, each with a register or an 11-bit immediate operand |
| Control | `JMP`, `CALL`, `RET`, `BR EQ/NE/LT/GE` (register or immediate), `BRBIT`, `DJNZ` |
| Reserved (deferred) | `JMPR`, `BRQ`, `PUSH`, `PULL`, `FSTAT`, `IRQ`, the serial FIFO flag, and the helpers `SERMODE`, `CRC`, `CRCRD` |

Deferred features have their encodings, config registers and RTL hook points reserved now, so adding one later fills it in without re-encoding anything. After the base runs, they come in this order: `READ_IMEM`, the `DBG` view, then two helpers: a CRC unit per core (CRC5 to CRC32) and line coding in the serial unit (NRZI, bit stuffing, Manchester, differential output, gapless chaining). Then host FIFOs and `STEP`.

## Stretch goals

The challenge names low-speed USB and 10 Mbit Ethernet as stretch goals. v3 plans for both:
- **Low-speed USB device receive:** first in firmware on the base ISA (both cores: one samples and undoes NRZI and stuffing, the other checks PID and CRC and answers), then one byte per `IN_S` with the line-coding and CRC helpers. Goal: answer a SETUP + DATA0 from a host model with ACK and a descriptor from data memory; stretch: enumerate on a real PC.
- **10BASE-T transmit:** Manchester at 6 clocks per bit, with the line-coding helper, frames from data memory and normal link pulses from the other core.
- **10BASE-T receive:** an attempt, with clock recovery in the Manchester decoder, in simulation against a model with ±100 ppm offset and jitter; hardware only if time allows.

## Assembler and examples

`test/assembling/assembler.py` turns assembly with labels and `.equ` constants into a `$readmemh` hex file. The v3 assembler (build step 1) accepts the v2 mnemonics wherever their meaning is unchanged, so the v2 examples port mostly mechanically:

UART TX and echo, SPI 3- and 4-wire and modes 0-3, I2C master, a full-duplex UART bridge and an upper-case echo on two cores, low-speed USB transmit, PS/2, SWD, WS2812, 1-Wire, DS18B20, NEC IR.

New examples only v3 can do:
- USB packets from the host through data memory, with no reload;
- a protocol hot-swap with `CSTORE` while the other core keeps running;
- an I2C target.

The larger examples (I2C 98 words, DS18B20 84, SWD 71) are expected to shrink by about a third; the write-up will report the measured numbers.

## Verification

The v2 approach carries over to v3:
- **Pins only.** Every test drives and observes the chip only through its pins, the way the real host does, so the same tests run on the RTL and on the gate-level netlist. In v3 all tests go through one SPI host driver (`test/common`), and `PEEK` replaces the v2 debug view.
- **Device models.** Tests model the device on the other end (UART receiver and sender at ±2 % baud, SPI slaves in all four modes, an I2C bus with a clock-stretching slave, a USB decoder, an SWD target, 1-Wire and DS18B20 devices, an NEC remote, a WS2812) and check what it sees.
- **Constrained-random programs** on both cores, compared with a Python model on every register, pin and cycle count; in v3 extended to 16 registers, the immediate branches, `DJNZ`, side-set, `PINOWN` and `CSTORE`.
- **A verification gate on every build step:** directed tests, a place in the random test, formal properties where the spec asks for them, and a mutation run with every survivor explained. A functional coverage report (instruction x condition x stall, every host command, every memory conflict case) comes in build step 5.
- **Formal checks** (SymbiYosys): the mailbox, the CRC unit against a reference LFSR (when it is added), the instruction memories (`CSTORE` and host writes forwarded to the fetch), the data memory (no write ever lost and every read correct, with byte merging, the write buffers, read-during-write and host cycle stealing), and the core's control flow.
- **Mutation testing.** Every test is run against deliberately broken copies of the design and must fail.
- **Memories start as X or random** in RTL and gate-level tests, so the load path after reset is really exercised.

```bash
cd test
make                 # cocotb tests (RTL)
make GATES=yes       # cocotb tests on the gate-level netlist (needs the netlist from the GDS run)
../formal/run.sh     # formal checks
```

## Hardening

The GitHub Actions `gds` workflow builds the chip on every push. v3 has GDS runs at build steps 0 (floorplan with three SRAM macros, and an early timing run of the `LOAD` path), 4 and 7.

History up to v2, all at 60 MHz, slack at the slow corner (1.08 V, 125 °C):

| Run | Utilisation | Worst setup slack | Notes |
|---|---|---|---|
| v1, flip-flop memory | 22 % | 0.56 ns | registered outputs needed for 60 MHz |
| v2, two cores, 512 x 16 SRAM, decode stage (`9497cf7`) | 12.7 % | 5.25 ns | the SRAM's 5.3 ns read delay taken off the execute path |
| v2, memory controller (`8fb4762`) | 16.2 % | 4.72 ns | passed GDS, precheck, gate-level tests |
| v2, `WAIT` timeout and `LOAD Ra+` (`2953161`) | 17.3 % | 4.47 ns | latest v2 |

Details of every run are in `docs/design-notes.md`.

## Repository layout

| Path | Contents |
|---|---|
| `src/` | RTL (still v2 on this branch until the build steps replace it), `flexpio_isa.vh` (opcodes), SRAM macro stubs |
| `test/` | pin-level testbenches, shared host tasks (`test/common/`), cocotb tests (`test.py`) |
| `test/assembling/` | assembler, its self-check, example programs |
| `formal/` | SymbiYosys checks |
| `test/host/flexpio_host.py`, `docs/demo.md` | MicroPython host for the demo board's RP2350, and how to run each demo |
| `docs/isa.md` | instruction set reference |
| `docs/design-notes.md` | design decisions, the v2 and v3 specs, hardening results, plan, and the record of AI use |
| `info.yaml`, `src/config.json` | Tiny Tapeout project and flow configuration |

## Use of AI tools

The RTL is mostly my own work. Gemini helped with concepts before the ISA rewrite. From 2026-11-29, Claude (Claude Code) has been used as a tutor and reviewer, and wrote some testbenches and small parts of the design. Each contribution is logged in the "AI-use record" in [`docs/design-notes.md`](docs/design-notes.md).
