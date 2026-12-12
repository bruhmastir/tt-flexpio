<!---
This file is used to generate the project datasheet.
-->

> **v3 target design, not built yet.** This datasheet describes FlexPIO v3 as specified in `docs/design-notes.md` (2026-12-07). The fallback submission is v2 (branch `dual-core`), with its own datasheet.

## How it works

FlexPIO is a small programmable I/O processor with two cores. Instead of hard-wiring one protocol, each core runs a short program that drives and samples the chip's pins with cycle-exact timing. The same chip can speak UART, SPI, I2C, PS/2, SWD, 1-Wire, WS2812 LEDs, NEC infrared, low-speed USB or a custom protocol, chosen after fabrication by loading a different program. The cores run side by side and pass bytes to each other through mailboxes.

**Each core.**
- A pipeline (fetch, instruction register with registered decode, execute) at 60 MHz: one instruction per clock. Every jump and branch takes exactly 2 clocks, taken or not, so timing never depends on data. Stalls add their own cycles.
- 32-bit instructions, its own 512-word instruction memory (an SRAM macro), 16 registers of 16 bits (`R0` reads 0).
- A 16-bit ALU: `ADD SUB AND OR XOR`, shifts and rotates by 0-15 in both directions, `NOT`, byte `SWAP`, bit reverse `BREV` (16 bits) and `BREVB` (inside each byte), parity `PAR`. `LDI` loads a 16-bit constant.
- Branches with the target in the instruction: `BR` compares two registers or a register and an immediate (`== != < >=`), `BRBIT` tests one bit, `DJNZ` counts loops. `CALL`/`RET` with a 4-deep return stack.
- **Side-set:** any instruction can also set 2 consecutive pins (for example a clock and a chip select) in the same cycle.
- `CSTORE` writes a 32-bit instruction word into its own or the other core's memory, so a program can build code, and a protocol can be swapped while the other core keeps running.
- All inputs pass through two-flop synchronisers.

**Data memory.** 1024 bytes shared by both cores, with a port each, so the cores never wait for each other. `LOAD Rd, [base + Ra]` and `STORE Rs, [base + Ra]` reach any byte, or a 16-bit word with `.W`, optionally stepping `Ra`. The host reads and writes it while both cores run, so data (a USB payload, a colour table, a received packet) moves without reloading a program.

**Pins.** The programs see three 8-bit groups (the low byte of a register): `uio[7:0]` (bidirectional, per-pin direction), `uo[6:0]` (outputs) and `ui[4:0]` (inputs). The host port uses the remaining 4 pins.
- `OUT_P` / `OUT_I` set the selected pins; `OUT_I` gives each pin its own immediate bit. A mode decides what the core's other pins do: hold, drive 0, or release (high-Z). Release gives open-drain lines for I2C.
- Every pin is **free** after reset or owned by one core. `PINOWN` claims free pins and frees the core's own; the host can set any owner. A core never changes a pin it does not own: the write is skipped and a sticky pin-fault flag is set.
- `IN_P` reads any pin. `WAIT` stalls until the pins match a pattern, optionally giving up after a number of bit periods, so a missing device cannot hang a program. `DELAY` stalls for 1 to 65536 cycles.

**Serial unit.** Shifts 1 to 16 bits per instruction in hardware, one bit every N clocks (`RATE`, 1-65536). LSB or MSB first, and an optional clock on any pin in SPI modes 0-3.

**Mailboxes.** A 2-deep queue of 16-bit messages each way between the cores. `SEND` stalls only while the queue is full, `RECV` only while it is empty, and a `SEND` at cycle t lets a waiting `RECV` finish at t + 1, so the cores stay cycle-exact with each other.

**Host port.** An SPI target on 4 fixed pins replaces the v2 loader and debug view. The host loads both memories, writes config, starts, halts and restarts each core, and reads a core's registers and PC (`PEEK`), all without taking pins from the running programs and without ever stalling a core.

The full instruction set, with every encoding and cycle count, is in `docs/isa.md` in the project repository; design decisions are in `docs/design-notes.md`. An assembler (`test/assembling/assembler.py`) turns assembly with labels into a hex file.

### Pinout

| Pin | Use |
|---|---|
| `ui[7]` | host port CS_N |
| `ui[6]` | host port SCK |
| `ui[5]` | host port SDI (host to chip) |
| `ui[4:0]` | core inputs (group 2, bits 4:0) |
| `uo[7]` | host port SDO (chip to host) while CS_N = 0; 0 while CS_N = 1 |
| `uo[6:0]` | core outputs (group 1) |
| `uio[7:0]` | core bidirectional pins (group 0) |

The chip **starts with every core halted** after reset, because the memories power up with random contents. Loading never drives any `uio` pin.

## How to test

### The host port

- SPI target, MSB first, one transaction per CS_N low. **SCK at most f_clk / 6** (10 MHz at 60 MHz); f_clk / 8 is recommended for bring-up.
- The chip samples SDI at the rising SCK edge.
- **SDO changes after each rising SCK edge**, about 45-70 ns later, and the host samples it on the next rising edge. This works with ordinary SPI mode-0 hosts, but it is not textbook mode 0, which changes data on the falling edge. The first bit is on SDO as soon as CS_N falls.
- While the host sends the command byte, the chip sends a status byte: bits 3:0 = halted cores, bit 7 = a sticky flag is set.
- Arguments are whole bytes, multi-byte values high byte first. A CS_N rise in the middle of a byte drops that byte.
- **Reads** return wait bytes: after the command and its arguments the chip sends `0x00` until the data is ready, then one `0x01` marker, then the data. Keep clocking until the marker.
- **Writes** go through a 4-byte buffer. A core always wins a shared memory port, so a write only fails if a core keeps the port busy almost every cycle; then the byte is dropped and the sticky `HOST_OVERRUN` flag is set.

| Byte | Command | Arguments | Data |
|---|---|---|---|
| `0x9F` | `ID` | | out: `'F' 'X' 3 rev` |
| `0x02` | `WRITE_IMEM` | core, address (2 bytes) | in: 4 bytes per instruction word, high byte first, address auto-increments. Allowed while the core runs |
| `0x12` | `WRITE_DMEM` | address (2 bytes) | in: bytes, auto-increment |
| `0x13` | `READ_DMEM` | address (2 bytes) | out: wait bytes, marker, bytes |
| `0x22` | `WRITE_CFG` | register | in: 1 byte |
| `0x23` | `READ_CFG` | register | out: 1 byte |
| `0x30` | `HALT` | core mask | freeze between instructions |
| `0x31` | `RUN` | core mask | continue from where it halted; after reset, start at address 0 |
| `0x32` | `RESTART` | core mask | address 0 with the return stack, queues and serial state cleared, then run |
| `0x50` | `PEEK` | core | out: PC (2), R0-R15 (32, high byte first), status (4), pins (3). `HALT` first for a consistent snapshot |

Reserved for later: `0x03` `READ_IMEM`, `0x33` `STEP`, `0x40`/`0x41` `PUSH`/`POP` (host FIFOs), `0x60` `STATUS`.

**Config registers**

| Reg | Contents | Reset |
|---|---|---|
| `0x00` | `uio` owners: bit i = core owning `uio[i]` when not free | `00` |
| `0x01` | `uio` free mask: bit i = 1, `uio[i]` is free | `FF` |
| `0x02` | `uo` owners, bits 6:0 | `00` |
| `0x03` | `uo` free mask, bits 6:0 | `7F` |
| `0x04`, `0x05` | side-set base pin of core 0, core 1 (pin number 0-23) | `00` |
| `0x06` | sticky flags, write 1 to clear: bit 3i data-memory collision, 3i + 1 pin fault, 3i + 2 write-protect fault (reserved) of core i; bit 7 `HOST_OVERRUN` | `00` |
| `0x07`-`0x17` | reserved for later features: write protection, the `DBG` view, IRQ and FIFOs, more cores, the CRC unit | |

To give a pin to a core, write its owner register first, then clear its free bit. Setting a free bit releases the pin whatever its owner.

### Loading and running a program

1. Reset. Every core is halted and every pin is free. Optionally send `ID` and check for `'F' 'X' 3`.
2. `WRITE_IMEM` core 0, address 0, then the program's 32-bit words.
3. Optionally `WRITE_DMEM` any tables or data the program reads.
4. `WRITE_CFG` the side-set base and, if the program does not claim its own pins with `PINOWN`, the pin owners.
5. `RUN` with core mask `0x01`. The program starts at address 0.
6. `PEEK` core 0 to watch its PC and registers, `READ_DMEM` to read its results, `READ_CFG 0x06` for the fault flags.

The second core is loaded the same way with core number 1. Either core can be reloaded, halted or restarted while the other runs, and the host can write either memory while its core runs (hot-swapping).

Allow a few clocks after `RUN`, `HALT` or `RESTART` for the synchronisers.

### Example programs

The v2 examples (UART TX and echo, SPI 3- and 4-wire and modes 0-3, I2C, a full-duplex UART bridge on two cores, upper-case echo, low-speed USB transmit, PS/2, SWD, WS2812, 1-Wire, DS18B20, NEC IR) are being ported to v3 (build step 6). Three new ones only v3 can do:
- USB packets from the host through data memory, with no reload;
- a protocol hot-swap with `CSTORE` while the other core keeps running;
- an I2C target.

`docs/demo.md` and `test/host/flexpio_host.py` will show how to run every example from the demo board's RP2350 in MicroPython.

### Notes and limits

- The clock is assumed to be 60 MHz. `RATE` values scale with the clock: N = f_clk / bit rate.
- `IN_S` needs N ≥ 6 (at most 10 MHz at 60 MHz), because the input path lags the pad by 2 cycles. `OUT_S` with a clock needs N ≥ 2.
- One core does one thing at a time. For full duplex, give each direction its own core.

## External hardware

A host that speaks SPI is required: the demo board's RP2350 works. For the examples:
- **UART:** a 3.3 V USB-serial adapter.
- **SPI:** any SPI device, such as an SPI flash or a sensor.
- **I2C:** any I2C device, plus pull-up resistors on SDA and SCL (for example 4.7 kΩ to 3.3 V).
- **PS/2:** a keyboard and a 5 V to 3.3 V level shifter. **SWD:** any Arm Cortex-M board. **USB:** a logic or USB analyser on D+/D-.
- **WS2812:** an LED strip. **1-Wire:** a DS18B20 or similar, with a 4.7 kΩ pull-up to 3.3 V. **NEC IR:** a 38 kHz IR receiver module and any NEC remote.
