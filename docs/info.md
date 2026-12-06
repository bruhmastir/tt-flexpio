<!---
This file is used to generate the project datasheet.
-->

## How it works

FlexPIO is a small programmable I/O processor with two cores. Instead of hard-wiring one protocol, each core runs a short program
(the cores share 512 16-bit words, 256 each by default) that drives and samples the 8 GPIO pins (`uio[7:0]`) with cycle-exact timing.
The same chip can speak UART, SPI, I2C, PS/2, SWD, 1-Wire, WS2812 LEDs, NEC infrared, low-speed USB (transmit) or a custom protocol, chosen after fabrication by loading a different program.
The cores run side by side (for example a UART receiver and a transmitter at once) and pass bytes to each other through mailboxes.

**Each core.** A pipeline (fetch into an instruction register, execute) at 60 MHz: one instruction per clock, except that every jump-type instruction (`JMP`, `JMPA`, `JMPB`, `CALL`, `RET`) takes exactly 2 clocks, taken or not, so timing never depends on data. Stalls add their own cycles. 8 registers of 8 bits, an 8-bit ALU
(`ADD SUB AND OR XOR NOT`, shift and rotate right `SHR ROR`, nibble swap `SWAP`), `JMP`, conditional jumps (`JMPA`: zero / non-zero / bit set / bit clear;
`JMPB`: `== != < >=`), and `CALL`/`RET` with a 4-deep return stack. `STORE Ra, Rh, Rl` writes the instruction word `{Rh, Rl}` to address `Ra`, so a program can build or patch code; it takes 3 clocks (execute, write, refetch), and the word after it is fetched after the write, so even storing over the next instruction works. The `LOAD Rd, Ra, L|H` instruction reads one byte of a memory word into a register (3 clocks), so colour tables, packet payloads and lookup tables can live in memory as data; `LOAD Rd, Ra+, L|H` also steps `Ra` to the next word. All inputs pass through two-flop synchronisers.

**Pins.**
- `OUT_P` / `OUT_I` set the selected pins to a register value or an immediate bit. A mode field decides what the other pins do: hold, drive 0, or release (high-Z). Release gives open-drain lines for I2C.
- `PINOWN` gives pins an owner (a core number). A core's `OUT_P`/`OUT_I` and serial unit only change pins it owns. With one core, all pins belong to core 0 after reset.
- `IN_P` reads the pins into a register.
- `WAIT` stalls until the pins match a pattern; `WAIT Rp, Rm, Rt` also gives up after `Rt` periods of the core's `RATE` clock and leaves the periods left in `Rt` (0 = timed out), so a missing device or a dead line cannot hang a program. `DELAY` stalls for 1 to 2048 cycles.

**Mailboxes.** Cores pass bytes through queues 2 messages deep, one per direction. `SEND n, Rs` queues a byte for core n and stalls only while that queue is full; `RECV Rd, n` takes the oldest message from core n and stalls only while there is none. A `SEND` at cycle t lets a waiting `RECV` finish at t + 1, so cores stay cycle-exact with each other. `MBOX Rd, IN/OUT` reads which queues have messages or are full without stalling. In the status view, page 0 (`ui[2:0]` = 0) shows the `RECV`/`SEND` stall bits and page 1 the queue counts.

**Serial unit.** Shifts 1 to 8 bits per instruction in hardware, one bit every N clocks.
- `RATE` sets N, from 1 to 65536 clocks.
- `OUT_S` shifts a register out on one pin. `IN_S` samples one pin in the middle of each bit.
- LSB or MSB first.
- An optional SPI mode-0 clock: `OUT_S` puts it on the pin above the data pin, `IN_S` on the pin below. So MOSI on pin p, SCK on p+1 and MISO on p+2 share one clock.

**Program loading and debug.**
- While HALT is high, the host writes the program byte by byte through `uio_in`, using a STROBE pin, and can read it back on `uo_out`.
- While the program runs, `uo_out` shows a selectable debug view: the PC, any register, the pin state, or a status byte.

The full instruction set, with every encoding and cycle count, is in `docs/isa.md` in the project repository; design decisions are in `docs/design-notes.md`.
An assembler (`test/assembling/assembler.py`) turns assembly with labels into a hex file.

### Pinout

Two cores share the 512-word memory as two 256-word pages: core 0 starts at address 0 of page 0, core 1 at address 0 of page 1. `PAGE CODE, n` sends the next taken jump to page n, `PAGE DATA, n` makes `STORE` write page n. Each GPIO pin has an owner core.

| Pin | While running (HALT = 0) | While halted (HALT = 1) |
|---|---|---|
| `ui[7]` | HALT = 0 | HALT = 1 |
| `ui[6]` | ignored; sampled as the **halt mode** when HALT rises (0 = all cores, 1 = one core) | STROBE: toggle once per byte (one-core mode: per nibble) |
| `ui[5]` | debug view select, bit 1 | LOAD: 1 = write, 0 = read back |
| `ui[4]` | debug view select, bit 0 | CONFIG (latched when LOAD rises): 1 = config registers |
| `ui[3]` | debug core select; sampled as **RESUME** when HALT falls (0 = restart, 1 = continue) | one-core mode: nibble bit 3 |
| `ui[2:0]` | register number for the register view; sampled as the **core number** when HALT rises | one-core mode: nibble bits 2:0 |
| `uo[7:0]` | debug view | readback byte |
| `uio[7:0]` | the 8 GPIO pins | all-core mode: loader data input. A halted core's pins are released |

Debug view, `ui[5:4]`, for core `ui[3]`:

| View | `uo[7:0]` shows |
|---|---|
| `00` | the PC of the instruction being executed (8 bits) |
| `01` | register `R[ui[2:0]]` |
| `10` | the GPIO pins as the core sees them |
| `11` | status byte, page `ui[2:0]`: page 0 = `{DELAY stall, WAIT stall, serial busy, stack depth[2:0], RECV stall, SEND stall}`; page 1 = `{protection fault, write collision, code page, data page, messages in[1:0], messages out[1:0]}` |

The chip **starts halted after reset**, because the instruction memory powers up with random contents. It stays halted
until HALT has been raised and lowered once, normally after loading a program. Only core 0 is enabled after reset.

## How to test

### Loading a program

1. Set `ui[6]` = 0 (halt every core), then HALT (`ui[7]`) = 1, then `ui[4]` = 0, `ui[0]` = the page (0 or 1), and LOAD (`ui[5]`) = 1. The chip releases all GPIO pins. (If a debug view left `ui[5]` high, drop it first: LOAD must rise.)
2. Put a byte on `uio[7:0]` and toggle STROBE (`ui[6]`) for each byte. Send the **start address** first, then each instruction as two bytes: `[15:8]`, then `[7:0]`.
3. Optional check: set LOAD = 0. The read pointer returns to the start address. `uo[7:0]` shows one byte, and each STROBE toggle steps to the next. Compare them with what you sent.
4. Set RESUME (`ui[3]`) = 0, then HALT = 0. The program starts at address 0.

**Second core.** Load core 1's program at address 0 of page 1 (`ui[0]` = 1 when LOAD rises) the same way. Then write the config registers: halted, `ui[4]` = 1 when LOAD rises, send the register number as the address byte and the value as the low byte of a word. Register `0x00` = enabled cores (`03` for both), `0x01` = pin owners (bit i = 1 gives pin i to core 1), `0x02` = page write masks (bit 2i + p lets core i `STORE` into page p; reset `0F`), `0x03` = write priority (1: core 1 wins a same-address double write), `0x04` = sticky memory flags (bit 2i protection fault, 2i + 1 collision of core i; write 1 to clear). A blocked `STORE` is dropped without stalling; status page 1 bits 7/6 show the flags.

**Reloading one core while the other runs.** Set `ui[6]` = 1 and the core number on `ui[2:0]`, then HALT = 1: only that core stops, and its pins are released. Send each byte as two nibbles on `ui[3:0]` (high nibble first, one STROBE toggle each); `uio` is not used. Readback steps one byte every two toggles.

Allow about 5 clocks after each pin change: 3 for the synchronisers and edge detection, plus the registered memory read.

### Example programs

All of these are in `test/assembling/`, and each has a cocotb test that runs it:

| Program | Protocol | Pins |
|---|---|---|
| `test_program.asm` | UART TX, 115200 8N1, sends `H` forever | 0 TX |
| `uart_echo.asm` | UART RX + TX echo, 115200 8N1 | 0 TX, 1 RX |
| `spi_4wire.asm` | SPI mode 0 master, 7.5 MHz: command `9F`, reads 2 bytes | 0 MOSI, 1 SCK, 2 MISO, 3 CS |
| `spi_read.asm` | 3-wire SPI: one SIO line wired to pins 0 and 2 | 0 SIO out, 1 SCK, 2 SIO in, 3 CS |
| `i2c_rw.asm` | I2C master, about 375 kHz, with clock stretching: write then read device `0x50` | 0 SDA, 1 SCL (open-drain) |
| `uart_full_duplex_rx.asm` + `uart_full_duplex_tx.asm` | full-duplex UART bridge on both cores: core 0 receives, hands each byte to core 1 through the mailbox, core 1 transmits | 1 RX (core 0), 4 TX (core 1) |
| `uart_full_duplex_rx.asm` + `uart_upper_tx.asm` | full-duplex echo in upper case: same receiver, core 1 turns a-z into A-Z and transmits; keeps listening while it answers | 1 RX (core 0), 0 TX (core 1) |
| `usb_ls_tx.asm` + `usb_ls_packet.asm` | low-speed USB (1.5 Mbit/s) transmit: core 1 builds a data packet and its CRC16, core 0 does NRZI, bit stuffing and end of packet. `usb_packet.py` makes core 1's program for any payload; reload core 1 alone for each packet | 0 D+, 1 D- |
| `spi_modes.asm` | SPI master in firmware, modes 0-3, full duplex | 0 MOSI, 1 SCK, 2 MISO, 3 CS |
| `ps2_rx.asm` | PS/2 host receive (keyboard), parity and framing checks, results stored in memory from `0xF0` | 0 DATA, 1 CLK |
| `swd_read.asm` | SWD host: reads an Arm target's debug port ID | 0 SWDIO, 1 SWCLK |
| `ws2812.asm` | WS2812 / NeoPixel LEDs, 800 kHz, colours from a table read with `LOAD` | 0 DIN |
| `onewire_rom.asm` | 1-Wire master: reset, presence, Read ROM; ROM code stored in memory from `0xF0`; stops if no device answers | 0 DQ (open-drain) |
| `ds18b20_temp.asm` | DS18B20 thermometer: Convert T, polls until done, reads the scratchpad (memory from `0xF0`) and measures again; `flexpio_host.py` checks the CRC and gives °C | 0 DQ (open-drain) |
| `nec_ir.asm` | NEC infrared remote decoder with address and command checks; result in memory at `0xF0` | 0 IR receiver output |

Assemble one with `python3 test/assembling/assembler.py uart_echo.asm uart_echo.hex`, then load the hex words as above.
`docs/demo.md` and `test/host/flexpio_host.py` show how to run every example from the demo board's RP2350 in MicroPython. With nothing wired up, `fp.check_all()` loads every example with readback and runs a self-test on both cores (`selftest.asm`: known values in R1-R7, no pins driven); `fp.tour()` then walks through every demo.

**Quick test with UART echo.**
1. Load `uart_echo.asm`.
2. Connect a USB-serial adapter: its TX to `uio[1]`, its RX to `uio[0]`.
3. Open a terminal at 115200 8N1. Each character you type comes straight back.
4. Set the debug view to register 1 (`ui[5:4]` = `01`, `ui[2:0]` = `001`, core `ui[3]` = 0). `uo` then shows the last byte received.

### Notes and limits

- The clock is assumed to be 60 MHz. `RATE` values scale with the clock: N = f_clk / bit rate.
- `IN_S` needs N ≥ 6 (at most 10 MHz at 60 MHz), because the input path lags the pad by 2 cycles. `OUT_S` with a clock needs N ≥ 2.
- One core does one thing at a time: UART echo does not listen while it transmits, and SPI is half duplex (send, then read). For full duplex, give each direction its own core, as in the UART bridge.
- USB is transmit only, and the packet content is fixed by the program; a real host also needs the 1.5 kΩ pull-up on D- and a 3.3 V-tolerant connection.

## External hardware

None is required to load programs and read the debug view; the demo board's RP2350 can act as the host.
For the examples:
- **UART:** a 3.3 V USB-serial adapter.
- **SPI:** any SPI mode-0 device, such as an SPI flash or a sensor. A 3-wire device needs pins 0 and 2 tied to its SIO line.
- **I2C:** any I2C device, plus pull-up resistors on SDA and SCL (for example 4.7 kΩ to 3.3 V).
- **PS/2:** a keyboard and a 5 V to 3.3 V level shifter. **SWD:** any Arm Cortex-M board. **USB:** a logic or USB analyser on D+/D-.
- **WS2812:** an LED strip (5 V strips usually accept a 3.3 V data line at short distance). **1-Wire:** a DS18B20 or similar, with a 4.7 kΩ pull-up to 3.3 V. **NEC IR:** a 38 kHz IR receiver module (such as a TSOP38238) and any NEC remote.
