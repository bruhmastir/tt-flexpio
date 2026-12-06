# FlexPIO host for the Tiny Tapeout demo board (RP2350, MicroPython).
#
# Copy this file and the .hex files you need to the board, then in the REPL:
#     import flexpio_host as f
#     fp = f.FlexPIO()
#     fp.load_hex("uart_echo.hex"); fp.run()             # one core
#     fp.demo_uart_bridge()                              # both cores
#
# Everything board-specific is in the Board class below; it follows the Tiny Tapeout MicroPython
# SDK (ttboard). If your SDK version names things differently, change only that class.
# The protocol itself is the one the cocotb tests use (test/test.py, class Host): see docs/info.md.

import time

PROJECT = "tt_um_bruhmastir_flexpio"
CLOCK_HZ = 60_000_000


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
        self.config(0x00, 0x03)
        self.run()

    def usb_send(self, packet_hex):
        """Send another packet: reload only core 1; core 0 keeps running and sends it at once."""
        self.halt(core=1)
        self.load_hex(packet_hex, page=1)
        self.run(core=0)
