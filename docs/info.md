<!---
This file is used to generate the project datasheet.
-->

> **Status:** this datasheet describes FlexPIO v3 as built: the RTL in `src/`, verified by the cocotb tests in `test/test.py`.

## How it works

FlexPIO is a small programmable I/O processor with two cores. Instead of hard-wiring one protocol, each core runs a short program that drives and samples the chip's pins with cycle-exact timing. The same chip can speak UART, SPI, I2C, PS/2, SWD, 1-Wire, WS2812 LEDs, NEC infrared, low-speed USB or a custom protocol, chosen after fabrication by loading a different program. The cores run side by side and pass bytes to each other through mailboxes.

**Each core.**
- A pipeline (fetch, instruction register with registered decode, execute) at 60 MHz: one instruction per clock. Every jump and branch takes exactly 2 clocks, taken or not, so timing never depends on data. Stalls add their own cycles.
- 32-bit instructions, its own 512-word instruction memory (an SRAM macro), 16 registers of 16 bits (`R0` reads 0).
- A 16-bit ALU: `ADD SUB AND OR XOR`, shifts and rotates by 0-15 in both directions, `NOT`, byte `SWAP`, bit reverse `BREV` (16 bits) and `BREVB` (inside each byte), parity `PAR`. `LDI` loads a 16-bit constant.
- Branches with the target in the instruction: `BR` compares two registers or a register and an immediate (`== != < >=`), `BRBIT` tests one bit, `DJNZ` counts loops, `BRQ` tests a queue (host data waiting, room to the host, a mailbox message waiting, room in a mailbox). `JMPR` jumps to a base plus a register (jump tables). `CALL`/`RET` with a 4-deep return stack.
- **Side-set:** any instruction can also set 2 consecutive pins (for example a clock and a chip select) in the same cycle.
- `CSTORE` writes a 32-bit instruction word into its own or the other core's memory, so a program can build code, and a protocol can be swapped while the other core keeps running.
- **CRC unit:** a 32-bit LFSR per core. `CRC Rs, n` shifts 1-16 bits in (MSB or LSB first), one bit per clock in the background; `CRCRD` reads 16 bits of it and can reset it; `CRCCFG` sets the core's own polynomial and start value (reset: CRC-16/ARC). It covers CRC-5 and CRC-16 (USB), CRC-8 (1-Wire), CRC-16/CCITT and CRC-32.
- All inputs pass through two-flop synchronisers.

**Data memory.** 2048 bytes (one 1024 x 16 SRAM macro) shared by both cores, with a port each, so the cores never wait for each other. `LOAD Rd, [base + Ra]` and `STORE Rs, [base + Ra]` reach any byte, or a 16-bit word with `.W`, optionally stepping `Ra`. The host reads and writes it while both cores run, so data (a USB payload, a colour table, a received packet) moves without reloading a program. Write protection works per core on 512-byte quarters: a `STORE` into a quarter its core may not write is dropped and sets that core's write-protect fault flag. The host is never write-protected.

**Pins.** The programs see three 8-bit groups (the low byte of a register): `uio[7:0]` (bidirectional, per-pin direction), `uo[6:0]` (outputs) and `ui[4:0]` (inputs). The host port uses the remaining 4 pins.
- `OUT_P` / `OUT_I` set the selected pins; `OUT_I` gives each pin its own immediate bit. A mode decides what the core's other pins do: hold, drive 0, or release (high-Z). Release gives open-drain lines for I2C.
- Every pin is **free** after reset or owned by one core. `PINOWN` claims free pins and frees the core's own; the host can set any owner. A core never changes a pin it does not own: the write is skipped and a sticky pin-fault flag is set.
- `IN_P` reads any pin. `WAIT` stalls until the pins match a pattern, optionally giving up after a number of bit periods, so a missing device cannot hang a program. `DELAY` stalls for 1 to 65536 cycles.

**Serial unit.** Shifts 1 to 16 bits per instruction in hardware, one bit every N clocks (`RATE`, 1-65536). LSB or MSB first, and an optional clock on any pin in SPI modes 0-3. `SERMODE` adds line coding: NRZI, NRZI with bit stuffing and unstuffing (USB), Manchester transmit; a differential output on the clock pin (USB D+/D-) with SE0; SE0 detection that ends a receive (USB end of packet); every data bit fed into the CRC unit; chaining, so back-to-back `OUT_S` transfers run with no gap; and receive resynchronisation on every data edge.

**Mailboxes.** A 2-deep queue of 16-bit messages each way between the cores. `SEND` stalls only while the queue is full, `RECV` only while it is empty, and a `SEND` at cycle t lets a waiting `RECV` finish at t + 1, so the cores stay cycle-exact with each other.

**Host FIFOs.** Each core has an 8-byte FIFO from the host and an 8-byte FIFO to the host. `PULL` stalls while its FIFO is empty, `PUSH` while its FIFO is full, `FSTAT` reads the fill level without stalling, and `IRQ` raises a flag for the host. `RESTART` empties the core's FIFOs.

**Host port.** An SPI target on 4 fixed pins replaces the v2 loader and debug view. The host loads and reads back both instruction memories, reads and writes the data memory, writes config, starts, halts, restarts and single-steps each core, reads a core's registers and PC (`PEEK`), and exchanges bytes with the cores through the host FIFOs, all without taking pins from the running programs and without ever stalling a core. An optional interrupt output and a live debug view on `uo[6:0]` are set by config registers.

The full instruction set, with every encoding and cycle count, is in `docs/isa.md` in the project repository; design decisions are in `docs/design-notes.md`. An assembler (`test/assembling/assembler.py`) turns assembly with labels into a hex file.

### Pinout

| Pin | Use |
|---|---|
| `ui[7]` | host port CS_N |
| `ui[6]` | host port SCK |
| `ui[5]` | host port SDI (host to chip) |
| `ui[4:0]` | core inputs (group 2, bits 4:0) |
| `uo[7]` | host port SDO (chip to host) while CS_N = 0; the IRQ output (config `0x09`) while CS_N = 1 |
| `uo[6:0]` | core outputs (group 1), or the `DBG` view when config `0x08` turns it on |
| `uio[7:0]` | core bidirectional pins (group 0) |

The chip **starts with every core halted** after reset, because the memories power up with random contents. Loading never drives any `uio` pin.

## How to test

### The host port

- SPI target, MSB first, one transaction per CS_N low. **SCK at most f_clk / 6** (10 MHz at 60 MHz); f_clk / 8 is recommended for bring-up.
- The chip samples SDI at the rising SCK edge.
- **SDO changes after each rising SCK edge**, about 45-70 ns later, and the host samples it on the next rising edge. This works with ordinary SPI mode-0 hosts, but it is not textbook mode 0, which changes data on the falling edge. The first bit is on SDO as soon as CS_N falls.
- While the host sends the command byte, the chip sends a status byte: bits 1:0 = halted cores (bit i = core i), bit 7 = a sticky flag is set, the other bits 0. Any one-byte transaction (for example `0x00`) reads it.
- Arguments are whole bytes, multi-byte values high byte first. A CS_N rise in the middle of a byte drops that byte. Unknown commands are ignored (the chip sends `0x00`).
- **Memory reads** (`READ_IMEM`, `READ_DMEM`) return wait bytes: after the command and its arguments the chip sends `0x00` until the data is ready, then one `0x01` marker, then the data. Keep clocking until the marker. A later byte that is still not ready when its turn comes (a core kept the port busy for a whole byte time) is sent as `0xFF` and sets the sticky `HOST_OVERRUN` flag. The other reads send their data straight after the arguments.
- **Memory writes** wait for a free port: a core always wins a shared memory port. One write (an instruction word or a data byte) can be pending; if the next one completes while it still waits, the new one is dropped and `HOST_OVERRUN` is set. That needs a core keeping the port busy for a whole byte time.
- Memory addresses and config register numbers auto-increment within a transaction. Instruction addresses wrap at 512 words, data addresses at 2048 bytes.

| Byte | Command | Arguments | Data |
|---|---|---|---|
| `0x9F` | `ID` | | out: `'F'` `'X'` `3` rev (rev = 1) |
| `0x02` | `WRITE_IMEM` | core, address (2 bytes, 9 bits) | in: 4 bytes per instruction word, high byte first, address auto-increments. Allowed while the core runs |
| `0x03` | `READ_IMEM` | core, address (2 bytes, 9 bits) | out: wait bytes, marker, 4 bytes per word, high byte first, auto-increment. Allowed while the core runs |
| `0x12` | `WRITE_DMEM` | address (2 bytes, 11 bits) | in: bytes, auto-increment |
| `0x13` | `READ_DMEM` | address (2 bytes, 11 bits) | out: wait bytes, marker, bytes, auto-increment |
| `0x22` | `WRITE_CFG` | register | in: 1 byte per register, auto-increment |
| `0x23` | `READ_CFG` | register | out: 1 byte per register, auto-increment |
| `0x30` | `HALT` | core mask | freeze between instructions |
| `0x31` | `RUN` | core mask | continue from where it halted; after reset, start at address 0 |
| `0x32` | `RESTART` | core mask | address 0 with the return stack, mailbox queues, host FIFOs and serial state cleared and the CRC at its start value, then run |
| `0x33` | `STEP` | core mask | each halted core in the mask runs one instruction, with its stalls; running cores ignore it |
| `0x40` | `PUSH` | core | in: bytes into the core's host-to-core FIFO. A byte that finds it full is dropped and sets `HOST_OVERRUN` |
| `0x41` | `POP` | core, max count | out: count (the smaller of the FIFO level and max), then that many bytes from the core-to-host FIFO. Never waits |
| `0x50` | `PEEK` | core | out: PC (2), R0-R15 (32, high byte first), status (4), pins (3). `HALT` first for a consistent snapshot |
| `0x60` | `STATUS` | | out: halted mask, IRQ flags (bit i = core i ran `IRQ`; cleared by this read), core-to-host FIFO levels (bits 3:0 core 0, 7:4 core 1, 0-8 each), sticky flags (as config `0x06`) |

Core masks use bit i for core i. `PEEK` bytes: PC is 9 bits (bit 8 in the first byte). Status: byte 0 = {halted, stalled, `LOAD` second cycle, `DELAY`, `WAIT`, serial unit busy, `SEND` stall, `RECV` stall} (bit 7 first); byte 1 = the core's sticky flags {write-protect fault, pin fault, collision} in bits 7:5 and return-stack depth in bits 2:0; byte 2 = bit k set: a message from core k is waiting; byte 3 = bit k set: the queue to core k is full. Pins: `uio`, `uo` (bit 7 reads 0), `ui`, as the cores see them.

**Config registers**

| Reg | Contents | Reset |
|---|---|---|
| `0x00` | `uio` owners: bit i = core owning `uio[i]` when not free | `00` |
| `0x01` | `uio` free mask: bit i = 1, `uio[i]` is free | `FF` |
| `0x02` | `uo` owners, bits 6:0 | `00` |
| `0x03` | `uo` free mask, bits 6:0 | `7F` |
| `0x04`, `0x05` | side-set base pin of core 0, core 1 (pin number 0-23, bits 4:0) | `00` |
| `0x06` | sticky flags, write 1 to clear: bit 3i memory collision (two writes to one data-memory byte, or two `CSTORE`s into one instruction memory, in one cycle), 3i + 1 pin fault, 3i + 2 write-protect fault of core i; bit 7 `HOST_OVERRUN`. A flag whose event comes in the same clock as the clear stays set | `00` |
| `0x07` | data-memory write protection: bit 4i + q = 1, core i may write quarter q (q = address bits 10:9, 512 bytes each) | `FF` |
| `0x08` | `DBG` live view on `uo[6:0]`: bit 7 = core; bits 1:0 = view: 0 off (pins), 1 PC[6:0], 2 {PC[8:7], return-stack depth (3 bits), halted, stalled}, 3 status byte 0 bits 6:0 (as in `PEEK`) | `00` |
| `0x09` | IRQ on `uo[7]` while CS_N = 1, high while an enabled source is set: bits 1:0 = core 0, 1 `IRQ` flag; bits 3:2 = core 0, 1 core-to-host FIFO holds at least the threshold; bits 7:4 = threshold (0 means 8) | `00` |

Registers from `0x0A` up read 0 and ignore writes. The CRC configuration is not a config register: each core sets its own with `CRCCFG`.

To give a pin to a core, write its owner register first, then clear its free bit. Setting a free bit releases the pin whatever its owner.

### Loading and running a program

1. Reset. Every core is halted and every pin is free. Optionally send `ID` and check for `'F' 'X' 3`.
2. `WRITE_IMEM` core 0, address 0, then the program's 32-bit words.
3. Optionally `WRITE_DMEM` any tables or data the program reads.
4. `WRITE_CFG` the side-set base and, if the program does not claim its own pins with `PINOWN`, the pin owners.
5. `RUN` with core mask `0x01`. The program starts at address 0.
6. `PEEK` core 0 to watch its PC and registers, `READ_DMEM` to read its results, `READ_CFG 0x06` (or `STATUS`) for the fault flags. `READ_IMEM` checks the load.

The second core is loaded the same way with core number 1. Either core can be reloaded, halted or restarted while the other runs, and the host can write either memory while its core runs (hot-swapping).

Allow a few clocks after `RUN`, `HALT`, `RESTART` or `STEP` for the synchronisers.

For debugging, `HALT` a core, then `STEP` it one instruction at a time and `PEEK` between steps; `RUN` continues normally afterwards. For streaming, a program `PULL`s bytes the host sent with `PUSH` and `PUSH`es results the host collects with `POP`; config `0x09` turns on the IRQ output so the host need not poll.

### Example programs

The examples in `test/assembling/` each run in the cocotb suite: UART TX and echo, SPI 3- and 4-wire and modes 0-3, I2C, a full-duplex UART bridge on two cores, upper-case echo, low-speed USB transmit, PS/2, SWD, WS2812, 1-Wire, DS18B20 and NEC IR. New in v3:
- UART text from the host through data memory, with no reload (`uart_tx_host`);
- USB packets from the host through data memory on two cores, with no reload (`usb_ls_tx`, `usb_ls_packet`);
- a protocol hot-swap with `CSTORE` while the other core keeps running (`test_cstore_hot_swap`);
- low-speed USB on one core with the line coding and the CRC unit: transmit with the payload from the host FIFO (`test_usb_ls_tx_helpers`), and receive into data memory with the CRC checked (`test_usb_ls_rx_helpers`).

`docs/demo.md` and `test/host/flexpio_host.py` show how to run the examples from the demo board's RP2350 in MicroPython.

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
