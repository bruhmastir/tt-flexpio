# FlexPIO v3 host for the Tiny Tapeout demo board (RP2350, MicroPython).
#
# Copy this file and the .hex files you need to the board, then in the REPL:
#     import flexpio_host as f
#     fp = f.FlexPIO()
#     fp.check_all()                      # first thing on new silicon: ID, memories, self-test; no wiring
#     fp.run_one("uart_echo")             # one example on core 0
#     fp.uart_send("Hello")               # uart_tx_host.hex: text from the host, no reload
#     fp.tour()                           # every demo, one after another
#
# The chip is driven through its SPI host port (docs/design-notes.md, v3 "Host port"):
#     ui[7] CS_N, ui[6] SCK, ui[5] SDI (host to chip), uo[7] SDO (chip to host)
# ui[4:0] stay free for the cores. This script bit-bangs SPI mode 0 through the ttboard SDK's
# ui_in / uo_out, which is slow (tens of kHz) but needs nothing board-specific. Everything
# board-specific is in the Board class; if your SDK version names things differently, change only it.
# The same commands are used by the cocotb tests (test/test.py, class Host).

import time

PROJECT = "tt_um_bruhmastir_flexpio"
CLOCK_HZ = 60_000_000

# test/assembling/selftest.asm, run on each core by check_all (test_host_script checks these words)
SELFTEST = [0x80081234, 0x80100F0F, 0x88189000, 0x88209004, 0x8C288016, 0x8830800A, 0xC400000E,
            0x80400005, 0x80480000, 0x8C4C8030, 0xDC100009, 0xD822400D, 0x8048DEAD, 0xC000000D,
            0x54087FC8, 0x50387FE0, 0xC8000000]
SELFTEST_REGS = {1: 0x1234, 2: 0x0F0F, 3: 0x2143, 4: 0x1D3B, 5: 0x091A, 6: 0x3412, 7: 0x0012, 8: 0, 9: 0x000F}
SELFTEST_PARK = 13

# Every example program (check_all loads each one; tools/board/bringup.py checks the memories with READ_IMEM)
ALL_HEX = ["test_program", "uart_echo", "uart_tx_host", "uart_full_duplex_rx", "uart_full_duplex_tx",
           "uart_upper_tx", "spi_4wire", "spi_read", "spi_modes", "i2c_rw", "ps2_rx", "swd_read",
           "usb_ls_tx", "usb_ls_packet", "ws2812", "onewire_rom", "ds18b20_temp", "nec_ir", "selftest"]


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
    """Temperature in degrees C from the 9 scratchpad bytes, or None if the CRC is wrong."""
    if crc8_maxim(scratch[:8]) != scratch[8]:
        return None
    raw = scratch[0] | (scratch[1] << 8)
    if raw & 0x8000:
        raw -= 0x10000
    return raw / 16


class Board:
    """The project's pins through the ttboard SDK."""

    def __init__(self):
        from ttboard.demoboard import DemoBoard
        from ttboard.mode import RPMode
        self.tt = DemoBoard.get()
        self.tt.mode = RPMode.ASIC_RP_CONTROL     # the RP2350 drives ui_in
        getattr(self.tt.shuttle, PROJECT).enable()
        self.tt.clock_project_PWM(CLOCK_HZ)
        self.tt.uio_oe_pico.value = 0x00          # never drive uio: it belongs to the cores

    def ui(self, v):
        self.tt.ui_in.value = v

    def uo(self):
        return int(self.tt.uo_out.value)


class FlexPIO:
    CS, SCK, SDI = 0x80, 0x40, 0x20

    def __init__(self, board=None):
        self.b = board or Board()
        self.lines = self.CS          # CS_N high, SCK low; ui[4:0] = cores' inputs (set_inputs)
        self.b.ui(self.lines)

    # ---- SPI ----
    def set_inputs(self, v):
        """The cores' inputs ui[4:0]."""
        self.lines = (self.lines & 0xE0) | (v & 0x1F)
        self.b.ui(self.lines)

    def _byte(self, v):
        r = 0
        for i in range(7, -1, -1):
            self.lines = (self.lines & ~(self.SDI | self.SCK)) | (self.SDI if (v >> i) & 1 else 0)
            self.b.ui(self.lines)
            r = (r << 1) | (self.b.uo() >> 7)           # SDO is stable before the rising edge
            self.lines |= self.SCK
            self.b.ui(self.lines)
        self.lines &= ~self.SCK
        self.b.ui(self.lines)
        return r

    def xfer(self, out, n_in=0, marker=False, max_wait=64):
        """One transaction. Returns (status byte, n_in bytes). marker: skip wait bytes to 0x01."""
        self.lines &= ~self.CS
        self.b.ui(self.lines)
        status = None
        for i, v in enumerate(out):
            r = self._byte(v)
            if i == 0:
                status = r
        if marker:
            for _ in range(max_wait):
                r = self._byte(0)
                if r == 0x01:
                    break
                if r != 0x00:
                    raise IOError("bad wait byte %02X" % r)
            else:
                raise IOError("no marker")
        data = [self._byte(0) for _ in range(n_in)]
        self.lines |= self.CS
        self.b.ui(self.lines)
        return status, data

    # ---- commands ----
    def id(self):
        return self.xfer([0x9F], 4)[1]

    def status(self):
        """bits 1:0 halted cores, bit 7 a sticky flag is set."""
        return self.xfer([0x00])[0]

    def write_imem(self, core, addr, words):
        b = [0x02, core, addr >> 8, addr & 0xFF]
        for w in words:
            b += [(w >> 24) & 0xFF, (w >> 16) & 0xFF, (w >> 8) & 0xFF, w & 0xFF]
        self.xfer(b)

    def write_dmem(self, addr, data):
        self.xfer([0x12, addr >> 8, addr & 0xFF] + list(data))

    def read_dmem(self, addr, n):
        return self.xfer([0x13, addr >> 8, addr & 0xFF], n, marker=True)[1]

    def read_imem(self, core, addr, n):
        """READ_IMEM: n instruction words of one core from addr (works while the core runs)."""
        b = self.xfer([0x03, core, addr >> 8, addr & 0xFF], 4 * n, marker=True)[1]
        return [(b[4 * i] << 24) | (b[4 * i + 1] << 16) | (b[4 * i + 2] << 8) | b[4 * i + 3] for i in range(n)]

    def step(self, mask=1):
        """STEP: each halted core in mask runs one instruction."""
        self.xfer([0x33, mask])

    def push(self, core, data):
        """PUSH: bytes into the core's host-to-core FIFO (8 deep; a byte that finds it full is
        dropped and sets HOST_OVERRUN, flag bit 7)."""
        self.xfer([0x40, core] + list(data))

    def pop(self, core, n=8):
        """POP: up to n bytes from the core's core-to-host FIFO (never waits)."""
        _, b = self.xfer([0x41, core, n], 1 + n)
        return b[1:1 + b[0]]

    def status4(self):
        """STATUS: [halted mask, IRQ flags (cleared by this read), FIFO levels {core 1, core 0},
        sticky flags]."""
        return self.xfer([0x60], 4)[1]

    def irq(self):
        """The IRQ pin: uo[7] while CS_N is high (config 0x09 picks the sources)."""
        return self.b.uo() >> 7

    def write_cfg(self, reg, data):
        self.xfer([0x22, reg] + list(data))

    def read_cfg(self, reg, n=1):
        return self.xfer([0x23, reg], n)[1]

    def halt(self, mask=3):
        self.xfer([0x30, mask])

    def run(self, mask=3):
        self.xfer([0x31, mask])

    def restart(self, mask=3):
        self.xfer([0x32, mask])

    def peek(self, core):
        b = self.xfer([0x50, core], 41)[1]
        return {"pc": (b[0] << 8) | b[1], "regs": [(b[2 + 2 * i] << 8) | b[3 + 2 * i] for i in range(16)],
                "status": b[34:38], "pins": b[38:41]}

    def flags(self):
        """Sticky flags (config 0x06): per core c bit 3c collision, 3c+1 pin fault; bit 7 host overrun."""
        return self.read_cfg(0x06)[0]

    def clear_flags(self):
        self.write_cfg(0x06, [0xFF])

    def give_pins(self, uio_owner=0x00, uio_free=0xFF, uo_owner=0x00, uo_free=0x7F):
        """Set every pin's owner and free bit (config 0x00-0x03; bit i = pin i, owner 0/1 = core)."""
        self.write_cfg(0x00, [uio_owner, uio_free, uo_owner, uo_free])

    def load_hex(self, core, path):
        with open(path) as f:
            words = [int(l, 16) for l in f.read().split()]
        self.write_imem(core, 0, words)
        return words

    def run_one(self, name, core=0):
        """Halt both cores, free every pin, load name.hex on one core and start it."""
        self.halt()
        self.give_pins()
        self.load_hex(core, name + ".hex")
        self.restart(1 << core)

    def run_two(self, name0, name1):
        self.halt()
        self.give_pins()
        self.load_hex(0, name0 + ".hex")
        self.load_hex(1, name1 + ".hex")
        self.restart(3)

    def _word(self, addr):
        b = self.read_dmem(addr, 2)
        return b[0] | (b[1] << 8)

    # ---- demos that use the data memory (the core keeps running) ----
    def uart_send(self, text, timeout_ms=2000):
        """uart_tx_host.hex must be running: send text (str or bytes) at 115200 on uio[0]."""
        data = text.encode() if isinstance(text, str) else bytes(text)
        for i in range(0, len(data), 1000):
            part = data[i:i + 1000]
            self.write_dmem(2, part)
            self.write_dmem(0, [len(part) & 0xFF, len(part) >> 8])
            t = 0
            while self._word(0) and t < timeout_ms:
                time.sleep_ms(10)
                t += 10

    def uart_received(self, n):
        """uart_echo.hex: the last bytes it received (its ring buffer at 0x300)."""
        return self.read_dmem(0x300, n)

    def usb_send(self, pid=0xC3, payload=(0xFC, 0xFF, 0x48)):
        """usb_ls_tx.hex on core 0 and usb_ls_packet.hex on core 1 must be running (demo_usb)."""
        payload = list(payload)
        self.write_dmem(2, [pid, len(payload)] + payload)
        self.write_dmem(0, [1, 0])

    def demo_usb(self):
        self.run_two("usb_ls_tx", "usb_ls_packet")
        self.write_dmem(0, [0, 0])
        self.usb_send()

    def ws2812(self, grb_bytes):
        """ws2812.hex must be running: set the LED colours (3 bytes per LED, G R B)."""
        b = list(grb_bytes)
        self.write_dmem(2, b)
        self.write_dmem(0, [len(b) & 0xFF, len(b) >> 8])

    def demo_ws2812(self):
        self.write_dmem(0, [0, 0])
        self.run_one("ws2812")
        self.ws2812([0x10, 0x00, 0x00, 0x00, 0x10, 0x00, 0x00, 0x00, 0x10])

    def ds18b20_read(self):
        """ds18b20_temp.hex running: the last reading in degrees C, or None (no device, bad CRC)."""
        mem = self.read_dmem(0x100, 10)
        if mem[9]:
            return None
        return ds18b20_celsius(mem[:9])

    def ps2_keys(self):
        """ps2_rx.hex running: every frame received so far, as (errors, byte)."""
        n = self._word(0x100)
        b = self.read_dmem(0x102, 2 * n) if n else []
        return [(b[i + 1], b[i]) for i in range(0, len(b), 2)]

    def nec_last(self):
        """nec_ir.hex running: (errors, command, address, frames decoded)."""
        b = self.read_dmem(0x100, 6)
        return (b[1], b[0], b[2] | (b[3] << 8), b[4] | (b[5] << 8))

    def onewire_rom(self):
        b = self.read_dmem(0x100, 9)
        return None if b[8] else b[:8]

    def swd_dpidr(self):
        b = self.read_dmem(0x100, 4)
        return b[0] | (b[1] << 8) | (b[2] << 16) | (b[3] << 24)

    # ---- bring-up and tour ----
    def check_all(self, names=None, files=True):
        """No wiring needed. Checks the ID, a data-memory write/read, loads every example (files=False:
        skip), and runs the self-test on each core. Returns the list of failures."""
        bad = []
        if self.id() != [0x46, 0x58, 3, 1]:
            bad.append(("ID", self.id()))
        self.halt()
        pattern = [(37 * i + 11) & 0xFF for i in range(64)]
        self.write_dmem(0x380, pattern)
        if self.read_dmem(0x380, 64) != pattern:
            bad.append(("data memory", "readback mismatch"))
        for name in (names if names is not None else ALL_HEX) if files else []:
            try:
                self.load_hex(0, name + ".hex")
            except Exception as e:
                bad.append((name, str(e)))
        self.give_pins()
        self.clear_flags()
        for core in (0, 1):
            self.write_imem(core, 0, SELFTEST)
            self.restart(1 << core)
            for _ in range(50):
                p = self.peek(core)
                if p["pc"] == SELFTEST_PARK:
                    break
            for r, v in SELFTEST_REGS.items():
                if p["regs"][r] != v:
                    bad.append(("selftest core %d R%d" % (core, r), "got %04X, expected %04X" % (p["regs"][r], v)))
            self.halt(1 << core)
        if self.flags():
            bad.append(("flags", "%02X" % self.flags()))
        print("check_all:", "OK" if not bad else bad)
        return bad

    def tour(self):
        """Every demo in turn: shows the wiring, waits for Enter, runs it, waits, shows results."""
        steps = [
            ("UART TX: 'H' forever", "uio[0] -> adapter RX, 115200 8N1", lambda: self.run_one("test_program"), None),
            ("UART text from the host", "uio[0] -> adapter RX", lambda: (self.write_dmem(0, [0, 0]), self.run_one("uart_tx_host"),
                                                                       self.uart_send("Hello from FlexPIO v3\r\n")), None),
            ("UART echo", "adapter TX -> uio[1], RX <- uio[0]", lambda: self.run_one("uart_echo"),
             lambda: self.uart_received(16)),
            ("UART bridge, 2 cores", "adapter TX -> uio[1], RX <- uio[4]",
             lambda: self.run_two("uart_full_duplex_rx", "uart_full_duplex_tx"), None),
            ("UART echo in upper case, 2 cores", "adapter TX -> uio[1], RX <- uio[0]",
             lambda: self.run_two("uart_full_duplex_rx", "uart_upper_tx"), None),
            ("SPI flash ID", "uio[0] MOSI, [1] SCK, [2] MISO, [3] CS", lambda: self.run_one("spi_4wire"),
             lambda: self.peek(0)["regs"][2:4]),
            ("I2C write + read 0x50", "uio[0] SDA, [1] SCL, pull-ups", lambda: self.run_one("i2c_rw"),
             lambda: self.peek(0)["regs"][1]),
            ("PS/2 keyboard (press keys)", "uio[0] DATA, [1] CLK, level shifter",
             lambda: (self.write_dmem(0x100, [0, 0]), self.run_one("ps2_rx")), self.ps2_keys),
            ("SWD DPIDR", "uio[0] SWDIO, [1] SWCLK, GND", lambda: self.run_one("swd_read"), self.swd_dpidr),
            ("USB low-speed packets, 2 cores", "analyser on uio[0] D+, [1] D-", self.demo_usb, None),
            ("WS2812 LEDs", "uio[0] -> DIN", self.demo_ws2812, None),
            ("1-Wire ROM", "uio[0] DQ, 4.7k to 3.3 V", lambda: self.run_one("onewire_rom"), self.onewire_rom),
            ("DS18B20 temperature", "uio[0] DQ, 4.7k to 3.3 V", lambda: self.run_one("ds18b20_temp"), self.ds18b20_read),
            ("NEC IR (press a key)", "IR receiver -> uio[0]", lambda: self.run_one("nec_ir"), self.nec_last),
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
