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
   for f in uart_echo uart_full_duplex_rx uart_full_duplex_tx usb_ls_tx usb_ls_packet spi_4wire i2c_rw ps2_rx swd_read; do python3 assembler.py $f.asm $f.hex; done
   ```
2. Copy `flexpio_host.py` and the `.hex` files to the board (for example with `mpremote cp`).
3. In the board's REPL:
   ```python
   import flexpio_host as f
   fp = f.FlexPIO()          # selects the project, 60 MHz clock, reset
   ```

## Demos

| Demo | Commands | Wiring |
|---|---|---|
| UART echo | `fp.halt(); fp.load_hex("uart_echo.hex"); fp.run(view=1, reg=1)` | USB-serial adapter: its TX to `uio[1]`, its RX to `uio[0]`; 115200 8N1. `uo` shows the last byte |
| Full-duplex UART bridge (2 cores) | `fp.demo_uart_bridge()` | adapter TX to `uio[1]`, RX to `uio[4]`; type fast or paste text: both directions run at once |
| Low-speed USB transmit (2 cores) | `fp.demo_usb()` | logic analyser or USB analyser on `uio[0]` (D+) and `uio[1]` (D-); a 1.5 kΩ pull-up from D- to 3.3 V gives the idle J between packets |
| New USB packet | on the PC: `python3 usb_packet.py DATA1 01 02 03 > p.asm; python3 assembler.py p.asm p.hex`; on the board: `fp.usb_send("p.hex")` | as above. Only core 1 is reloaded; core 0 keeps running and sends the packet at once |
| SPI flash ID | `fp.halt(); fp.load_hex("spi_4wire.hex"); fp.run()`, then `fp.view(1, 2)`, `fp.view(1, 3)` | `uio[0]` MOSI, `[1]` SCK, `[2]` MISO, `[3]` CS |
| I2C | `fp.halt(); fp.load_hex("i2c_rw.hex"); fp.run()` | `uio[0]` SDA, `[1]` SCL, 4.7 kΩ pull-ups |
| PS/2 keyboard | `fp.halt(); fp.load_hex("ps2_rx.hex"); fp.run()`; press keys; `fp.halt(); fp.read_mem(0xF0, 8)` | `uio[0]` DATA, `[1]` CLK; keyboards are 5 V: use a level shifter |
| SWD ID read | `fp.halt(); fp.load_hex("swd_read.hex"); fp.run()`, then `fp.view(1, 4)` (ACK, `0x20` = OK); `fp.halt(); fp.read_mem(0xF0, 2)` | `uio[0]` SWDIO, `[1]` SWCLK, GND, to any Arm Cortex-M target |
| WS2812 LEDs | `fp.halt(); fp.load_hex("ws2812.hex"); fp.run()`. Change the colours by editing the `.word` table | `uio[0]` to the strip's DIN, common GND, the strip's own 5 V supply |
| 1-Wire ROM code | `fp.halt(); fp.load_hex("onewire_rom.hex"); fp.run()`; after 10 ms `fp.halt(); fp.read_mem(0xF0, 9)` (8 ROM bytes, then presence: 0 = found) | `uio[0]` to DQ, 4.7 kΩ from DQ to 3.3 V, GND |
| NEC IR remote | `fp.halt(); fp.load_hex("nec_ir.hex"); fp.run()`; press a key; `fp.halt(); fp.read_mem(0xF0, 3)` = `{errors, command}`, address, frame count; `fp.run(resume=1)` to continue | IR receiver module (e.g. TSOP38238) output to `uio[0]`, powered from 3.3 V |

The debug view works while programs run: `fp.view(0)` is the PC, `fp.view(1, n)` register `Rn`,
`fp.view(2)` the pins, `fp.view(3, page)` the status byte (`core=1` for the second core).
