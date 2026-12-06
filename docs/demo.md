# Running the demos on the Tiny Tapeout demo board

The demo board's RP2350 can be the whole host: it loads programs, writes the config registers and
reads the debug view. [`test/host/flexpio_host.py`](../test/host/flexpio_host.py) does this in
MicroPython with the same pin protocol the cocotb tests use.

> Written before silicon and not yet tried on a board. All SDK calls (`ttboard`) are in its
> `Board` class; if your SDK version differs, that class is the only place to change.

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
   ```
   Loading halts every core and drives `uio` with the program bytes, so connect a device that drives
   the pins after loading, or put a 1 kΩ resistor in series with its line. `fp.results(n)` reads stored
   results by halting core 0 alone, which leaves `uio` undriven.
4. **First check, nothing wired:** `fp.check_all()` loads every `.hex` with readback, then runs a
   self-test on both cores and compares R1-R7 through the debug view (it drives no pins). It prints
   `check_all: OK` or a list of what failed.
5. **All demos in turn:** `fp.tour()` shows each demo's wiring, runs it when you press Enter
   (`s` skips, `q` stops), and prints its result where it stores one.

## Demos

| Demo | Commands | Wiring |
|---|---|---|
| UART echo | `fp.halt(); fp.load_hex("uart_echo.hex"); fp.run(view=1, reg=1)` | USB-serial adapter: its TX to `uio[1]`, its RX to `uio[0]`; 115200 8N1. `uo` shows the last byte |
| Full-duplex UART bridge (2 cores) | `fp.demo_uart_bridge()` | adapter TX to `uio[1]`, RX to `uio[4]`; type fast or paste text: both directions run at once |
| Upper-case echo (2 cores) | `fp.demo_uart_upper()` | as UART echo (TX `uio[0]`, RX `uio[1]`); paste text: it comes back in capitals, nothing lost |
| Low-speed USB transmit (2 cores) | `fp.demo_usb()` | logic analyser or USB analyser on `uio[0]` (D+) and `uio[1]` (D-); a 1.5 kΩ pull-up from D- to 3.3 V gives the idle J between packets |
| New USB packet | on the PC: `python3 usb_packet.py DATA1 01 02 03 > p.asm; python3 assembler.py p.asm p.hex`; on the board: `fp.usb_send("p.hex")` | as above. Only core 1 is reloaded; core 0 keeps running and sends the packet at once |
| SPI flash ID | `fp.halt(); fp.load_hex("spi_4wire.hex"); fp.run()`, then `fp.view(1, 2)`, `fp.view(1, 3)` | `uio[0]` MOSI, `[1]` SCK, `[2]` MISO, `[3]` CS |
| I2C | `fp.halt(); fp.load_hex("i2c_rw.hex"); fp.run()` | `uio[0]` SDA, `[1]` SCL, 4.7 kΩ pull-ups |
| PS/2 keyboard | `fp.halt(); fp.load_hex("ps2_rx.hex"); fp.run()`; press keys; `fp.halt(); fp.read_mem(0xF0, 8)` | `uio[0]` DATA, `[1]` CLK; keyboards are 5 V: use a level shifter |
| SWD ID read | `fp.halt(); fp.load_hex("swd_read.hex"); fp.run()`, then `fp.view(1, 4)` (ACK, `0x20` = OK); `fp.halt(); fp.read_mem(0xF0, 2)` | `uio[0]` SWDIO, `[1]` SWCLK, GND, to any Arm Cortex-M target |
| WS2812 LEDs | `fp.halt(); fp.load_hex("ws2812.hex"); fp.run()`. Change the colours by editing the `.word` table | `uio[0]` to the strip's DIN, common GND, the strip's own 5 V supply |
| 1-Wire ROM code | `fp.run_one("onewire_rom")`; after 10 ms `fp.results(9)` (8 ROM bytes, then presence: 0 = found; with no device the program stops after the reset) | `uio[0]` to DQ, 4.7 kΩ from DQ to 3.3 V, GND |
| DS18B20 temperature | `fp.demo_ds18b20()`, then `fp.ds18b20_read()` whenever you like: °C, or `None` (bad CRC or no device). It halts for the read, so one measurement in progress may be lost; the program starts a new one | as 1-Wire |
| NEC IR remote | `fp.halt(); fp.load_hex("nec_ir.hex"); fp.run()`; press a key; `fp.halt(); fp.read_mem(0xF0, 3)` = `{errors, command}`, address, frame count; `fp.run(resume=1)` to continue | IR receiver module (e.g. TSOP38238) output to `uio[0]`, powered from 3.3 V |

The debug view works while programs run: `fp.view(0)` is the PC, `fp.view(1, n)` register `Rn`,
`fp.view(2)` the pins, `fp.view(3, page)` the status byte (`core=1` for the second core).
