# Running the demos on the Tiny Tapeout demo board

> **v3.** This page describes running the demos on the built chip with the v3 host port. The v2 version, with the pin loader, is on the `dual-core` branch.

The demo board's RP2350 is the whole host. It talks to FlexPIO's **host port**, an SPI target on `ui[7]` (CS_N), `ui[6]` (SCK), `ui[5]` (SDI) and `uo[7]` (SDO). [`test/host/flexpio_host.py`](../test/host/flexpio_host.py) does this in MicroPython with the same commands the cocotb tests use (`test/common`).

The host port never takes a pin from a running program and never stalls a core, so loading, reading results and watching registers all work while both cores run. Loading never drives `uio`, so devices can stay connected.

## Setup

1. Assemble the programs on a PC:
   ```bash
   cd test/assembling
   for f in *.asm; do python3 assembler.py $f ${f%.asm}.hex; done
   ```
2. Copy `flexpio_host.py` and the `.hex` files to the board (for example with `mpremote cp`).
3. In the board's REPL:
   ```python
   import flexpio_host as f
   fp = f.FlexPIO()          # selects the project, 60 MHz clock, reset
   fp.id()                   # expect 'F', 'X', 3, rev: the host port works
   ```
4. **First check, nothing wired:** `fp.check_all()` loads every example, runs a self-test on both cores (it drives no pins) and checks the results with `PEEK` and `READ_DMEM`. It prints `check_all: OK` or a list of what failed.
5. **All demos in turn:** `fp.tour()` shows each demo's wiring, runs it when you press Enter (`s` skips, `q` stops), and prints its result where it stores one.

## Host functions

| Function | Host port command |
|---|---|
| `fp.id()` | `ID` |
| `fp.write_imem(core, addr, words)`, `fp.load_hex(core, "x.hex")` | `WRITE_IMEM` |
| `fp.write_dmem(addr, data)`, `fp.read_dmem(addr, n)` | `WRITE_DMEM`, `READ_DMEM` |
| `fp.write_cfg(reg, value)`, `fp.read_cfg(reg)` | `WRITE_CFG`, `READ_CFG` |
| `fp.halt(mask)`, `fp.run(mask)`, `fp.restart(mask)` | `HALT`, `RUN`, `RESTART` |
| `fp.peek(core)` | `PEEK`: PC, R0-R15, status, pins |
| `fp.read_imem(core, addr, n)` | `READ_IMEM` |
| `fp.step(mask)` | `STEP` |
| `fp.push(core, data)`, `fp.pop(core, n)` | `PUSH`, `POP` (host FIFOs) |
| `fp.status4()`, `fp.irq()` | `STATUS` (IRQ flags, FIFO levels, sticky flags); the IRQ pin `uo[7]` |

## First power-up

Before the demos, run the bring-up script (`tools/board/bringup.py`, copied to the board next to `flexpio_host.py`): `import bringup; bringup.run()`. Nothing needs wiring. At 1 MHz it checks the host port, the config registers, all of data memory and both instruction memories, the self-test on each core, the host FIFOs and IRQ pin, and the output pins (read back by the RP2350); then it repeats the main checks at rising clocks up to 75 MHz and prints the fastest that passed.

## Demos

Pin numbers are the v3 ones, from each program's header in `test/assembling/`. `fp.tour()` shows the same wiring before each demo.

| Demo | Program | Wiring |
|---|---|---|
| UART transmit ('H' forever) | `test_program` | `uio[0]` TX to a USB-serial adapter's RX; 115200 8N1 |
| UART text from the host | `uart_tx_host` | `uio[0]` TX; `fp.uart_send("text")` writes the text into data memory, nothing is reloaded |
| UART echo | `uart_echo` | adapter TX to `uio[1]`, its RX to `uio[0]` |
| Full-duplex UART bridge (2 cores) | `uart_full_duplex_rx` + `_tx` | adapter TX to `uio[1]`, RX to `uio[4]`; both directions at once |
| Upper-case echo (2 cores) | `uart_full_duplex_rx` + `uart_upper_tx` | as UART echo; text comes back in capitals |
| Low-speed USB transmit (2 cores) | `usb_ls_tx` + `usb_ls_packet` | analyser on `uio[0]` D+, `uio[1]` D-; 1.5 kΩ from D- to 3.3 V. `fp.usb_send(pid, payload)` sends another packet |
| **Stretch goal:** low-speed USB device (control read) | `usb_ls_device` | `uio[0]` D+, `uio[1]` D- to a USB connector, 1.5 kΩ pull-up on D-; descriptors written into data memory with `fp.write_dmem` |
| **Stretch goal:** 10BASE-T transmit | `eth_10bt_tx` | `uio[0]` TD+, `uio[1]` TD- through a pulse transformer (a MagJack Pmod). 10BASE-T needs ±100 ppm, so a dedicated oscillator may be needed |
| **New in v3:** protocol hot-swap | any | one core keeps running while the host (or the other core, with `CSTORE`) writes a new program into its memory, then it jumps to it |
| SPI flash ID | `spi_4wire` | `uio[0]` MOSI, `[1]` SCK, `[2]` MISO, `[3]` CS |
| SPI, 3-wire read | `spi_read` | `uio[0]` and `uio[2]` both to the device's SIO, `[1]` SCK, `[3]` CS |
| SPI modes 0-3 (bit-banged) | `spi_modes` | as SPI flash ID |
| I2C master, write + read 0x50 | `i2c_rw` | `uio[0]` SDA, `[1]` SCL, 4.7 kΩ pull-ups to 3.3 V |
| PS/2 keyboard | `ps2_rx` | `uio[0]` DATA, `[1]` CLK; keyboards are 5 V, so use a level shifter |
| SWD ID read | `swd_read` | `uio[0]` SWDIO, `[1]` SWCLK, GND to any Arm Cortex-M target |
| WS2812 LEDs | `ws2812` | `uio[0]` to DIN, common GND, the strip's own 5 V supply. Colours live in data memory, so `fp.ws2812(...)` changes them while it runs |
| 1-Wire ROM code | `onewire_rom` | `uio[0]` DQ with 4.7 kΩ to 3.3 V, GND |
| DS18B20 temperature | `ds18b20_temp` | as 1-Wire |
| NEC IR remote | `nec_ir` | IR receiver module (e.g. TSOP38238) output to `uio[0]`, powered from 3.3 V |

Results are read with `fp.read_dmem` (the programs keep them in data memory) and `fp.peek`, without halting anything.
