![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg) ![](../../workflows/fpga/badge.svg)

# FlexPIO: a programmable protocol-emulator core

FlexPIO is a small programmable I/O processor for **Tiny Tapeout on IHP 130 nm CMOS5L**, built for the Jane Street [protocol-emulator ASIC challenge](https://blog.janestreet.com/protocol-emulator-asic-competition/). Instead of hard-wiring one protocol, the chip runs a short program that drives and samples its pins with cycle-exact timing, so the same silicon can speak UART, SPI, I2C or a custom protocol, chosen **after fabrication** by loading a different program.

> Status (2026-12-02): the core, the program loader and the debug view are done and verified in simulation, and the design hardens to GDS. The serial unit (`OUT_S` / `IN_S` / `RATE`) is being written. Protocol programs, the assembler update and the cocotb / gate-level tests come next.

## At a glance

| | |
|---|---|
| Process / size | IHP SG13CMOS5L, 8x4 Tiny Tapeout tiles |
| Clock | 60 MHz target (`CLOCK_PERIOD` 16.7 ns) |
| Instruction memory | 128 x 16-bit words, loaded through the pins |
| Registers | 8 x 8-bit, `R0` always reads 0 |
| GPIO | 8 bidirectional pins (`uio[7:0]`), per-pin direction |
| Control flow | `JMP`, conditional jumps, `CALL`/`RET` with a 4-deep return stack |
| Timing | `DELAY` (1-2048 cycles), `WAIT` for a pin pattern, programmable serial bit rate |
| Observability | Debug view on `uo_out`: PC, any register, pin state, status flags |

## How it works

```
             ui_in (HALT, STROBE, RESUME, LOAD / debug select)
                │
        ┌───────▼────────┐   write port   ┌──────────────────┐
 uio_in─►  loader        ├───────────────►│ instruction mem  │
        └───────┬────────┘                │  128 x 16        │
                │ readback                └────────┬─────────┘
                ▼                                  │ instr
 uo_out ◄── debug view / readback         ┌────────▼─────────┐
                                          │ decoder          │
        ┌──────────────┐                  └─┬──────┬──────┬──┘
        │ PC + return  │◄── jump unit ◄─────┘      │      │
        │ stack (4)    │                     ┌─────▼──┐ ┌─▼───────────┐
        └──────────────┘                     │ regs + │ │ stall unit  │
                                             │ ALU    │ │ DELAY, WAIT │
                                             └───┬────┘ └─────────────┘
                                                 ▼
                              pin driver (per-pin level and direction) ──► uio_out / uio_oe
```

Every instruction takes one clock unless it stalls (`DELAY`, `WAIT`, serial transfers, or the HALT pin). All inputs from outside the chip pass through two-flop synchronisers.

## Pinout

| Pin | While running | While halted |
|---|---|---|
| `ui_in[7]` | HALT = 0 | HALT = 1 |
| `ui_in[6]` | ignored | STROBE: toggle once per byte |
| `ui_in[5]` | RESUME: sampled when HALT falls (0 = start at address 0, 1 = continue) | |
| `ui_in[4]` | debug view select, bit 1 | LOAD: 1 = write, 0 = read back |
| `ui_in[3]` | debug view select, bit 0 | unused |
| `ui_in[2:0]` | register number for the register view | unused |
| `uio[7:0]` | the core's 8 GPIO pins | inputs: address byte, then program bytes |
| `uo_out[7:0]` | debug view | readback, one byte per strobe |

The core starts halted after reset, because the instruction memory powers up with random contents. It stays halted until the HALT pin has been raised and released once, normally after loading a program.

### Loading a program

1. HALT = 1, then LOAD = 1.
2. Toggle STROBE once per byte on `uio_in`: first the **start address**, then each instruction as two bytes, `[15:8]` then `[7:0]`. The address increments after each word.
3. LOAD = 0: the read pointer returns to the start address; each STROBE toggle steps `uo_out` to the next byte, so the host can compare what it wrote.
4. Set RESUME, then HALT = 0.

### Debug view (`ui_in[4:3]` while running)

| View | `uo_out` |
|---|---|
| `00` | `{stalled, PC[6:0]}` |
| `01` | register `R[ui_in[2:0]]` |
| `10` | `uio` pins as the core sees them |
| `11` | `{DELAY stall, WAIT stall, serial busy, stack depth[2:0], 0, 0}` |

## Instruction set

16-bit instructions, opcode in `[15:11]`. Register fields: `[10:8]` destination / address register, `[7:5]` reg1, `[4:2]` reg2. Unassigned opcodes are NOPs.

| Group | Instruction | Opcode | Does |
|---|---|---|---|
| Pin I/O | `IN_P` | `00001` | Dest = pins AND mask reg |
| | `IN_S` | `00011` | Shift in `count` bits from one pin at the serial rate |
| | `OUT_S` | `00100` | Shift out `count` bits of a register on one pin |
| | `OUT_P` | `00101` | Masked pins = data reg; flag `[10:9]` sets the other pins |
| | `OUT_I` | `00111` | Masked pins = immediate bit `[8]`; flag `[10:9]` sets the other pins |
| Stalls | `WAIT` | `01000` | Stall until (pins AND mask) == (pattern AND mask) |
| | `DELAY` | `01001` | Stall for K extra cycles, K = `[10:0]` |
| Peripheral | `RATE` | `01100` | Serial bit period N = `{reg1, reg2}` clocks (0 = 65536) |
| Data | `LDI` | `10000` | Dest = 8-bit immediate |
| | `MOV` | `10001` | Dest = reg1 |
| ALU | `XOR` `NOT` `ADD` `SUB` `AND` `OR` | `10010`-`10111` | Dest = reg1 op reg2 (8-bit, wrapping) |
| Control | `CALL` | `11000` | Push PC + 1, jump to `[7:0]` |
| | `RET` | `11001` | Pop and jump (empty stack returns to 0) |
| | `JMP` | `11010` | Jump to `[7:0]` |
| | `JMPA` | `11100` | Test reg1: == 0, != 0, bit n set, bit n clear; target from a register |
| | `JMPB` | `11101` | Compare reg1, reg2: ==, !=, <, >= (unsigned); target from a register |

Unselected-pin flag for `OUT_P` / `OUT_I`: `00` hold, `01` reserved, `10` drive 0, `11` release (high-Z, for open-drain buses like I2C). The full layout, with every field, is in [`docs/design-notes.md`](docs/design-notes.md).

## Verification

Each test loads its program, drives the chip and checks results **only through the pins**, the same way a real host would, so the same tests can run on the gate-level netlist.

| Test | Checks |
|---|---|
| `test/stall` | `DELAY` timing (K = 0, back-to-back delays, halt in the middle of a count) |
| `test/pins` | `OUT_I` / `OUT_P` with every flag mode, pin release on HALT, no repeated side effects while halted |
| `test/loader` | load, readback, non-zero start address, RESUME continue vs restart (24 checks) |
| `test/debug` | every ALU result through the register view, PC, stack depth inside nested `CALL`s, pin view (29 checks) |

Each test was also run against deliberately broken copies of the design to confirm that it fails when it should.

```bash
cd test
./run.sh loader      # or: pins, stall, debug
```

Needs Icarus Verilog (`iverilog`, `vvp`). Waveforms are written to `test/<name>/tb_<name>.vcd` (open them with GTKWave or Surfer). The older cocotb test (`make` in `test/`) predates the current ISA and is being replaced.

## Hardening

The GitHub Actions `gds` workflow builds the chip on every push. First run (2026-12-02, 50 MHz constraints): **21 % utilisation** of the 8x4 area (about 15.8K cells, 2,230 flip-flops, 2,048 of them the instruction memory), no setup or hold violations, about 12 mW. The output pins were then registered to meet 60 MHz.

## Repository layout

| Path | Contents |
|---|---|
| `src/` | RTL: `project.v` (top level), `program_counter.v`, `instruction_memory.v`, `instruction_decoder.v`, `register_file.v`, `alu.v`, `jump_unit.v`, `pin_driver.v`, `loader.v`, `stall_unit.v`, `flexpio_isa.vh` (opcodes) |
| `test/` | pin-level testbenches, shared host tasks (`test/common/`), `run.sh` |
| `docs/design-notes.md` | design decisions, specs, hardening results, plan, and the record of AI use |
| `info.yaml`, `src/config.json` | Tiny Tapeout project and flow configuration |

## Use of AI tools

The RTL is mostly my own work. Gemini helped with concepts before the ISA rewrite. From 2026-11-29, Claude (Claude Code) has been used as a tutor and reviewer, and wrote some testbenches and small parts of the design. Each contribution is logged in the "AI-use record" in [`docs/design-notes.md`](docs/design-notes.md).
