# FlexPIO write-up (DRAFT)

> Draft written by Claude from the design notes, for the user to rewrite in their own words.
> Sections marked **[you]** need your own experience or opinion; nobody else can write them.
> Updated 2026-12-06 for v2 (two cores, shared SRAM, `LOAD`). Numbers are from the GDS run on commit `934e5be`; update them after the final run.

## 1. The idea

Most protocol chips hard-wire one protocol. FlexPIO hard-wires **timing and pins** instead, and leaves the protocol to software.
It is a small processor with two cores whose only job is to move pins at exact clock cycles. A short program decides whether the chip is a UART,
an SPI master, an I2C master, a USB transmitter, an infrared decoder, or something nobody has thought of yet, and the host can swap programs after fabrication in a few milliseconds, even reloading one core while the other keeps running.

The judging puts flexibility first, so the design question was not "how do I build a good UART" but
"what is the smallest set of instructions that makes every protocol easy?"

**[you]** Why you chose this approach, and what you considered first (the earlier Gemini-era design, the ISA rewrite).

## 2. Architecture

- **Two cores, 60 MHz**, sharing one 512 x 16 dual-port SRAM (one port per core, so neither core ever takes a cycle from the other). Each core starts in its own 256-word page.
  - 16-bit instructions, 5-bit opcode.
  - Per core: 8 x 8-bit registers, ALU (`ADD SUB AND OR XOR NOT SHR ROR SWAP`), 4-deep return stack, serial unit.
- **Cycle-exact timing:**
  - One instruction per clock. Every jump-type instruction takes exactly 2 clocks, **taken or not**, so timing never depends on data. Both sides of a branch cost the same, and a program can count its timing exactly; the example comments do.
  - `DELAY` (1-2048 cycles) and `WAIT` (stall until the pins match a pattern, optionally giving up after a number of bit periods, so a missing device can't hang a program).
  - Pipeline: the SRAM registers the fetch address, an instruction register holds the word and its decoded control flags, then execute. There is no branch prediction, because it would make timing depend on history.
- **Memory as code and data:** `STORE` writes a word (a program can patch code or log results for the host), and `LOAD` reads a byte back into a register (optionally stepping the address), so tables and payloads can live in memory. Both take 3 clocks.
- **Mailboxes:** a 2-deep queue each way between the cores. A `SEND` at cycle t lets a waiting `RECV` finish at t + 1, so two cores stay cycle-exact with each other.
- **Pin driver:** each pin has its own level, direction and owner core.
  - The mode field of `OUT_P`/`OUT_I` decides what the unselected pins do: hold, drive 0, or release.
  - "Release" is what makes open-drain buses possible without special hardware.
- **Serial unit:** the one piece of protocol-flavoured hardware. It shifts 1-8 bits in or out at a programmable rate (`RATE`, 1-65536 clocks per bit).
  - Options: LSB or MSB first, and an optional SPI mode-0 clock.
  - It exists because bit-banging every bit costs several instructions. The serial unit runs up to 30 Mbit/s for transmit and 10 Mbit/s for receive.
- **Loader and debug view:** the host loads programs through the pins and reads them back, either for all cores (bytes on `uio`) or one core alone (nibbles on `ui`) while the other runs. While a program runs, `uo_out` shows the PC, any register, the pins or a status byte of either core. This made the chip testable through its pins alone (section 4).

### Design decisions worth explaining

| Decision | Why | Cost / trade-off |
|---|---|---|
| Hardware shift, firmware framing | Start/stop bits, chip-select and ACK handling stay in software, so any framing works | A program has a few more instructions |
| Jumps always 2 cycles | Timing never depends on data or history | A not-taken branch costs a wasted cycle |
| Second core instead of full-duplex hardware | Any pair of protocols runs at once (UART RX + TX, USB line coder + packet builder) | Area; a mailbox protocol between programs |
| Memory controller never stalls | One core's timing can't depend on the other's program | Forwarding logic for read-during-write; a dropped write instead of a wait |
| `IN_S` samples mid-bit | Correct for UART and for SPI mode 0 at once | Needs N ≥ 6 for receive (sync lag) |
| I2C, 1-Wire, SWD, PS/2, USB in firmware | Open-drain plus `WAIT` covers them; saves area and timing | Slower than dedicated hardware |
| `IN_S` clocks the pin below the data pin, `OUT_S` the pin above | Gives standard 4-wire SPI (MOSI, SCK, MISO share one clock) | 3-wire SPI needs two pins tied together |
| Start halted after reset | SRAM powers up random | Host must load before running, which it would anyway |
| Registered outputs and decode | The output-pin and memory-read paths failed at 60 MHz in early runs | One cycle of latency on pins and debug view |

**[you]** A decision you changed your mind on, and why (for example flip-flop memory vs SRAM, the pipeline, or the return-stack depth).

## 3. Protocols shown

| Protocol | Program | Words | Speed | What it shows |
|---|---|---|---|---|
| UART TX | `test_program.asm` | 11 | 115200 baud | Serial unit + firmware start/stop bits, cycle-counted |
| UART echo | `uart_echo.asm` | 15 | 115200 baud | `WAIT` for the start bit, mid-bit sampling, tolerates ±2 % baud error |
| UART bridge | `uart_full_duplex_rx/tx.asm` | 11 + 11 | 115200 baud | Two cores and the mailbox: receive and transmit at once |
| SPI 4-wire | `spi_4wire.asm` | 12 | 7.5 MHz | Hardware clock side-set, MSB first, chip-select in firmware |
| SPI 3-wire | `spi_read.asm` | 16 | 7.5 MHz | Line turnaround: releasing the data pin for the reply |
| SPI modes 0-3 | `spi_modes.asm` | 54 | firmware clock | Any clock polarity and phase, full duplex |
| I2C | `i2c_rw.asm` | 98 | ~375 kHz | Open-drain via release, clock stretching via `WAIT`, ACK/NACK, subroutines |
| PS/2 | `ps2_rx.asm` | 43 | device clock | `WAIT` does all timing; parity and framing checks; results logged with `STORE` |
| SWD | `swd_read.asm` | 71 | firmware clock | Arm debug: turnarounds both ways, ACK, parity |
| Low-speed USB TX | `usb_ls_tx.asm` + `usb_ls_packet.asm` | 43 + 62 | 1.5 Mbit/s | NRZI, bit stuffing, CRC16 split over two cores; 40 cycles on every path |
| WS2812 | `ws2812.asm` | 47 | 800 kHz | 75 cycles on every bit path; colours read from a table with `LOAD` |
| 1-Wire | `onewire_rom.asm` | 75 | standard speed | Reset, presence, Read ROM; open-drain; stops when no device answers |
| DS18B20 | `ds18b20_temp.asm` | 84 | standard speed | A real sensor: conversion polled to the end, scratchpad read, CRC and °C on the host |
| Upper-case echo | `uart_full_duplex_rx.asm` + `uart_upper_tx.asm` | 11 + 18 | 115200 baud | One core receives while the other processes and answers |
| NEC IR | `nec_ir.asm` | 73 | 562.5 µs units | Pulse-width decoding with checks, repeat codes and noise ignored |

None of the protocols after SPI use protocol hardware: they are written entirely in the ISA. That is the strongest evidence for the flexibility claim.

**[you]** Which one surprised you, or was hardest to fit into the cycle budget.

## 4. Verification

### Approach
- **Pins only.** Every test drives and observes the chip only through its 24 pins, the way the real host does, with no internal signal names. So the same tests run on the RTL and on the gate-level netlist, where internal names no longer exist.
- **The host models the other device.** Tests don't check that "the shift register held the right value". They model a real receiver or sender and check what it sees:
  - a UART receiver that checks every edge to within 2 % of a bit, and a sender running 2 % fast and 2 % slow;
  - SPI slaves for all four modes that sample only on the right edge;
  - an I2C bus with pull-ups and a clock-stretching slave, checking SDA never changes while SCL is high and the fast-mode timing;
  - a USB decoder that undoes NRZI and stuffing on the 40-cycle grid and checks the CRC;
  - an SWD target that fails the test if the chip drives SWDIO during the target's turn;
  - a 1-Wire device with a real ROM code and CRC, an NEC remote, a WS2812 that measures every pulse.
- **Constrained-random programs** on both cores at once: random ALU ops, branches, calls, `LOAD`/`STORE`, shifts and pin writes, compared with a Python model on every register, every pin and the exact cycle count.
- **Formal checks** (SymbiYosys): the mailbox is proved correct for every reachable state against a reference queue; the memory wrapper (forwarding, write priority) is checked for 12 cycles from any state in both builds; the core's control flow is checked for 20 cycles against an independent model with any instruction stream and any HALT timing: every instruction runs exactly once, from the right address, with exactly the documented bubbles after jumps, `STORE` and `LOAD`, and nothing happens while halted. The formal checks run in CI.
- **The real host script** (`flexpio_host.py`, which runs on the demo board) is tested against the simulated chip through a fake board.
- **Every test was checked against broken designs (mutation testing).** A test that passes on a broken chip proves nothing. Each test was run against deliberately broken copies of the RTL or program, and had to fail:

| Test | Broken copies it caught |
|---|---|
| Serial | sampling at count 0, no done cycle, no MSB alignment, halt not freezing, busy bit missing |
| UART TX | bit order swapped, `RATE` off by one (2 % edge error), 7 data bits |
| UART RX | sampling at count 0, start-bit delay too short (only the ±2 % bytes catch these) |
| SPI | no clock during `IN_S`, sampling at count 0, `IN_S` driving the data pin, missing turnaround release |
| I2C | no clock-stretch `WAIT`, driving instead of releasing, RTL mode Z driving high |
| USB | bit period off by one, no stuffing, short EOP, wrong CRC polynomial, CRC not inverted |
| Random programs | `<` as `<=`, `>=` as `>`, `SUB` operands swapped, `OR` as `XOR` |
| Mailbox / memory formal | 3 of 3 planted bugs each |

### What verification found
- **A test that could not fail.** While halted, the decoder sees the loader's address, not the instruction at the PC. So the first "halt must not repeat side effects" test passed even with the halt gating removed. Mutation testing showed it.
- **A wrong hand-assembled word:** `9720` (XOR) where `9F20` (NOT) was intended. The assembler's self-check exposed it.
- **A bug in an example program:** the NEC decoder checked for a repeat code too early; its test caught it.
- **Design bugs found in review or by tests:**
  - side effects repeating while halted;
  - a multiple-driver bug on the pins;
  - `IN_S` results never being written to the register file;
  - the DELAY count restarting on halt.

  **[you]** List the ones you remember fixing, with what the symptom was.
- **A hang instead of a failure.** An old test once waited forever for edges on the wrong pin. All waits now have limits, so a broken design fails in seconds.

### Gate level
The cocotb tests run on the routed netlist (with the SRAM's behavioural model) in CI after every hardening run. **[fill in after the final run]** which tests, and the result.

## 5. Physical design

| | Value |
|---|---|
| Area | 8x4 tiles, 16.7 % placement utilisation |
| Memory | one IHP 512 x 16 dual-port SRAM macro |
| Standard cells | 7,913 |
| Clock | 60 MHz (16.7 ns) |
| Worst setup slack | 3.92 ns at the slow corner (1.08 V, 125 °C) |
| Worst hold slack | 0.03 ns at the fast corner, after hold repair |
| Power | 5.0 mW (typical) |
| DRC / LVS | clean / match |

The timing story is worth telling.
- The first run met timing at 50 MHz but showed that paths ending at output pins would fail at 60 MHz (TT assumes 4 ns of external delay). Registering the outputs fixed that.
- v1 kept its program in flip-flops (2,048 of its 2,293 flops). v2 moved to an SRAM macro: four times the memory for less area, but the macro's slow read output landed on the decode path.
- An instruction register with registered decode flags took the SRAM output off the execute path; slack went from **[you: before]** to about 4 ns.
- Hold margin: raising the flow's hold margin padded a path that the setup-critical next-PC path also uses, so the margin was tuned by hand (design notes, step 9-10).

**[you]** What each fix bought, in your own words.

## 6. Limits and future work
- `IN_S` is limited to 10 Mbit/s by the input synchronisers.
- USB is transmit only.
- The SRAM has no reset, so the host must load a program after power-up. This is by design.
- More cores: the pin owner, mailbox and page designs scale to 4 or 8 cores; the limit is SRAM ports.
- Not yet tried on hardware.

## 7. Use of AI tools

**[you]** Rewrite this in your own words; the log in `docs/design-notes.md` has every entry.

- **Before 2026-10-31: Gemini,** for concepts and scaffolding.
- **The ISA rewrite and core RTL:** written by me.
- **From 2026-11-29: Claude (Claude Code)** as tutor and reviewer. It:
  - explained concepts as they came up;
  - reviewed my RTL and pointed out bugs, which I fixed;
  - wrote most testbenches, the cocotb tests, the formal checks, the example programs and documentation drafts (including this one);
  - wrote some RTL, listed in the log: early small pieces, and later `LOAD` (with its auto-increment), the shift ops and the `WAIT` timeout.
- **Design decisions:** I made them, and Claude proposed options. Each contribution is dated in the AI-use log.
