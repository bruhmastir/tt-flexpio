# FlexPIO host for the Tiny Tapeout demo board (RP2350, MicroPython).
#
# Copy this file and the .hex files you need to the board, then in the REPL:
#     import flexpio_host as f
#     fp = f.FlexPIO()
#     fp.load_hex("uart_echo.hex"); fp.run()             # one core
#     fp.demo_uart_bridge()                              # both cores
#     fp.check_all()                                     # first thing on new silicon: no wiring
#     fp.tour()                                          # every demo, one after another
#
# Everything board-specific is in the Board class below; it follows the Tiny Tapeout MicroPython
# SDK (ttboard). If your SDK version names things differently, change only that class.
# The protocol itself is the one the cocotb tests use (test/test.py, class Host): see docs/info.md.

import time

PROJECT = "tt_um_bruhmastir_flexpio"
CLOCK_HZ = 60_000_000

# test/assembling/selftest.asm (test_host_script checks these are its words): R1-R7 below
SELFTEST = [0x815A, 0x820F, 0xA328, 0x9428, 0x9D21, 0x9E23, 0x870B, 0xC009, 0xD008, 0x17E1, 0xC800, 0xC33C]
SELFTEST_REGS = {1: 0x5A, 2: 0x0F, 3: 0x69, 4: 0x55, 5: 0x2D, 6: 0xA5, 7: 0xC3}

# Every example program, for check_all (load with readback) and tour
ALL_HEX = ["test_program", "uart_echo", "uart_full_duplex_rx", "uart_full_duplex_tx", "uart_upper_tx",
           "spi_4wire", "spi_read", "spi_modes", "i2c_rw", "ps2_rx", "swd_read", "usb_ls_tx",
           "usb_ls_packet", "ws2812", "onewire_rom", "ds18b20_temp", "nec_ir"]


def crc8_maxim(data):
    """1-Wire CRC8 (polynomial x^8 + x^5 + x^4 + 1, LSB first); 0 over data + its CRC."""
    crc = 0
    for b in data:
        for _ in range(8):
            mix = (crc ^ b) & 1
            crc >>= 1
            if mix:
                crc ^= 0x8C
            b >>= 1
    return crc


def ds18b20_celsius(scratch):
    """The 9 scratchpad bytes ds18b20_temp.asm stores: temperature in degrees C, or None if the
    CRC is wrong (a bad read or no device)."""
    if crc8_maxim(scratch[:8]) != scratch[8]:
        return None
    t = scratch[0] | (scratch[1] << 8)
    return (t - 0x10000 if t & 0x8000 else t) / 16


class Board:
    """The 3 pin groups of the project, through the ttboard SDK."""

    def __init__(self):
        from ttboard.demoboard import DemoBoard
        from ttboard.mode import RPMode
        self.tt = DemoBoard.get()
        self.tt.mode = RPMode.ASIC_RP_CONTROL     # the RP2350 drives ui_in and can drive uio
        getattr(self.tt.shuttle, PROJECT).enable()
        self.tt.clock_project_PWM(CLOCK_HZ)
        self.uio_drive(False)

    def ui(self, v):
        self.tt.ui_in.value = v

    def uo(self):
        return int(self.tt.uo_out.value)

    def uio_drive(self, on):
        """on: the RP2350 drives uio (loader bytes); off: the chip's GPIOs are free."""
        self.tt.uio_oe_pico.value = 0xFF if on else 0x00

    def uio(self, v):
        self.tt.uio_in.value = v


class FlexPIO:
    # ui_in bits
    HALT, STROBE, LOAD, CONFIG, RESUME = 0x80, 0x40, 0x20, 0x10, 0x08

    def __init__(self, board=None):
        self.b = board or Board()
        self.v = 0
        self.b.ui(0)
        self.b.tt.reset_project(True)
        time.sleep_ms(1)
        self.b.tt.reset_project(False)

    def _ui(self, v):
        self.v = v & 0xFF
        self.b.ui(self.v)
        time.sleep_us(2)                 # >= 5 clocks at 60 MHz; Python is slower anyway

    def _set(self, mask, on):
        self._ui(self.v | mask if on else self.v & ~mask)

    def _strobe(self):
        self._ui(self.v ^ self.STROBE)

    # ---- halt, load, config ----
    def halt(self, core=None):
        """core=None halts every core (bytes on uio); core=n halts only core n (nibbles on ui[3:0])."""
        self._ui(0)                                       # LOAD low, view bits clear
        if core is None:
            self._set(self.STROBE, 0)                     # halt mode 0 = all cores
        else:
            self._ui(self.STROBE | (core & 7))            # halt mode 1 + the core number
        self._set(self.HALT, 1)
        self.one_core = core is not None
        self.b.uio_drive(not self.one_core)

    def _send(self, byte):
        if self.one_core:
            for nib in (byte >> 4, byte & 0xF):
                self._ui((self.v & 0xF0) | nib)
                self._strobe()
        else:
            self.b.uio(byte)
            self._strobe()

    def _start(self, addr, config=0, page=0):
        self._set(self.LOAD, 0)
        self._ui((self.v & ~(self.CONFIG | 0x01)) | (self.CONFIG if config else 0) | (page & 1))
        self._set(self.LOAD, 1)                           # CONFIG and the page latch here
        self._send(addr)

    def load(self, words, addr=0, page=0, verify=True):
        self._start(addr, page=page)
        for w in words:
            self._send(w >> 8)
            self._send(w & 0xFF)
        self._set(self.LOAD, 0)
        if verify:
            back = self.read(len(words))
            bad = [i for i, (a, b) in enumerate(zip(words, back)) if a != b]
            if bad:
                raise RuntimeError(f"readback mismatch at words {bad[:8]}")

    def read(self, n):
        """After LOAD falls: n words from the start address (one byte per strobe; nibble mode: 2)."""
        out = []
        for _ in range(n):
            w = 0
            for _ in range(2):
                w = (w << 8) | self.b.uo()
                for _ in range(2 if self.one_core else 1):
                    self._strobe()
            out.append(w)
        return out

    def read_mem(self, addr, n, page=0):
        """Halted: n words of memory from addr of `page` (results programs STOREd, for example)."""
        self._start(addr, page=page)
        self._set(self.LOAD, 0)
        return self.read(n)

    def load_hex(self, path, page=0):
        with open(path) as f:
            self.load([int(l.split()[0], 16) for l in f if l.strip() and not l.startswith("//")], page=page)

    def config(self, reg, value):
        self._start(reg, config=1)
        self._send(0)
        self._send(value & 0xFF)
        self._set(self.LOAD, 0)

    def run(self, resume=0, view=0, reg=0, core=0):
        """Release HALT. The debug view (ui[5:4]), register / status page (ui[2:0]) and core
        (ui[3]) apply once running; ui[3] is first read as RESUME when HALT falls."""
        self.b.uio_drive(False)
        self._ui(self.HALT | (view << 4) | (self.RESUME if resume else 0) | (reg & 7))
        self._set(self.HALT, 0)
        self._ui((view << 4) | (self.RESUME if core else 0) | (reg & 7))

    def view(self, view, reg=0, core=0):
        self._ui((view << 4) | (0x08 if core else 0) | (reg & 7))
        return self.b.uo()

    # ---- demos ----
    def demo_uart_bridge(self):
        """Full-duplex UART bridge: RX on uio[1] (core 0), TX on uio[4] (core 1), 115200 8N1."""
        self.halt()
        self.load_hex("uart_full_duplex_rx.hex")
        self.load_hex("uart_full_duplex_tx.hex", page=1)
        self.config(0x01, 0x10)            # pin 4 to core 1
        self.config(0x00, 0x03)            # both cores
        self.run(view=3, reg=1)            # status page 1: queue counts

    def demo_usb(self, pid=0xC3, payload=(0xFC, 0xFF, 0x48), packet_hex=None):
        """Low-speed USB transmit on uio[0] (D+) and uio[1] (D-). Load core 1 with a packet
        program (usb_packet.py writes one for any payload: assemble it on the PC, copy the hex)."""
        self.halt()
        self.load_hex("usb_ls_tx.hex")
        self.load_hex(packet_hex or "usb_ls_packet.hex", page=1)
        self.config(0x01, 0x00)            # all pins to core 0 (the line coder)
        self.config(0x00, 0x03)
        self.run()

    def demo_ds18b20(self):
        """DS18B20 on uio[0] (4.7 kOhm pull-up to 3.3 V): runs ds18b20_temp.hex, which measures
        over and over; call ds18b20_read() whenever you want a reading."""
        self.run_one("ds18b20_temp")

    def ds18b20_read(self):
        """The last scratchpad the program stored (results(): core 0 halts briefly). Degrees C,
        or None (no presence pulse, or a bad CRC)."""
        mem = self.results(10)
        if mem[9]:
            return None
        return ds18b20_celsius(mem[:9])

    def demo_uart_upper(self):
        """Full-duplex echo in upper case: RX on uio[1] (core 0), TX on uio[0] (core 1)."""
        self.halt()
        self.load_hex("uart_full_duplex_rx.hex")
        self.load_hex("uart_upper_tx.hex", page=1)
        self.config(0x01, 0x01)            # pin 0 to core 1
        self.config(0x00, 0x03)
        self.run(view=3, reg=1)

    def run_one(self, name):
        """Halt, load name.hex on core 0 alone, run."""
        self.halt()
        self.config(0x00, 0x01)
        self.config(0x01, 0x00)
        self.load_hex(name + ".hex")
        self.run()

    def results(self, n, addr=0xF0):
        """Halt core 0 alone (nibble mode: uio is not driven, so a wired device is never fought),
        read n result bytes a program stored from addr, resume."""
        self.halt(core=0)
        mem = [w & 0xFF for w in self.read_mem(addr, n)]
        self.run(resume=1)
        return mem

    # ---- bring-up and tour ----
    def check_all(self, names=None, files=True):
        """No wiring needed. Loads every example with readback (files=False: skip), then runs the
        built-in self-test on both cores and compares R1-R7. Returns the list of failures."""
        bad = []
        self.halt()
        for name in (names if names is not None else ALL_HEX) if files else []:
            try:
                self.load_hex(name + ".hex")
            except Exception as e:          # readback mismatch or missing file
                bad.append((name, str(e)))
        self.halt()
        self.load(SELFTEST)
        self.load(SELFTEST, page=1)
        self.config(0x01, 0x00)
        self.config(0x00, 0x03)
        self.run()
        for core in (0, 1):
            for r, v in SELFTEST_REGS.items():
                got = self.view(1, reg=r, core=core)
                if got != v:
                    bad.append(("selftest core %d R%d" % (core, r), "got %02X, expected %02X" % (got, v)))
        print("check_all:", "OK" if not bad else bad)
        return bad

    def tour(self):
        """Every demo in turn: shows the wiring, waits for Enter, runs it, waits, shows results."""
        steps = [
            ("UART TX: 'H' forever", "uio[0] -> adapter RX, 115200 8N1", lambda: self.run_one("test_program"), None),
            ("UART echo", "adapter TX -> uio[1], RX <- uio[0]", lambda: self.run_one("uart_echo"), None),
            ("UART bridge, 2 cores", "adapter TX -> uio[1], RX <- uio[4]", self.demo_uart_bridge, None),
            ("UART echo in upper case, 2 cores", "adapter TX -> uio[1], RX <- uio[0]", self.demo_uart_upper, None),
            ("SPI flash ID", "uio[0] MOSI, [1] SCK, [2] MISO, [3] CS", lambda: self.run_one("spi_4wire"),
             lambda: [self.view(1, reg=r) for r in (2, 3)]),
            ("I2C write + read 0x50", "uio[0] SDA, [1] SCL, pull-ups", lambda: self.run_one("i2c_rw"), None),
            ("PS/2 keyboard (press keys)", "uio[0] DATA, [1] CLK, level shifter", lambda: self.run_one("ps2_rx"),
             lambda: self.results(8)),
            ("SWD DPIDR", "uio[0] SWDIO, [1] SWCLK, GND", lambda: self.run_one("swd_read"),
             lambda: self.results(2)),
            ("USB low-speed packet, 2 cores", "analyser on uio[0] D+, [1] D-", self.demo_usb, None),
            ("WS2812 LEDs", "uio[0] -> DIN", lambda: self.run_one("ws2812"), None),
            ("1-Wire ROM", "uio[0] DQ, 4.7k to 3.3 V", lambda: self.run_one("onewire_rom"),
             lambda: self.results(9)),
            ("DS18B20 temperature", "uio[0] DQ, 4.7k to 3.3 V", self.demo_ds18b20, self.ds18b20_read),
            ("NEC IR (press a key)", "IR receiver -> uio[0]", lambda: self.run_one("nec_ir"),
             lambda: self.results(3)),
        ]
        for title, wiring, start, result in steps:
            a = input("\n%s\n  wiring: %s\n  Enter to run, s to skip, q to quit: " % (title, wiring))
            if a == "q":
                break
            if a == "s":
                continue
            start()
            input("  running; Enter when done ")
            if result:
                print("  result:", result())
        self.halt()

    def usb_send(self, packet_hex):
        """Send another packet: reload only core 1; core 0 keeps running and sends it at once."""
        self.halt(core=1)
        self.load_hex(packet_hex, page=1)
        self.run(core=0)
