![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg) ![](../../workflows/fpga/badge.svg)

# FlexPIO: a programmable protocol-emulator core

FlexPIO is a small programmable I/O processor for **Tiny Tapeout on IHP 130 nm CMOS5L**, built for the Jane Street [protocol-emulator ASIC challenge](https://blog.janestreet.com/protocol-emulator-asic-competition/). Instead of hard-wiring one protocol, the chip runs a short program that drives and samples its pins with cycle-exact timing, so the same silicon can speak UART, SPI, I2C or a custom protocol, chosen **after fabrication** by loading a different program.

> Status (2026-12-05): two cores sharing a 512-word SRAM, with mailboxes, pages and a memory controller, all done. UART, SPI (all four modes), I2C, PS/2, SWD, a full-duplex UART bridge and low-speed USB transmit each run in a pin-level cocotb test, on the RTL and on the gate-level netlist. The design hardens to GDS at 60 MHz with +4.7 ns setup slack at the slow corner (see Hardening). Next: the verification write-up and trying the demos on hardware.

## At a glance

| | |
|---|---|
| Process / size | IHP SG13CMOS5L, 8x4 Tiny Tapeout tiles |
| Cores | 2, each with its own registers, PC, return stack, serial unit; mailboxes between them |
| Clock | 60 MHz target (`CLOCK_PERIOD` 16.7 ns) |
| Instruction memory | 512 x 16-bit words (two 256-word pages), loaded through the pins |
| Registers | 8 x 8-bit, `R0` always reads 0 |
| GPIO | 8 bidirectional pins (`uio[7:0]`), per-pin direction |
| Control flow | `JMP`, conditional jumps, `CALL`/`RET` with a 4-deep return stack; every jump-type instruction takes exactly 2 cycles (fetch into an instruction register, then execute) |
| Timing | `DELAY` (1-2048 cycles), `WAIT` for a pin pattern, optionally with a timeout in periods of the `RATE` clock |
| Serial | Hardware shift in/out of 1-8 bits per instruction, LSB or MSB first, optional SPI clock, bit period 1-65536 clocks |
| Observability | Debug view on `uo_out`: PC, any register, pin state, status flags |

## How it works

```
             ui_in (HALT, STROBE, RESUME, LOAD / debug select)
                │
        ┌───────▼────────┐   write port   ┌──────────────────┐
 uio_in─►  loader        ├───────────────►│ instruction mem  │
        └───────┬────────┘                │  512 x 16        │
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
                                                 │        ┌─────────────┐
                                                 ├───────►│ serial unit │ OUT_S / IN_S / RATE
                                                 │        └──────┬──────┘
                                                 ▼               ▼ (takes over 1-2 pins during a transfer)
                              pin driver (per-pin level and direction) ──► uio_out / uio_oe
```

Every instruction takes one clock unless it stalls (`DELAY`, `WAIT`, serial transfers, or the HALT pin). All inputs from outside the chip pass through two-flop synchronisers.

**Serial unit.** `RATE` sets the bit period N. `OUT_S` shifts a register out on one pin, one bit every N clocks; `IN_S` samples one pin in the middle of each bit period and shifts the bits into a register. Flag `[0]` picks LSB first (UART) or MSB first (SPI, I2C); flag `[1]` also drives an SPI mode-0 clock (low for the first half of each bit, high for the second): `OUT_S` puts it on the pin above the data pin and `IN_S` on the pin below, so MOSI = p, SCK = p+1 and MISO = p+2 share one clock. A transfer of `count` bits takes `count x N + 2` cycles, and the core waits until it is done. While it runs, the unit drives its pins through the pin driver's override path; afterwards the pins return to their `OUT_P` / `OUT_I` state.

## Pinout

Two cores share the 512-word memory, split into two 256-word pages: core 0 starts at address 0 of page 0, core 1 at address 0 of page 1 (word 256). Addresses in the ISA stay 8 bits; `PAGE CODE, n` sends the next taken jump to page n and `PAGE DATA, n` makes `STORE` write page n, so a core can use the other page on purpose. Each pin has an owner core; a core's `OUT`s and serial unit only change the pins it owns.

| Pin | While running | When HALT rises | While halted | When HALT falls |
|---|---|---|---|---|
| `ui_in[7]` | HALT = 0 | | HALT = 1 | |
| `ui_in[6]` | ignored | **halt mode**: 0 = all cores, 1 = one core | STROBE: toggle once per byte (one-core: per nibble) | |
| `ui_in[5]` | debug view select, bit 1 | | LOAD: 1 = write, 0 = read back | |
| `ui_in[4]` | debug view select, bit 0 | | CONFIG (latched when LOAD rises): 1 = config registers | |
| `ui_in[3]` | debug core select | | one-core mode: nibble bit 3 | RESUME: 0 = restart, 1 = continue |
| `ui_in[2:0]` | register number for the register view | core number (one-core mode) | one-core mode: nibble bits 2:0 | |
| `uio[7:0]` | the 8 GPIO pins | | all-core mode: inputs (loader bytes); one-core mode: the running core keeps its pins | |
| `uo_out[7:0]` | debug view | | readback, one byte per strobe (one-core: per 2 strobes) | |

The cores start halted after reset, because the instruction memory powers up with random contents. They stay halted until the HALT pin has been raised and released once, normally after loading a program. Only core 0 is enabled after reset; the host enables core 1 through config register `0x00`.

Pins owned by a halted (or disabled) core are released (high-Z); the other core's pins keep working.

### Loading a program

1. Halt mode on `ui_in[6]` (0 = all cores), then HALT = 1, then LOAD = 1 (CONFIG = 0).
2. Toggle STROBE once per byte on `uio_in`: first the **start address**, then each instruction as two bytes, `[15:8]` then `[7:0]`. The address increments after each word.
3. LOAD = 0: the read pointer returns to the start address; each STROBE toggle steps `uo_out` to the next byte, so the host can compare what it wrote.
4. Set RESUME, then HALT = 0.

**Reloading one core while the other runs:** `ui_in[6]` = 1 and the core number on `ui_in[2:0]` before HALT rises. Only that core halts. Send every byte as two nibbles on `ui_in[3:0]`, high nibble first, one STROBE toggle each; `uio` is not used, so the running core keeps its pins. Readback steps one byte per two toggles.

**Config registers** (all-core halt, CONFIG = 1 when LOAD rises, same protocol: the address byte is the register, the value is the low byte of the word): `0x00` enabled cores (reset `01`), `0x01` pin owners (bit i = owner of pin i, reset `00`), `0x02` page write masks (bit 2i + p: core i may `STORE` into page p, reset `0F`), `0x03` write priority (1: core 1 wins a same-address double write, reset `00`), `0x04` sticky memory flags (bit 2i protection fault, 2i + 1 collision of core i; write 1 to clear).

### Debug view (`ui_in[5:4]` while running, core `ui_in[3]`)

| View | `uo_out` |
|---|---|
| `00` | the PC of the instruction being executed (8 bits) |
| `01` | register `R[ui_in[2:0]]` |
| `10` | `uio` pins as the core sees them |
| `11` | status, page `ui_in[2:0]`: page 0 = `{DELAY stall, WAIT stall, serial busy, stack depth[2:0], RECV stall, SEND stall}`; page 1 = `{protection fault, collision, code page, data page, messages in[1:0], messages out[1:0]}` |

## Instruction set

The complete reference, with every encoding, cycle count and the assembler syntax, is [`docs/isa.md`](docs/isa.md). Summary: 16-bit instructions, opcode in `[15:11]`. Register fields: `[10:8]` destination / address register, `[7:5]` reg1, `[4:2]` reg2. Unassigned opcodes are NOPs.

| Group | Instruction | Opcode | Does |
|---|---|---|---|
| Pin I/O | `IN_P` | `00001` | Dest = pins AND mask reg |
| | `IN_S` | `00011` | Shift in `count` bits from one pin at the serial rate |
| | `OUT_S` | `00100` | Shift out `count` bits of a register on one pin |
| | `OUT_P` | `00101` | Masked pins = data reg; flag `[10:9]` sets the other pins |
| | `PINOWN` | `00110` | Pins in mask reg get owner = reg2 (core number); a core's `OUT`s and serial unit only change pins it owns |
| | `OUT_I` | `00111` | Masked pins = immediate bit `[8]`; flag `[10:9]` sets the other pins |
| Stalls | `WAIT` | `01000` | Stall until (pins AND mask) == (pattern AND mask) |
| | `DELAY` | `01001` | Stall for K extra cycles, K = `[10:0]` |
| | `PAGE` | `01011` | `[10]` = 0: the next taken jump or `CALL` goes to page `[0]`; 1: `STORE` writes and `LOAD` reads page `[0]`. `RET` returns to the caller's page |
| Mailbox | `SEND` | `01110` | Queue reg1 to core n (`[10:8]`); stalls only while that queue (2 deep) is full |
| | `RECV` | `01111` | Dest = oldest message from core n (`[7:5]`); stalls only while there is none |
| | `MBOX` | `01010` | Dest = bitmap: `IN` bit k = message from core k waiting, `OUT` bit k = queue to core k full; never stalls |
| Peripheral | `RATE` | `01100` | Serial bit period N = `{reg1, reg2}` clocks (0 = 65536) |
| Memory | `STORE` | `01101` | Instruction memory `[addr reg]` = `{reg1, reg2}`; 3 cycles, and a STORE into the next word runs the new word |
| | `LOAD` | `00010` | Dest = low or high byte (`[0]`) of memory word `[reg1]`; 3 cycles (tables and data in memory) |
| Data | `LDI` | `10000` | Dest = 8-bit immediate |
| | `MOV` | `10001` | Dest = reg1 |
| ALU | `XOR` `ADD` `SUB` `AND` `OR` | `10010`, `10100`-`10111` | Dest = reg1 op reg2 (8-bit, wrapping) |
| | `NOT` `SHR` `ROR` `SWAP` | `10011` | Dest = op reg1, `[1:0]` picks: invert, shift right, rotate right, swap nibbles |
| Control | `CALL` | `11000` | Push PC + 1, jump to `[7:0]` |
| | `RET` | `11001` | Pop and jump (empty stack returns to 0) |
| | `JMP` | `11010` | Jump to `[7:0]` |
| | `JMPA` | `11100` | Test reg1: == 0, != 0, bit n set, bit n clear; target from a register |
| | `JMPB` | `11101` | Compare reg1, reg2: ==, !=, <, >= (unsigned); target from a register |

Unselected-pin flag for `OUT_P` / `OUT_I`: `00` hold, `01` reserved, `10` drive 0, `11` release (high-Z, for open-drain buses like I2C). `IN_S` / `OUT_S`: register `[10:8]`, pin `[7:5]`, bit count `[4:2]` (`000` = 8), flags `[1:0]` = {SPI clock, MSB first}. The full layout, with every field, is in [`docs/design-notes.md`](docs/design-notes.md).

## Assembler

`test/assembling/assembler.py` turns assembly into a `$readmemh` hex file, with labels, `.equ` constants and readable condition names:

```bash
python3 test/assembling/assembler.py prog.asm prog.hex
```

Example: UART transmit at 115200 baud (8N1, 60 MHz), sending `'H'` forever on pin 0 ([`test/assembling/test_program.asm`](test/assembling/test_program.asm)):

```asm
.equ TX, 0
        LDI   R6, 0x02          ; N = 0x0209 = 521 clocks per bit
        LDI   R7, 0x09
        RATE  R6, R7
        OUT_I 1, 0x01           ; TX idles high
        LDI   R1, 0x48          ; 'H'
loop:   OUT_I 0, 0x01           ; start bit
        DELAY 519
        OUT_S R1, TX, 8         ; 8 data bits, LSB first
        OUT_I 1, 0x01           ; stop bit
        DELAY 519
        JMP   loop
```

More examples, each run by a cocotb test:

| Program | Protocol | Pins |
|---|---|---|
| [`uart_echo.asm`](test/assembling/uart_echo.asm) | UART RX + TX echo, 115200 8N1 | 0 TX, 1 RX |
| [`spi_4wire.asm`](test/assembling/spi_4wire.asm) | SPI mode 0 master, 7.5 MHz: command, then 2 reply bytes | 0 MOSI, 1 SCK, 2 MISO, 3 CS |
| [`spi_read.asm`](test/assembling/spi_read.asm) | 3-wire SPI (one SIO line wired to pins 0 and 2) | 0 SIO out, 1 SCK, 2 SIO in, 3 CS |
| [`i2c_rw.asm`](test/assembling/i2c_rw.asm) | I2C master in firmware, about 375 kHz, open-drain, clock stretching | 0 SDA, 1 SCL |
| [`uart_full_duplex_rx.asm`](test/assembling/uart_full_duplex_rx.asm) + [`_tx.asm`](test/assembling/uart_full_duplex_tx.asm) | full-duplex UART bridge: core 0 receives and hands each byte to core 1 through the mailbox; core 1 transmits | 1 RX, 4 TX |
| [`usb_ls_tx.asm`](test/assembling/usb_ls_tx.asm) + [`usb_ls_packet.asm`](test/assembling/usb_ls_packet.asm) | low-speed USB transmit, 1.5 Mbit/s (40 clocks per bit): core 1 builds a data packet and computes its CRC16 in firmware; core 0 does NRZI, bit stuffing and end of packet, then waits for the next one. [`usb_packet.py`](test/assembling/usb_packet.py) writes core 1's program for any PID and payload; the host reloads only core 1 per packet | 0 D+, 1 D- |
| [`spi_modes.asm`](test/assembling/spi_modes.asm) | SPI master in firmware, any mode 0-3 (two `.equ` lines), full duplex | 0 MOSI, 1 SCK, 2 MISO, 3 CS |
| [`ps2_rx.asm`](test/assembling/ps2_rx.asm) | PS/2 host receiving from a keyboard: checks start, odd parity and stop bits, stores `{errors, byte}` per frame in memory with `STORE` | 0 DATA, 1 CLK (released) |
| [`swd_read.asm`](test/assembling/swd_read.asm) | SWD host: line reset, request, turnaround, ACK, reads the 32-bit DPIDR with its parity | 0 SWDIO, 1 SWCLK |

I2C needs no I2C hardware: `OUT_P R0, Rlow, Z` pulls the pins in `Rlow` low and releases the rest, which gives open-drain lines, and `WAIT` on SCL handles clock stretching.

`DELAY N` in assembly means N cycles in total; the assembler emits the hardware's "N - 1 extra cycles" encoding. `test/assembling/test_assembler.py` checks that the assembler reproduces every hand-assembled test program word for word.

## Verification

Each test loads its program, drives the chip and checks results **only through the pins**, the same way a real host would, so the same tests can run on the gate-level netlist.

| Test | Checks |
|---|---|
| `test/stall` | `DELAY` timing (K = 0, back-to-back delays, halt in the middle of a count) |
| `test/pins` | `OUT_I` / `OUT_P` with every flag mode, pin release on HALT, no repeated side effects while halted |
| `test/loader` | load, readback, non-zero start address, RESUME continue vs restart (24 checks) |
| `test/debug` | every ALU result through the register view, PC, stack depth inside nested `CALL`s, pin view (29 checks) |
| `test/serial` | `OUT_S` / `IN_S` LSB and MSB first, 5- and 8-bit transfers, SPI clock, `RATE` N = 0 (65536 clocks) with a halt mid-bit (35 checks) |
| `test/test.py` (cocotb, 51 tests) | the loader, debug, halt and serial checks above, the pipeline (every jump-type instruction costs exactly 2 cycles, taken or not; halting in a bubble never repeats an instruction), the full 256-word memory (load and readback, jumps and calls above 127, PC wrap), `STORE` (code built in empty memory and called, first and last address, 3-cycle cost, a store into the next word, never writing while halted), pin owners (`PINOWN`: a core's `OUT_P`, `ZERO` mode and serial unit leave pins it gave away untouched; handing back restores control), start-up (after reset the cores stay held until the first HALT pulse), config registers (enabled-cores mask, host-set pin owners, write and readback), two cores (both cycle-exact at once, halting one leaves the other untouched and releases only its pins, debug core select, `PINOWN` between running cores, reloading either core by nibbles while the other runs), mailboxes (queue order, a message of 0, `SEND`/`RECV` stalls and their status bits, `MBOX` bitmaps, invalid core numbers as NOPs, a waiting `RECV` completing exactly 1 cycle after the `SEND`, restart clearing and resume keeping the queues, a full-duplex UART bridge: core 0 receives and hands each byte to core 1, which transmits, with bytes arriving back to back at ±2 %), pages (`PAGE CODE` only moves the next taken jump, `CALL`/`RET` across pages both ways, `STORE` into the other page, wrap inside a page, loading and reading back either page, halt and resume at every point of a page-crossing loop, restart into each core's own page), the memory controller (a `STORE` outside the core's page write mask dropped with a sticky fault bit, a same-cycle double write won by the configured core with collision bits, clearing the flags), a mailbox deadlock recovered by halting and reloading one core, low-speed USB transmit (the host decodes NRZI and bit stuffing itself, checks every edge is on the 40-cycle grid, the stuffed bits, the end of packet, and the CRC16 against a reference CRC-16/USB), USB packets chosen by the host (an empty packet, eight 0xFF bytes, a random payload, each loaded into core 1 alone while core 0 keeps running), SPI in all four modes against a strict slave model, PS/2 frames with parity and stop errors, an SWD read with good and bad parity, `LOAD` (3-cycle cost, both bytes, read after `STORE`, the other page, `LOAD Ra+` stepping the address exactly once even when halted in any cycle), `WAIT` with a timeout (exact timeout length, periods left after an early match, a zero count), WS2812 LEDs (every bit exactly 75 cycles, pulses 24 or 48), 1-Wire Read ROM against a device model (wired-AND bus, presence pulse, slot timing) and with no device on the bus, a DS18B20 model (Convert T polled to the end, scratchpad and CRC, the host's °C decoding), a full-duplex upper-case UART echo on two cores, NEC infrared frames with a repeat code, noise and a corrupted command, and the demo-board host script itself (`host/flexpio_host.py` driving the simulated chip through a fake board: load with readback, config, the UART bridge and USB demos, reloading one core by nibbles, `check_all` with its built-in self-test, reading results while one core is halted), plus one test per example program. **Constrained-random programs:** `test_random_programs` runs a random program on each core at the same time (every ALU and shift op, `LDI`, `MOV`, `DELAY`, `LOAD` from a table, `STORE` then `LOAD` back, `OUT_P` with random masks, including the other core's pins, and modes, taken and not-taken `JMPA`/`JMPB` with random registers and conditions, `JMP`, `CALL`/`RET`) and on a Python model of the core, and compares every register, every pin and the exact cycle count of both cores; `RAND_SEED` and `RAND_PROGS` pick the seed and the number of program pairs. Off-by-one compare, ALU, shift and `LOAD` bugs planted in the RTL are all caught. The host models the other device: a UART receiver checking every edge to within 2 % of a bit; a UART sender at ±2 % baud error; SPI slaves (4-wire and 3-wire); an I2C bus with pull-ups and a slave that stretches the clock, checking ACK/NACK, START/STOP, open-drain, and fast-mode SCL timing. Tiny Tapeout's CI runs them on the RTL and on the gate-level netlist |

| `formal/` (SymbiYosys) | **mailbox:** proved for every reachable state (k-induction) against a reference FIFO: counts never exceed 2, stalls exactly when full or empty, no byte lost, duplicated or reordered, restart empties the queues, invalid core numbers never stall or write. **Memory (`imem.v`), both builds:** bounded check (12 cycles from any state) that each port's output always shows the current contents of the word it last read, including writes that land later, the other port writing it in the same cycle (forwarding past an SRAM model that returns garbage then), and same-word double writes won by the configured port, with `collide` set exactly then. **Core (`pio_core.v`), each start page:** bounded check (20 cycles, any instruction stream, any pins, mailbox replies and HALT timing) against an independent model of the PC, the pending code page and the return stack: every instruction that finishes is the one the model expects, its word came from that address, a jump-type instruction is followed by exactly 1 bubble and `STORE`/`LOAD` by exactly 2, nothing else by any, and no side effect happens while halted or twice. HALT/resume therefore never skips or repeats an instruction. The register file and the serial unit are replaced by stubs that allow any value and any serial stall length |

Each test and formal check was also run against deliberately broken copies of the design to confirm that it fails when it should.

```bash
cd test
./run.sh loader      # Icarus testbenches: pins, stall, loader, debug, serial, imem2p, pindrv
make                 # cocotb tests (RTL)
make GATES=yes       # cocotb tests on the gate-level netlist (needs the netlist from the GDS run)
../formal/run.sh     # formal checks (needs sby, yosys, yosys-abc, yosys-smtbmc and z3, e.g. from the OSS CAD Suite; CI runs them too)
```

Needs Icarus Verilog (`iverilog`, `vvp`), plus cocotb for `make` (`pip install -r test/requirements.txt`). Waveforms are written to `test/<name>/tb_<name>.vcd` and `test/tb.fst` (open them with GTKWave or Surfer).

## Hardening

The GitHub Actions `gds` workflow builds the chip on every push.

| Run | Clock | Utilisation | Worst setup slack (slow corner) | Result |
|---|---|---|---|---|
| 1, before the serial unit | 20 ns (50 MHz) | 21 % | 1.18 ns | passed; showed the output-pin paths would fail at 60 MHz, so `uo_out` was registered |
| 2, with the serial unit | 16.7 ns (60 MHz) | 22 % | 0.56 ns | passed: DRC 0, LVS match, 0 setup/hold violations, 16.4 mW |
| 3, two cores, 256x16 SRAM macro, forwarding fix | 16.7 ns | — | 5.25 ns | passed with precheck |
| 4, mailboxes (`b92040f`) | 16.7 ns | 13.3 % | 5.23 ns | passed, 4.7 mW |
| 5, 512x16 macro and pages (`7621ca6`) | 16.7 ns | 16.1 % | 5.19 ns | passed, LVS and KLayout DRC clean, 5.0 mW |
| 6, memory controller (`8fb4762`) | 16.7 ns | 16.2 % | **4.72 ns** | passed: GDS, precheck, gate-level tests, viewer; hold +0.054 ns, 5.2 mW |

Slack is measured at the slow corner (1.08 V, 125 °C). The jump from 0.56 ns came from replacing the flop memory with an SRAM macro and moving the memory write decode out of the critical path (details in `docs/design-notes.md`). Every RTL change is re-checked with a GDS run.

## Repository layout

| Path | Contents |
|---|---|
| `src/` | RTL: `project.v` (top level: cores, loader, config, debug view), `pio_core.v` (one core), `program_counter.v`, `instruction_decoder.v`, `register_file.v`, `alu.v`, `jump_unit.v`, `stall_unit.v`, `serial_unit.v`, `pin_driver.v`, `imem.v` (2-port memory: SRAM macro or flops, write priority), `mailbox.v`, `config_regs.v`, `loader.v`, `flexpio_isa.vh` (opcodes), the SRAM macro stub |
| `test/` | pin-level testbenches, shared host tasks (`test/common/`), `run.sh`, cocotb tests (`test.py`) |
| `test/assembling/` | assembler, its self-check, example programs (UART, SPI, I2C, UART bridge, USB, PS/2, SWD, WS2812, 1-Wire, NEC IR), `usb_packet.py` |
| `formal/` | SymbiYosys checks of the mailbox, the memory (with a formal model of the SRAM macro) and the core's control flow |
| `test/host/flexpio_host.py`, `docs/demo.md` | MicroPython host for the demo board's RP2350, and how to run each demo |
| `docs/isa.md` | instruction set reference |
| `docs/design-notes.md` | design decisions, specs, hardening results, plan, and the record of AI use |
| `info.yaml`, `src/config.json` | Tiny Tapeout project and flow configuration |

## Use of AI tools

The RTL is mostly my own work. Gemini helped with concepts before the ISA rewrite. From 2026-11-29, Claude (Claude Code) has been used as a tutor and reviewer, and wrote some testbenches and small parts of the design. Each contribution is logged in the "AI-use record" in [`docs/design-notes.md`](docs/design-notes.md).
