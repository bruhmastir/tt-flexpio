<!---
This file is used to generate the project datasheet.
-->

## How it works

FlexPIO is a small programmable I/O processor. Instead of hard-wiring one protocol, it runs a short program
(up to 256 16-bit instructions) that drives and samples its 8 GPIO pins (`uio[7:0]`) with cycle-exact timing.
The same chip can speak UART, SPI, I2C or a custom protocol, chosen after fabrication by loading a different program.

**Core.** A 2-stage pipeline (fetch, execute) at 60 MHz: one instruction per clock, except that every jump-type instruction (`JMP`, `JMPA`, `JMPB`, `CALL`, `RET`) takes exactly 2 clocks, taken or not, so timing never depends on data. Stalls add their own cycles. 8 registers of 8 bits, an 8-bit ALU
(`ADD SUB AND OR XOR NOT`), `JMP`, conditional jumps (`JMPA`: zero / non-zero / bit set / bit clear;
`JMPB`: `== != < >=`), and `CALL`/`RET` with a 4-deep return stack. `STORE Ra, Rh, Rl` writes the instruction word `{Rh, Rl}` to address `Ra`, so a program can build or patch code; it takes 2 clocks, and the word after it is fetched after the write, so even storing over the next instruction works. All inputs pass through two-flop synchronisers.

**Pins.**
- `OUT_P` / `OUT_I` set the selected pins to a register value or an immediate bit. A mode field decides what the other pins do: hold, drive 0, or release (high-Z). Release gives open-drain lines for I2C.
- `PINOWN` gives pins an owner (a core number). A core's `OUT_P`/`OUT_I` and serial unit only change pins it owns. With one core, all pins belong to core 0 after reset.
- `IN_P` reads the pins into a register.
- `WAIT` stalls until the pins match a pattern; `DELAY` stalls for 1 to 2048 cycles.

**Serial unit.** Shifts 1 to 8 bits per instruction in hardware, one bit every N clocks.
- `RATE` sets N, from 1 to 65536 clocks.
- `OUT_S` shifts a register out on one pin. `IN_S` samples one pin in the middle of each bit.
- LSB or MSB first.
- An optional SPI mode-0 clock: `OUT_S` puts it on the pin above the data pin, `IN_S` on the pin below. So MOSI on pin p, SCK on p+1 and MISO on p+2 share one clock.

**Program loading and debug.**
- While HALT is high, the host writes the program byte by byte through `uio_in`, using a STROBE pin, and can read it back on `uo_out`.
- While the program runs, `uo_out` shows a selectable debug view: the PC, any register, the pin state, or a status byte.

The full instruction set, encodings and design decisions are in the project repository (`README.md` and `docs/design-notes.md`).
An assembler (`test/assembling/assembler.py`) turns assembly with labels into a hex file.

### Pinout

| Pin | While running (HALT = 0) | While halted (HALT = 1) |
|---|---|---|
| `ui[7]` | HALT = 0 | HALT = 1 |
| `ui[6]` | ignored | STROBE: toggle once per byte |
| `ui[5]` | RESUME, sampled when HALT falls: 0 = restart at address 0, 1 = continue | |
| `ui[4]` | debug view select, bit 1 | LOAD: 1 = write, 0 = read back |
| `ui[3]` | debug view select, bit 0 | unused |
| `ui[2:0]` | register number for the register view | unused |
| `uo[7:0]` | debug view | readback byte |
| `uio[7:0]` | the program's 8 GPIO pins | loader data input |

Debug view, `ui[4:3]`:

| View | `uo[7:0]` shows |
|---|---|
| `00` | the PC of the instruction being executed (8 bits) |
| `01` | register `R[ui[2:0]]` |
| `10` | the GPIO pins as the core sees them |
| `11` | `{DELAY stall, WAIT stall, serial busy, stack depth[2:0], 0, 0}` |

The chip **starts halted after reset**, because the instruction memory powers up with random contents. It stays halted
until HALT has been raised and lowered once, normally after loading a program.

## How to test

### Loading a program

1. Set HALT (`ui[7]`) = 1, then LOAD (`ui[4]`) = 1. The chip releases all GPIO pins.
2. Put a byte on `uio[7:0]` and toggle STROBE (`ui[6]`) for each byte. Send the **start address** first, then each instruction as two bytes: `[15:8]`, then `[7:0]`.
3. Optional check: set LOAD = 0. The read pointer returns to the start address. `uo[7:0]` shows one byte, and each STROBE toggle steps to the next. Compare them with what you sent.
4. Set RESUME (`ui[5]`) = 0, then HALT = 0. The program starts at address 0.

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

Assemble one with `python3 test/assembling/assembler.py uart_echo.asm uart_echo.hex`, then load the hex words as above.

**Quick test with UART echo.**
1. Load `uart_echo.asm`.
2. Connect a USB-serial adapter: its TX to `uio[1]`, its RX to `uio[0]`.
3. Open a terminal at 115200 8N1. Each character you type comes straight back.
4. Set the debug view to register 1 (`ui[4:3]` = `01`, `ui[2:0]` = `001`). `uo` then shows the last byte received.

### Notes and limits

- The clock is assumed to be 60 MHz. `RATE` values scale with the clock: N = f_clk / bit rate.
- `IN_S` needs N ≥ 6 (at most 10 MHz at 60 MHz), because the input path lags the pad by 2 cycles. `OUT_S` with a clock needs N ≥ 2.
- One core does one thing at a time. UART echo does not listen while it transmits, and SPI is half duplex (send, then read).

## External hardware

None is required to load programs and read the debug view; the demo board's RP2350 can act as the host.
For the examples:
- **UART:** a 3.3 V USB-serial adapter.
- **SPI:** any SPI mode-0 device, such as an SPI flash or a sensor. A 3-wire device needs pins 0 and 2 tied to its SIO line.
- **I2C:** any I2C device, plus pull-up resistors on SDA and SCL (for example 4.7 kΩ to 3.3 V).
