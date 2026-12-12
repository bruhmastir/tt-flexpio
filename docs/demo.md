# Running the demos on the Tiny Tapeout demo board

> **v3 target design, not built yet.** The host script is ported to the v3 host port in build steps 4-6 (see `design-notes.md`). This page describes how it will work; the v2 version, with the pin loader, is on the `dual-core` branch.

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

## Demos

The pin numbers below are the v2 ones; they will be re-checked as each example is ported (build step 6).

| Demo | Wiring |
|---|---|
| UART echo | USB-serial adapter: its TX to `uio[1]`, its RX to `uio[0]`; 115200 8N1 |
| Full-duplex UART bridge (2 cores) | adapter TX to `uio[1]`, RX to `uio[4]`; both directions run at once |
| Upper-case echo (2 cores) | as UART echo; pasted text comes back in capitals |
| Low-speed USB transmit (2 cores) | logic or USB analyser on D+ and D-; a 1.5 kΩ pull-up from D- to 3.3 V |
| **New in v3:** USB packets from the host | as above. `fp.usb_send(payload)` writes the payload into data memory with `WRITE_DMEM`; nothing is reloaded |
| **New in v3:** protocol hot-swap | one core keeps running while the host (or the other core, with `CSTORE`) writes a new protocol into its memory, then it jumps to it |
| **New in v3:** I2C target | an I2C master (for example the RP2350 itself) on SDA/SCL, 4.7 kΩ pull-ups |
| **Stretch goal:** low-speed USB device | D+/D- to a PC through a USB connector, 1.5 kΩ pull-up on D-; descriptors written into data memory with `fp.write_dmem` |
| **Stretch goal:** 10BASE-T transmit | TD+/TD- through a pulse transformer (a MagJack Pmod). 10BASE-T needs ±100 ppm, so a dedicated oscillator may be needed |
| SPI flash ID | MOSI, SCK, MISO, CS on 4 `uio` pins |
| I2C master | SDA, SCL, 4.7 kΩ pull-ups |
| PS/2 keyboard | DATA, CLK; keyboards are 5 V, so use a level shifter |
| SWD ID read | SWDIO, SWCLK, GND to any Arm Cortex-M target |
| WS2812 LEDs | DIN to the strip, common GND, the strip's own 5 V supply. Colours live in data memory, so `fp.write_dmem` changes them while it runs |
| 1-Wire ROM code, DS18B20 | DQ with 4.7 kΩ to 3.3 V, GND |
| NEC IR remote | IR receiver module (e.g. TSOP38238) output to an input pin, powered from 3.3 V |

Results are read with `fp.read_dmem` (the programs keep them in data memory) and `fp.peek`, without halting anything.
