# SPDX-FileCopyrightText: © 2024 Tiny Tapeout
# SPDX-License-Identifier: Apache-2.0
#
# FlexPIO cocotb tests. They use ONLY the top-level pins (ui_in, uo_out, uio_*), never internal
# signal names, so the same tests run on the RTL and on the gate-level netlist (GATES=yes).
#
# Ported from the Verilog testbenches in test/<name>/tb_<name>.v (loader, debug, serial).
#
# Pins (v2): ui_in[7] HALT; ui_in[6] STROBE while halted (toggle per byte), halt mode when HALT rises;
#       ui_in[5] LOAD and ui_in[4] CONFIG while halted, debug view [5:4] while running;
#       ui_in[3] RESUME (read when HALT falls), debug core select while running;
#       ui_in[2:0] register number while running, core number when HALT rises (one-core mode)
#       uo_out: debug view while running, readback byte while halted

import os
import re
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, Timer

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "assembling"))
from assembler import assemble  # noqa: E402

ASM_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "assembling")


def assemble_file(name):
    with open(os.path.join(ASM_DIR, name)) as f:
        return assemble(f.read())

SETTLE = 5  # inputs pass 2 sync flops + 1 edge flop, plus the registered memory read: give every change 5 clocks to land

V_PC, V_REG, V_PINS, V_STATUS = 0, 1, 2, 3


class Host:
    """Drives the chip the way the external host (e.g. the RP2040 on the TT demo board) would."""

    def __init__(self, dut):
        self.dut = dut
        self.ui = 0
        self.dbg_core = 0
        self.nibble = False   # one-core halt: loader bytes go as two nibbles on ui[3:0]
        self.uio = 0
        self.cyc = 0
        self.errors = 0
        self.checks = 0

    # ---- clock and pins ----
    async def clks(self, n=1):
        """Wait n rising edges, then 1 ns more so reads see the settled values."""
        await ClockCycles(self.dut.clk, n)
        await Timer(1, unit="ns")
        self.cyc += n

    def _set_ui_bit(self, bit, v):
        self.ui = (self.ui | (1 << bit)) if v else (self.ui & ~(1 << bit))
        self.dut.ui_in.value = self.ui

    def set_uio(self, value):
        self.uio = value & 0xFF
        self.dut.uio_in.value = self.uio

    def set_uio_bit(self, bit, v):
        self.set_uio((self.uio | (1 << bit)) if v else (self.uio & ~(1 << bit)))

    def uo(self):
        v = self.dut.uo_out.value
        return v.to_unsigned() if v.is_resolvable else None

    def pad(self):
        """What the pads show: 8 chars, MSB first; 'z' where the chip does not drive."""
        oe = str(self.dut.uio_oe.value)
        out = str(self.dut.uio_out.value)
        return "".join(o if e == "1" else "z" for e, o in zip(oe, out))

    def pad_bit(self, i):
        return self.pad()[7 - i]

    # ---- host protocol ----
    async def reset(self):
        self.dut.ena.value = 1
        self.ui = 0
        self.dbg_core = 0   # core shown by the debug view while running (ui[3])
        self.dut.ui_in.value = 0
        self.set_uio(0)
        self.dut.rst_n.value = 0
        await self.clks(5)
        self.dut.rst_n.value = 1
        await self.clks(2)

    async def set_halt(self, v, core=None):
        """HALT (ui[7]). When HALT rises the chip samples the halt mode (ui[6], shared with STROBE)
        and the core number (ui[2:0]): core=None halts every core, core=n halts only core n."""
        if v:
            self.nibble = core is not None
            self._set_ui_bit(6, core is not None)
            if core is not None:
                self.ui = (self.ui & ~0x07) | (core & 7)
                self.dut.ui_in.value = self.ui
            await self.clks(SETTLE)
        self._set_ui_bit(7, v)
        if v:
            await self.clks(SETTLE)
        else:
            # ui[3] was RESUME, read when HALT falls; it goes through the same sync flops as HALT,
            # so changing it one clock later is safe. While running it selects the core the debug
            # view shows, so put it back on the watched core.
            await self.clks(1)
            self._set_ui_bit(3, self.dbg_core)
            await self.clks(SETTLE - 1)

    async def set_load(self, v, config=0, page=0):
        """LOAD (ui[5]). When LOAD rises the chip latches CONFIG (ui[4]): 1 = config registers,
        0 = program memory, and the memory page (ui[0], step 11: 0 = words 0-255, 1 = 256-511).
        Both pins have other uses, so set them explicitly before LOAD rises. ui[5] is also a
        debug-view bit: if a view left it high, drop it first so LOAD really rises."""
        if v:
            if (self.ui >> 5) & 1:
                self._set_ui_bit(5, 0)
                await self.clks(SETTLE)
            self._set_ui_bit(4, config)
            self._set_ui_bit(0, page)
            await self.clks(SETTLE)
        self._set_ui_bit(5, v)
        await self.clks(SETTLE)

    def set_resume(self, v):
        self._set_ui_bit(3, v)  # RESUME = ui[3], only sampled when HALT falls

    async def set_view(self, view, reg=0):
        self.ui = (self.ui & ~0x37) | ((view & 3) << 4) | (reg & 7)   # ui[5:4] view, ui[2:0] reg
        self.dut.ui_in.value = self.ui
        await self.clks(SETTLE)

    async def _nibble_strobe(self, n):
        self.ui = (self.ui & ~0x0F) | (n & 0x0F)
        self.dut.ui_in.value = self.ui
        self._set_ui_bit(6, not (self.ui >> 6) & 1)
        await self.clks(SETTLE)

    async def send_byte(self, b):
        if self.nibble:   # one-core halt: high nibble, then low nibble on ui[3:0]; uio untouched
            await self._nibble_strobe(b >> 4)
            await self._nibble_strobe(b & 0x0F)
            return
        self.set_uio(b)
        self._set_ui_bit(6, not (self.ui >> 6) & 1)
        await self.clks(SETTLE)

    async def send_word(self, w):
        await self.send_byte(w >> 8)
        await self.send_byte(w & 0xFF)

    async def read_byte(self):
        b = self.uo()
        for _ in range(2 if self.nibble else 1):   # nibble mode: the byte advances every 2 strobes
            self._set_ui_bit(6, not (self.ui >> 6) & 1)
            await self.clks(SETTLE)
        return b

    async def read_word(self):
        hi = await self.read_byte()
        lo = await self.read_byte()
        return None if hi is None or lo is None else (hi << 8) | lo

    async def load(self, prog, addr=0, verify=True, page=0):
        """Halted: load prog at addr of `page`, then (optionally) read it back and check it."""
        await self.set_load(1, page=page)
        await self.send_byte(addr)
        for w in prog:
            await self.send_word(w)
        await self.set_load(0)
        if verify:
            for w in prog:
                self.check(f"readback @{addr:02x}", await self.read_word(), w, 16)

    async def write_config(self, reg, value, expect=None):
        """Halted: write config register `reg` (value = low byte), then read it back and check it
        equals `expect` (default: the value; 0x04, the sticky flags, is write-1-to-clear)."""
        await self.set_load(1, config=1)
        await self.send_byte(reg)
        await self.send_word(value & 0xFF)
        await self.set_load(0)
        exp = (value if expect is None else expect) & 0xFF
        self.check(f"config readback @{reg:02x}", await self.read_word(), exp, 16)

    async def read_config(self, reg):
        """Halted: read config register `reg` (shown as {00, value})."""
        await self.set_load(1, config=1)
        await self.send_byte(reg)
        await self.set_load(0)
        return await self.read_word()

    async def read_mem(self, addr, n=1, page=0):
        """Halted: read n words of instruction memory from addr of `page`."""
        await self.set_load(1, page=page)
        await self.send_byte(addr)
        await self.set_load(0)
        return [await self.read_word() for _ in range(n)]

    async def run(self, view=V_PC, reg=0, resume=0):
        """Pick the debug view while still halted, then release HALT."""
        await self.set_view(view, reg)
        self.set_resume(resume)
        await self.set_halt(0)

    async def wait_for(self, cond, limit, what):
        """Poll once per clock until cond() is true. Returns the number of clocks waited."""
        for n in range(limit):
            if cond():
                return n
            await self.clks(1)
        raise AssertionError(f"timeout after {limit} clocks waiting for {what}")

    def busy(self):
        v = self.uo()
        return v is not None and (v >> 5) & 1 == 1

    # ---- checking ----
    def check(self, name, got, expected, width=8):
        self.checks += 1
        digits = width // 4
        if got == expected:
            self.dut._log.info(f"PASS  {name}: {got:0{digits}x}")
        else:
            g = "x" if got is None else f"{got:0{digits}x}"
            self.dut._log.error(f"FAIL  {name}: got {g}, expected {expected:0{digits}x}")
            self.errors += 1

    def check_pad(self, name, expected):
        self.checks += 1
        got = self.pad()
        if got == expected:
            self.dut._log.info(f"PASS  {name}: pad={got}")
        else:
            self.dut._log.error(f"FAIL  {name}: pad={got}, expected {expected}")
            self.errors += 1

    def summary(self):
        self.dut._log.info(f"--- {self.checks} checks, {self.errors} failed")
        assert self.errors == 0, f"{self.errors} check(s) failed"


async def start(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    h = Host(dut)
    await h.reset()
    return h


# --------------------------------------------------------------------------------------------------
# Loader: load, read back, non-zero start address, address-only load, pads released while halted,
# run, halt + RESUME = 1 (continue), halt + RESUME = 0 (restart). Ported from tb_loader.v.
# --------------------------------------------------------------------------------------------------
PROG_LOADER_A = [
    0x84A5,  # 0: LDI  R4, A5
    0x810F,  # 1: LDI  R1, 0F
    0x2884,  # 2: OUT_P R4, R1     pins 3:0 = 0101
    0x4BFF,  # 3: DELAY 1023       1024 cycles in total
    0x845A,  # 4: LDI  R4, 5A
    0x2884,  # 5: OUT_P R4, R1     pins 3:0 = 1010
    0xD006,  # 6: JMP  6
]
PROG_LOADER_B = [0x1234, 0xABCD, 0xBEEF]  # at 0x40, never executed


@cocotb.test()
async def test_loader(dut):
    h = await start(dut)

    dut._log.info("--- load program A at 0, read back")
    await h.set_halt(1)
    await h.load(PROG_LOADER_A, 0x00)

    dut._log.info("--- load program B at 0x40, read back")
    await h.load(PROG_LOADER_B, 0x40)

    dut._log.info("--- address-only load: program A must be intact")
    await h.set_load(1)
    await h.send_byte(0x00)
    await h.set_load(0)
    for w in PROG_LOADER_A:
        h.check("A still intact", await h.read_word(), w, 16)

    h.check_pad("halted: all pins released", "zzzzzzzz")

    dut._log.info("--- run from 0")
    await h.run(V_PC, resume=0)
    await h.clks(20)
    h.check_pad("running, first OUT_P", "zzzz0101")

    dut._log.info("--- halt late in the DELAY, RESUME = 1 (continue)")
    await h.clks(880)
    await h.set_halt(1)
    h.check_pad("halted mid-run: pins released", "zzzzzzzz")
    await h.clks(50)
    h.set_resume(1)
    await h.set_halt(0)
    h.check_pad("released: pins restored", "zzzz0101")
    await h.clks(300)
    h.check_pad("continued: second OUT_P reached", "zzzz1010")

    dut._log.info("--- halt, RESUME = 0 (restart from 0)")
    await h.set_halt(1)
    h.set_resume(0)
    await h.set_halt(0)
    await h.clks(300)
    h.check_pad("restarted: back at first OUT_P", "zzzz0101")
    await h.clks(1000)
    h.check_pad("restarted: DELAY done again", "zzzz1010")

    h.summary()


# --------------------------------------------------------------------------------------------------
# Debug views + ALU + CALL/RET + halt not repeating side effects. Ported from tb_debug.v.
# --------------------------------------------------------------------------------------------------
PROG_DEBUG = [
    0x8105,  #  0: LDI  R1, 05
    0x8203,  #  1: LDI  R2, 03
    0xA328,  #  2: ADD  R3, R1, R2   08
    0xAC28,  #  3: SUB  R4, R1, R2   02
    0xB528,  #  4: AND  R5, R1, R2   01
    0xBE28,  #  5: OR   R6, R1, R2   07
    0x9728,  #  6: XOR  R7, R1, R2   06
    0xC00A,  #  7: CALL 10           depth 1, returns to 8
    0xD008,  #  8: JMP  8            park
    0x9F20,  #  9: NOT  R7, R1       never reached (R7 would become FA)
    0xC00C,  # 10: CALL 12           depth 2, returns to 11
    0xC800,  # 11: RET               back to 8
    0x4BFF,  # 12: DELAY 1023        sample PC / status here
    0xC800,  # 13: RET               back to 11
]
DEBUG_REGS = [0x00, 0x05, 0x03, 0x08, 0x02, 0x01, 0x07, 0x06]


@cocotb.test()
async def test_debug_views(dut):
    h = await start(dut)

    await h.set_halt(1)
    await h.load(PROG_DEBUG)

    dut._log.info("--- inside the DELAY at 12, two CALLs deep")
    await h.run(V_PC)
    await h.clks(100)
    h.check("PC view: at 12 (full 8-bit PC; stall flags are in the status view)", h.uo(), 12)
    await h.set_view(V_STATUS)
    h.check("status: DELAY stall, depth 2", h.uo(), 0b1000_1000)

    dut._log.info("--- after the DELAY and both RETs: parked at 8")
    await h.clks(1100)
    h.check("status: no stall, depth 0", h.uo(), 0x00)
    await h.set_view(V_PC)
    h.check("PC view: running at 8", h.uo(), 8)

    dut._log.info("--- register view")
    for r, expected in enumerate(DEBUG_REGS):
        await h.set_view(V_REG, r)
        h.check(f"R{r}", h.uo(), expected)

    dut._log.info("--- pin view")
    h.set_uio(0x3C)
    await h.set_view(V_PINS)
    h.check("pin view 3C", h.uo(), 0x3C)
    h.set_uio(0xA5)
    await h.clks(SETTLE)
    h.check("pin view A5", h.uo(), 0xA5)

    dut._log.info("--- halting switches uo_out back to readback")
    # LOAD (= view bit 1) is already 1 from the pin view, so halting goes straight into load mode
    await h.set_halt(1)
    await h.send_byte(12)
    h.check("halted: readback mem[12] high byte", h.uo(), 0x4B)

    h.summary()


# --------------------------------------------------------------------------------------------------
# Halt must not repeat side effects: halting on an ADD for many cycles adds only once.
# (Pin-level version of tb_pins.v.)
# --------------------------------------------------------------------------------------------------
PROG_HALT_ADD = [
    0x810F,  # 0: LDI  R1, 0F
    0x8500,  # 1: LDI  R5, 00
    0x4BFF,  # 2: DELAY 1023        halt in here
    0xA5A4,  # 3: ADD  R5, R5, R1   R5 = 0F, exactly once
    0xD004,  # 4: JMP  4
]


@cocotb.test()
async def test_halt_no_repeat(dut):
    h = await start(dut)
    await h.set_halt(1)
    await h.load(PROG_HALT_ADD)
    await h.run(V_REG, 5)
    await h.clks(500)
    h.check("R5 before the ADD", h.uo(), 0x00)
    # While halted, the decoder sees mem[load_addr] (imem_raddr = halt ? load_addr : pc), not the
    # instruction at the PC. Point the loader at the ADD (address-only load to 3) so that, if halt did
    # not gate side effects, the ADD would run on every halted cycle.
    await h.set_halt(1)
    await h.set_load(1)
    await h.send_byte(3)
    await h.set_load(0)
    h.check("halted: readback shows the ADD high byte", h.uo(), 0xA5)
    await h.clks(100)
    await h.set_view(V_REG, 5)
    h.set_resume(1)
    await h.set_halt(0)
    h.check("R5 unchanged by 100+ halted cycles on the ADD", h.uo(), 0x00)
    await h.clks(1000)
    h.check("R5 = 0F after the ADD runs once", h.uo(), 0x0F)
    h.summary()


# --------------------------------------------------------------------------------------------------
# Serial unit: OUT_S / IN_S / RATE. Ported from tb_serial.v.
# The transfer start is found through the status view: uo_out[5] = serial busy (1 cycle after the unit).
# --------------------------------------------------------------------------------------------------
N = 8
PROG_SERIAL = [
    0x8600,  #  0: LDI   R6, 00
    0x8708,  #  1: LDI   R7, 08
    0x60DC,  #  2: RATE  R6, R7              N = 8
    0x81A5,  #  3: LDI   R1, A5
    0x380B,  #  4: OUT_I pins 0,1,3 = 0      data and clock pins idle low
    0x2100,  #  5: OUT_S R1, pin0, 8, LSB    UART-style
    0x2103,  #  6: OUT_S R1, pin0, 8, MSB+C  SPI mode 0, clock on pin 1
    0x8216,  #  7: LDI   R2, 16
    0x2217,  #  8: OUT_S R2, pin0, 5, MSB+C  10110
    0x1B40,  #  9: IN_S  R3, pin2, 8, LSB    host sends 3C
    0x1C57,  # 10: IN_S  R4, pin2, 5, MSB+C  clock on pin 1 (IN_S clocks pin - 1), host sends 01101
    0xD00B,  # 11: JMP   11
]


async def capture_on_rising(h, data_pin, clk_pin, nbits, limit=2000):
    """SPI master check: sample data_pin each time clk_pin rises (MSB first)."""
    value, prev = 0, h.pad_bit(clk_pin)
    for _ in range(nbits):
        while True:
            await h.clks(1)
            now = h.pad_bit(clk_pin)
            rose = prev == "0" and now == "1"
            prev = now
            if rose:
                break
            limit -= 1
            assert limit > 0, "no SPI clock edge"
        value = (value << 1) | (1 if h.pad_bit(data_pin) == "1" else 0)
    return value


@cocotb.test()
async def test_serial(dut):
    h = await start(dut)
    await h.set_halt(1)
    await h.load(PROG_SERIAL)
    await h.run(V_STATUS)

    dut._log.info("--- OUT_S A5, LSB first, no clock (UART-style)")
    await h.wait_for(h.busy, 200, "OUT_S start")
    t_rise = h.cyc
    await h.clks(3)  # rise + 3 = middle of bit 0
    cap = 0
    for k in range(8):
        cap |= (1 if h.pad_bit(0) == "1" else 0) << k
        h.check("clock pin idle low during unclocked TX", int(h.pad_bit(1) == "1"), 0)
        if k < 7:
            await h.clks(N)
    h.check("UART TX byte", cap, 0xA5)
    await h.wait_for(lambda: not h.busy(), 200, "OUT_S end")
    h.check("busy cycles = 8 x N", h.cyc - t_rise, 8 * N, 16)

    dut._log.info("--- OUT_S A5, MSB first, SPI clock on pin 1")
    h.check("SPI TX byte", await capture_on_rising(h, 0, 1, 8), 0xA5)
    await h.wait_for(lambda: not h.busy(), 200, "SPI TX end")
    await h.clks(1)
    h.check("clock back to idle low", int(h.pad_bit(1) == "1"), 0)

    dut._log.info("--- OUT_S 5 bits (10110), MSB first, clock")
    h.check("SPI TX 5 bits", await capture_on_rising(h, 0, 1, 5), 0x16)

    dut._log.info("--- IN_S 8 bits LSB first (host sends 3C)")
    rx_a = 0x3C
    h.set_uio_bit(2, rx_a & 1)
    await h.wait_for(lambda: not h.busy(), 200, "5-bit TX end")
    await h.wait_for(h.busy, 200, "IN_S start")
    await h.clks(N - 2)  # change each bit 2 cycles before its boundary
    for k in range(1, 8):
        h.set_uio_bit(2, (rx_a >> k) & 1)
        if k < 7:
            await h.clks(N)

    dut._log.info("--- IN_S 5 bits MSB first, clock on pin 1 (host is an SPI mode 0 slave)")
    rx_b = 0b01101
    await h.wait_for(lambda: not h.busy(), 200, "IN_S 8 end")
    h.set_uio_bit(2, (rx_b >> 4) & 1)
    await h.wait_for(h.busy, 200, "IN_S 5 start")
    prev = h.pad_bit(1)
    k, limit = 3, 2000
    while k >= 0:
        limit -= 1
        assert limit > 0, "no falling SCK edges on pin 1 during IN_S"
        await h.clks(1)
        now = h.pad_bit(1)
        if prev == "1" and now == "0":  # slave shifts on the falling edge
            h.set_uio_bit(2, (rx_b >> k) & 1)
            k -= 1
        prev = now
    await h.wait_for(lambda: not h.busy(), 200, "IN_S 5 end")
    await h.clks(4)

    await h.set_view(V_REG, 3)
    h.check("R3 = IN_S LSB 8 bits", h.uo(), 0x3C)
    await h.set_view(V_REG, 4)
    h.check("R4 = IN_S MSB 5 bits", h.uo(), 0x0D)
    await h.set_view(V_PC)
    h.check("parked at 11", h.uo(), 11)

    h.summary()


PROG_SERIAL_SLOW = [
    0x8600,  # 0: LDI R6, 00
    0x8700,  # 1: LDI R7, 00
    0x60DC,  # 2: RATE R6, R7          N = 0 -> 65536 clocks per bit
    0x3801,  # 3: OUT_I pin0 = 0
    0x8101,  # 4: LDI R1, 01
    0x2104,  # 5: OUT_S R1, pin0, 1    one bit
    0xD006,  # 6: JMP 6
]


@cocotb.test()
async def test_serial_slow_halt(dut):
    """N = 0 (65536 clocks per bit), halted 200 cycles mid-bit, continued with RESUME = 1."""
    h = await start(dut)
    await h.set_halt(1)
    await h.load(PROG_SERIAL_SLOW)
    await h.run(V_STATUS)

    await h.wait_for(h.busy, 200, "OUT_S start")
    t_rise = h.cyc
    await h.clks(1000)
    h.check("pin 0 drives the 1 bit", int(h.pad_bit(0) == "1"), 1)
    h.set_resume(1)
    h._set_ui_bit(6, 0)  # all-core halt mode
    await h.clks(SETTLE)
    h._set_ui_bit(7, 1)  # halt for exactly 200 cycles (both edges see the same sync delay)
    await h.clks(100)
    h.check_pad("all pads released while halted", "zzzzzzzz")
    await h.clks(100)
    h._set_ui_bit(7, 0)
    await h.clks(1)
    h._set_ui_bit(3, 0)  # RESUME (synced in step with HALT) back to debug core 0
    await h.clks(7)
    h.check("still busy after resume", int(h.busy()), 1)
    h.check("pin 0 still drives 1", int(h.pad_bit(0) == "1"), 1)

    await h.clks(65536 - 1000 - 200)  # skip most of the bit in one go, then poll
    await h.wait_for(lambda: not h.busy(), 2000, "OUT_S end")
    h.check("busy cycles = 65536 + 200 halted", h.cyc - t_rise, 65536 + 200, 20)
    await h.clks(1)
    h.check("pin 0 back to OUT_I level 0", int(h.pad_bit(0) == "1"), 0)
    h.summary()


# --------------------------------------------------------------------------------------------------
# UART TX: run test/assembling/test_program.asm (115200 baud 8N1 at 60 MHz, sends 'H' forever on pin 0)
# and decode pin 0 the way a real UART receiver would. Times are in clock cycles (60 MHz on the chip).
# --------------------------------------------------------------------------------------------------
UART_BIT = 521          # 60 MHz / 115200 = 520.8 clocks per bit
UART_TOL = 0.02         # a UART link tolerates about 2% total timing error; we demand it per edge


async def uart_capture(h, pin, nbits_total):
    """Record the pin level every clock for nbits_total bit periods after the first start bit.
    Returns (levels list starting at the start-bit falling edge)."""
    await h.wait_for(lambda: h.pad_bit(pin) == "1", 5000, "TX idle high")
    await h.wait_for(lambda: h.pad_bit(pin) == "0", 5000, "first start bit")
    levels = []
    for _ in range(nbits_total * UART_BIT):
        levels.append(h.pad_bit(pin))
        await h.clks(1)
    return levels


def uart_decode(levels, bit=UART_BIT):
    """Software UART receiver: start bit at a falling edge, sample each bit in its middle."""
    frames, t = [], 0
    while True:
        while t < len(levels) and levels[t] != "0":          # find the next start bit
            t += 1
        if t + 10 * bit > len(levels):
            return frames
        mid = lambda k: levels[t + int((k + 0.5) * bit)]
        start = mid(0)
        data = sum((1 << k) for k in range(8) if mid(k + 1) == "1")
        stop = mid(9)
        frames.append((t, start, data, stop))
        t += int(9.5 * bit)                                   # resume search from the middle of the stop bit


@cocotb.test()
async def test_uart_tx(dut):
    h = await start(dut)
    prog = assemble_file("test_program.asm")
    await h.set_halt(1)
    await h.load(prog)
    await h.run(V_PC)

    n_frames = 4
    levels = await uart_capture(h, 0, n_frames * 10 + 5)
    frames = uart_decode(levels)
    h.check("frames decoded", len(frames), n_frames)
    for i, (t, start_bit, data, stop_bit) in enumerate(frames[:n_frames]):
        h.check(f"frame {i}: start bit 0", int(start_bit == "1"), 0)
        h.check(f"frame {i}: data = 'H'", data, 0x48)
        h.check(f"frame {i}: stop bit 1", int(stop_bit == "1"), 1)

    # Bit timing: every edge inside a frame must sit within 2% of a bit of where an ideal
    # 115200-baud transmitter would put it (measured from that frame's start edge).
    ideal = 60e6 / 115200
    worst = 0.0
    for t0, *_ in frames[:n_frames]:
        for t in range(t0 + 1, min(t0 + 10 * UART_BIT, len(levels))):
            if levels[t] != levels[t - 1]:
                pos = (t - t0) / ideal
                worst = max(worst, abs(pos - round(pos)))
    dut._log.info(f"worst edge error inside a frame: {worst * 100:.2f}% of a bit")
    h.check("edge timing within 2% of a bit", int(worst <= UART_TOL), 1)

    # Frame period: 10 bits; the stop bit may be a little longer (that only adds idle time)
    gaps = [b[0] - a[0] for a, b in zip(frames, frames[1:])]
    dut._log.info(f"frame periods: {gaps} cycles (ideal 10 bits = {10 * ideal:.0f})")
    h.check("frame period >= 10 bits - 2%", int(min(gaps) >= (10 - UART_TOL) * ideal), 1)
    h.check("frame period <= 10.5 bits", int(max(gaps) <= 10.5 * ideal), 1)
    h.summary()


# --------------------------------------------------------------------------------------------------
# UART RX: run test/assembling/uart_echo.asm. The host sends bytes on pin 1 at 115200 baud (and at
# +-2% off), the chip echoes each one on pin 0. Checks the echoed bytes and the last byte in R1.
# --------------------------------------------------------------------------------------------------
async def uart_send(h, pin, byte, bit):
    """Host UART transmitter: start bit, 8 data bits LSB first, stop bit. bit = cycles per bit (float)."""
    levels = [0] + [(byte >> k) & 1 for k in range(8)] + [1]
    t = 0.0
    for lvl in levels:
        h.set_uio_bit(pin, lvl)
        t_next = t + bit
        await h.clks(round(t_next) - round(t))
        t = t_next


async def record_pin(dut, pin, store, stop):
    """Background recorder: append pin `pin` of the pads every clock until stop[0] is set."""
    while not stop[0]:
        await ClockCycles(dut.clk, 1)
        await Timer(1, unit="ns")
        oe = str(dut.uio_oe.value)[7 - pin]
        store.append(str(dut.uio_out.value)[7 - pin] if oe == "1" else "z")


@cocotb.test()
async def test_uart_rx_echo(dut):
    h = await start(dut)
    prog = assemble_file("uart_echo.asm")
    h.set_uio_bit(1, 1)                       # RX line idles high
    await h.set_halt(1)
    await h.load(prog)
    await h.run(V_REG, 1)
    await h.clks(50)                          # program set-up, TX goes idle high

    ideal = 60e6 / 115200
    sends = [(0x55, 1.00), (0x00, 1.00), (0xFF, 1.00), (0xA5, 1.00), (0x3C, 1.02), (0xC3, 0.98)]
    tx, stop = [], [False]
    rec = cocotb.start_soon(record_pin(dut, 0, tx, stop))
    for byte, speed in sends:
        dut._log.info(f"--- host sends {byte:02X} at {speed * 100:.0f}% bit length")
        await uart_send(h, 1, byte, ideal * speed)
        await h.clks(int(12 * ideal))         # echo frame (10 bits) + margin before the next byte
    stop[0] = True
    await rec

    frames = uart_decode(tx)
    h.check("echoed frames", len(frames), len(sends))
    for (t, start_bit, data, stop_bit), (byte, speed) in zip(frames, sends):
        h.check(f"echo of {byte:02X} @ {speed * 100:.0f}%", data, byte)
        h.check(f"  start bit 0", int(start_bit == "1"), 0)
        h.check(f"  stop bit 1", int(stop_bit == "1"), 1)
    h.check("R1 = last byte received", h.uo(), sends[-1][0])
    h.summary()


# --------------------------------------------------------------------------------------------------
# SPI: run test/assembling/spi_read.asm. The host plays a 3-wire SPI mode 0 slave whose single SIO line
# is wired to pins 0 (chip sends) and 2 (chip receives); pin 1 SCK, pin 3 CS: it reads the command on rising SCK edges, then drives two reply bytes, changing SIO on
# falling edges. Checks the command, the replies in R2/R3, that the chip never drives SIO while the
# slave does, the SCK edge count and the CS framing.
# --------------------------------------------------------------------------------------------------
SPI_REPLY = [0xC2, 0x28]


async def spi_slave(h, reply, log, stop):
    """3-wire SPI mode 0 slave. SIO = slave's bit while it drives, else chip pin 0 (z reads as 1: pull-up).
    SIO is fed back to the chip on pin 2. Fills log with: cmd, rising-edge count, contention count."""
    cmd, rises, contention, prev_sck, prev_cs = 0, 0, 0, "0", "1"
    out_bits = [(b >> (7 - k)) & 1 for b in reply for k in range(8)]
    driving, nxt, my_bit = False, 0, 1
    while not stop[0]:
        await ClockCycles(h.dut.clk, 1)
        await Timer(1, unit="ns")
        sck, cs, chip = h.pad_bit(1), h.pad_bit(3), h.pad_bit(0)
        if cs == "1":
            if prev_cs == "0":
                log["cs_rises"] = log.get("cs_rises", 0) + 1
            driving = False
        else:
            if driving and chip != "z":
                contention += 1
            if prev_sck == "0" and sck == "1":
                rises += 1
                if rises <= 8:
                    cmd = (cmd << 1) | (1 if chip == "1" else 0)
            if prev_sck == "1" and sck == "0" and rises >= 8 and nxt < len(out_bits):
                driving, my_bit = True, out_bits[nxt]   # falling edge: put the next reply bit out
                nxt += 1
        sio = my_bit if driving else (0 if chip == "0" else 1)
        h.set_uio_bit(2, sio)
        prev_sck, prev_cs = sck, cs
    log.update(cmd=cmd, rises=rises, contention=contention)


@cocotb.test()
async def test_spi_read(dut):
    h = await start(dut)
    prog = assemble_file("spi_read.asm")
    await h.set_halt(1)
    await h.load(prog)
    log, stop = {}, [False]
    slave = cocotb.start_soon(spi_slave(h, SPI_REPLY, log, stop))
    await h.run(V_PC)
    park = len(prog) - 1
    await h.wait_for(lambda: h.uo() == park, 2000, "program reaches park")
    await h.clks(10)
    stop[0] = True
    await slave

    h.check("slave received command", log["cmd"], 0x9F)
    h.check("SCK rising edges = 24", log["rises"], 24)
    # 1 cycle of overlap is the turnaround: the slave drives on the falling edge that ends the command,
    # and the chip releases SIO one instruction later (OUT_P ... Z). Without the release it would be ~130.
    h.check("cycles where chip and slave both drove SIO (turnaround)", log["contention"], 1)
    h.check("CS went high once at the end", log.get("cs_rises", 0), 1)
    h.check_pad("idle: CS high, SCK low, SIO out low, pin 2 input", "zzzz1z00")
    await h.set_view(V_REG, 2)
    h.check("R2 = reply byte 0", h.uo(), SPI_REPLY[0])
    await h.set_view(V_REG, 3)
    h.check("R3 = reply byte 1", h.uo(), SPI_REPLY[1])
    h.summary()


# --------------------------------------------------------------------------------------------------
# I2C: run test/assembling/i2c_rw.asm (firmware I2C master, pins 0 SDA, 1 SCL, open-drain).
# The host models the bus (pull-ups: a line is low if the chip or the slave pulls it low) and a slave
# at address 0x50 holding one byte. The slave stretches SCL once, after the first ACK.
# Checks: write and read data, ACKs, START/STOP count, open-drain (chip never drives a 1), SDA only
# changing while SCL is low (except START/STOP), and fast-mode SCL timing.
# --------------------------------------------------------------------------------------------------
I2C_ADDR = 0x50
I2C_STRETCH = 300        # cycles the slave holds SCL low after the first ACK


async def i2c_bus(h, log, stop, stored=0x00):
    dut = h.dut
    s = dict(state="idle", cnt=0, byte=0, nxt=None, sda_low=False, scl_hold=0, stretched=False)
    prev_sda = prev_scl = 1
    t = 0
    t_scl = 0                               # cycle of the last SCL edge
    while not stop[0]:
        await ClockCycles(dut.clk, 1)
        await Timer(1, unit="ns")
        t += 1
        oe, out = str(dut.uio_oe.value), str(dut.uio_out.value)
        chip_low = lambda p: oe[7 - p] == "1" and out[7 - p] == "0"
        for p in (0, 1):
            if oe[7 - p] == "1" and out[7 - p] == "1":
                log["drove_high"] += 1
        if s["scl_hold"] > 0:
            s["scl_hold"] -= 1
        sda = 0 if chip_low(0) or s["sda_low"] else 1
        scl = 0 if chip_low(1) or s["scl_hold"] > 0 else 1
        h.set_uio((h.uio & ~0x03) | (scl << 1) | sda)

        if scl == 1 and prev_scl == 1 and sda != prev_sda:
            if sda == 0:
                log["starts"] += 1
                s.update(state="addr", cnt=0, byte=0, sda_low=False)
            else:
                log["stops"] += 1
                s.update(state="idle", sda_low=False)
        elif scl != prev_scl:
            width = t - t_scl
            if t_scl and log["starts"]:
                log["high" if prev_scl else "low"].append(width)
            t_scl = t
            if scl == 1:                    # rising edge: receive a bit
                if s["state"] in ("addr", "write"):
                    s["byte"] = (s["byte"] << 1) | sda
                    s["cnt"] += 1
                elif s["state"] == "master_ack":
                    log["master_nack"] = sda
                    s["state"] = "wait_stop"
            else:                           # falling edge: slave changes SDA
                st = s["state"]
                if st in ("addr", "write") and s["cnt"] == 8:
                    b = s["byte"]
                    if st == "addr":
                        log["addr"].append(b)
                        if b >> 1 != I2C_ADDR:
                            s["state"] = "idle"           # not our address: no ACK
                        else:
                            s["nxt"] = "read" if b & 1 else "write"
                    else:
                        log["written"].append(b)
                        stored = b
                        s["nxt"] = "write"
                    if s["state"] != "idle":
                        s.update(state="ack", sda_low=True)
                elif st == "ack":
                    s["sda_low"] = False
                    if not s["stretched"]:
                        s.update(stretched=True, scl_hold=I2C_STRETCH)
                    if s["nxt"] == "read":
                        s.update(state="read", cnt=0, sda_low=not (stored >> 7) & 1)
                    else:
                        s.update(state="write", cnt=0, byte=0)
                elif st == "read":
                    s["cnt"] += 1
                    if s["cnt"] < 8:
                        s["sda_low"] = not (stored >> (7 - s["cnt"])) & 1
                    else:
                        s.update(state="master_ack", sda_low=False)
        if scl == 1 and prev_scl == 1 and sda != prev_sda and s["state"] not in ("addr", "idle", "wait_stop"):
            log["sda_glitch"] += 1          # SDA moved while SCL high outside START/STOP
        prev_sda, prev_scl = sda, scl
    log["stored"] = stored


@cocotb.test()
async def test_i2c(dut):
    h = await start(dut)
    prog = assemble_file("i2c_rw.asm")
    await h.set_halt(1)
    await h.load(prog)
    h.set_uio(0x03)                                   # pull-ups: both lines high
    log = dict(drove_high=0, starts=0, stops=0, addr=[], written=[], high=[], low=[],
               sda_glitch=0, master_nack=None)
    stop = [False]
    bus = cocotb.start_soon(i2c_bus(h, log, stop))
    await h.run(V_PC)
    await h.wait_for(lambda: log["stops"] == 2, 20000, "two STOP conditions")
    await h.clks(200)
    stop[0] = True
    await bus

    h.check("START conditions", log["starts"], 2)
    h.check("address byte 1 (write)", log["addr"][0] if log["addr"] else 0, 0xA0)
    h.check("address byte 2 (read)", log["addr"][1] if len(log["addr"]) > 1 else 0, 0xA1)
    h.check("slave received data", log["written"][0] if log["written"] else 0, 0x3C)
    h.check("master NACKed the last read byte", log["master_nack"] or 0, 1)
    h.check("cycles the chip drove a line high (open-drain)", log["drove_high"], 0, 16)
    h.check("SDA changes while SCL high (not START/STOP)", log["sda_glitch"], 0)
    lows = [w for w in log["low"] if w < I2C_STRETCH]  # the stretched low is checked below
    dut._log.info(f"SCL low {min(lows)}..{max(lows)}, high {min(log['high'])}..{max(log['high'])} cycles")
    h.check("SCL low >= 1.3 us (78 cycles)", int(min(lows) >= 78), 1)
    h.check("SCL high >= 0.6 us (36 cycles)", int(min(log["high"]) >= 36), 1)
    h.check("one stretched low >= stretch time", int(max(log["low"]) >= I2C_STRETCH), 1)
    await h.set_view(V_REG, 1)
    h.check("R1 = byte read back", h.uo(), 0x3C)
    await h.set_view(V_REG, 6)
    h.check("R6 = 0 (all ACKed)", h.uo(), 0)
    h.summary()


# --------------------------------------------------------------------------------------------------
# 4-wire SPI: run test/assembling/spi_4wire.asm (pin 0 MOSI, 1 SCK, 2 MISO, 3 CS). OUT_S on pin 0 and
# IN_S on pin 2 must both clock pin 1. The host slave reads the command on MOSI and replies on MISO.
# --------------------------------------------------------------------------------------------------
async def spi4_slave(h, reply, log, stop):
    cmd, rises, miso_driven, prev_sck, prev_cs, other_clk = 0, 0, 0, "0", "1", 0
    out_bits = [(b >> (7 - k)) & 1 for b in reply for k in range(8)]
    nxt = 0
    while not stop[0]:
        await ClockCycles(h.dut.clk, 1)
        await Timer(1, unit="ns")
        sck, cs, mosi = h.pad_bit(1), h.pad_bit(3), h.pad_bit(0)
        if h.pad_bit(2) != "z":
            miso_driven += 1                          # chip must never drive MISO
        if h.pad_bit(3) == "0" and any(h.pad_bit(p) not in ("0", "z") for p in (4, 5, 6, 7)):
            other_clk += 1                            # a clock on any other pin
        if cs == "1" and prev_cs == "0":
            log["cs_rises"] = log.get("cs_rises", 0) + 1
        if cs == "0":
            if prev_sck == "0" and sck == "1":
                rises += 1
                if rises <= 8:
                    cmd = (cmd << 1) | (1 if mosi == "1" else 0)
            if prev_sck == "1" and sck == "0" and rises >= 8 and nxt < len(out_bits):
                h.set_uio_bit(2, out_bits[nxt])
                nxt += 1
        prev_sck, prev_cs = sck, cs
    log.update(cmd=cmd, rises=rises, miso_driven=miso_driven, other_clk=other_clk)


@cocotb.test()
async def test_spi_4wire(dut):
    h = await start(dut)
    prog = assemble_file("spi_4wire.asm")
    await h.set_halt(1)
    await h.load(prog)
    log, stop = {}, [False]
    slave = cocotb.start_soon(spi4_slave(h, SPI_REPLY, log, stop))
    await h.run(V_PC)
    park = len(prog) - 1
    await h.wait_for(lambda: h.uo() == park, 2000, "program reaches park")
    await h.clks(10)
    stop[0] = True
    await slave

    h.check("slave received command on MOSI", log["cmd"], 0x9F)
    h.check("SCK (pin 1) rising edges = 24", log["rises"], 24)
    h.check("cycles the chip drove MISO", log["miso_driven"], 0)
    h.check("cycles another pin toggled high", log["other_clk"], 0)
    h.check("CS went high once at the end", log.get("cs_rises", 0), 1)
    h.check_pad("idle: CS high, MISO input, SCK and MOSI low", "zzzz1z00")
    await h.set_view(V_REG, 2)
    h.check("R2 = reply byte 0", h.uo(), SPI_REPLY[0])
    await h.set_view(V_REG, 3)
    h.check("R3 = reply byte 1", h.uo(), SPI_REPLY[1])
    h.summary()


# --------------------------------------------------------------------------------------------------
# Pipeline: every jump-type instruction costs exactly 2 cycles, taken or not (v2 spec, option A).
# Each OUT_I toggles pin 0; the gap between two pin edges is 1 (the OUT_I) + the cost of what sits
# between them. Outputs are registered, so the fixed output latency cancels out of every gap.
# --------------------------------------------------------------------------------------------------
ASM_JUMP_COST = """
        LDI   R1, 0
        LDI   R2, 1
        LDI   R4, b
        LDI   R5, c
        OUT_I 0, 0x01
        DELAY 20
        OUT_I 1, 0x01       ; edge 0
        OUT_I 0, 0x01       ; edge 1: baseline, no jump
        JMP   a
a:      OUT_I 1, 0x01       ; edge 2: JMP
        JMPA  R4, R1, EQZ   ; R1 = 0: taken
b:      OUT_I 0, 0x01       ; edge 3: JMPA taken
        JMPA  R4, R2, EQZ   ; R2 = 1: not taken
        OUT_I 1, 0x01       ; edge 4: JMPA not taken
        JMPB  R5, R1, R1, EQ ; taken
c:      OUT_I 0, 0x01       ; edge 5: JMPB taken
        JMPB  R5, R1, R2, EQ ; not taken
        OUT_I 1, 0x01       ; edge 6: JMPB not taken
        CALL  sub
        OUT_I 1, 0x01       ; edge 8: RET
park:   JMP   park
sub:    OUT_I 0, 0x01       ; edge 7: CALL
        RET
"""


@cocotb.test()
async def test_jump_cost(dut):
    h = await start(dut)
    await h.set_halt(1)
    await h.load(assemble(ASM_JUMP_COST))
    await h.run()
    await h.wait_for(lambda: h.pad_bit(0) == "0", 100, "pin 0 driven low")
    edges, prev, cyc = [], "0", 0
    while len(edges) < 9 and cyc < 500:
        await h.clks(1)
        cyc += 1
        now = h.pad_bit(0)
        if now != prev:
            edges.append(cyc)
        prev = now
    h.check("pin 0 edges seen", len(edges), 9)
    names = ["baseline (no jump)", "JMP", "JMPA taken", "JMPA not taken",
             "JMPB taken", "JMPB not taken", "CALL", "RET"]
    expected = [1] + [3] * 7
    for i, name in enumerate(names):
        if i + 1 < len(edges):
            h.check(f"cycles between edges, {name}", edges[i + 1] - edges[i], expected[i])
    h.summary()


# --------------------------------------------------------------------------------------------------
# Pipeline: halting in any cycle of a CALL/RET loop, including the bubble after a jump, and resuming
# with RESUME = 1 must not run any instruction twice. A repeated CALL leaves the return stack deeper
# than 1; a repeated RET underflows to address 0, which bumps a boot counter (R5).
# --------------------------------------------------------------------------------------------------
ASM_HALT_BUBBLE = """
        JMP   main
main:   LDI   R2, 1
        ADD   R5, R5, R2    ; boot counter: must stay 1
loop:   CALL  sub
        JMP   loop
sub:    ADD   R3, R3, R2
        RET
"""


@cocotb.test()
async def test_halt_in_bubble(dut):
    h = await start(dut)
    await h.set_halt(1)
    await h.load(assemble(ASM_HALT_BUBBLE))
    await h.run(V_STATUS)
    # The loop is 7 cycles long (CALL 2, ADD 1, RET 2, JMP 2). Halting after 0..13 extra cycles
    # lands the halt on every cycle of the loop, bubbles included, at least once.
    for k in range(14):
        await h.clks(k + 3)
        await h.set_halt(1)
        await h.clks(10)
        h.set_resume(1)
        await h.set_halt(0)
    depth_max = 0
    for _ in range(40):
        await h.clks(1)
        depth_max = max(depth_max, (h.uo() >> 2) & 7)
    h.check("return stack depth never above 1", depth_max, 1)
    await h.set_view(V_REG, 5)
    h.check("R5 boot counter: no RET underflow", h.uo(), 1)
    await h.set_view(V_REG, 3)
    r3a = h.uo()
    await h.clks(70)
    h.check("R3 still counting (10 laps in 70 cycles)", (h.uo() - r3a) & 0xFF, 10)
    h.summary()


# --------------------------------------------------------------------------------------------------
# 256-word memory: every word loads and reads back; jumps, CALL/RET and register targets above 127
# work; the PC wraps from 255 to 0; the PC view shows all 8 bits.
# --------------------------------------------------------------------------------------------------
@cocotb.test()
async def test_full_memory(dut):
    h = await start(dut)
    await h.set_halt(1)
    words = [(i * 0x9E37 + 0x1234) & 0xFFFF for i in range(256)]  # a different word at every address
    await h.load(words)  # load() reads all 256 words back and checks them
    await h.set_load(1)
    await h.send_byte(0x80)
    await h.set_load(0)
    h.check("readback from address 128 (start address byte above 127)", await h.read_word(), words[128], 16)
    h.summary()


ASM_HIGH_ADDR = """
        ADD   R6, R6, R7    ; R6 = laps that wrapped from 255 to 0 (R7 = 0 on the first pass)
        LDI   R7, 1
        LDI   R1, 220
        JMPA  R1, R6, NEZ   ; after one wrap: park at 220
        LDI   R1, 240
        JMP   200           ; immediate target above 127
.org 200
        CALL  250           ; CALL above 127, RET back to 201
        JMPA  R1, R7, NEZ   ; register target 240
trap:   JMP   trap
.org 220
park:   JMP   park
.org 240
        LDI   R4, 0xBB
        JMP   254
.org 250
        LDI   R3, 0xAA
        RET
.org 254
        LDI   R5, 0xCC
        NOP                 ; address 255: the PC wraps to 0
"""


@cocotb.test()
async def test_high_addresses(dut):
    h = await start(dut)
    await h.set_halt(1)
    await h.load(assemble(ASM_HIGH_ADDR))
    await h.run(V_PC)
    await h.clks(200)
    h.check("PC view: parked at 220 (8 bits, not 220 - 128)", h.uo(), 220)
    for r, v, what in [(3, 0xAA, "CALL 250 ran"), (4, 0xBB, "JMPA to register target 240 ran"),
                       (5, 0xCC, "254 ran"), (6, 1, "PC wrapped from 255 to 0 once")]:
        await h.set_view(V_REG, r)
        h.check(f"R{r}: {what}", h.uo(), v)
    h.summary()


# --------------------------------------------------------------------------------------------------
# STORE Raddr, Rhi, Rlo: a program writes instruction words into memory. It builds a subroutine in
# empty memory and CALLs it; also writes the first and last addresses. The loader reads it all back.
# --------------------------------------------------------------------------------------------------
ASM_STORE = """
        LDI   R1, 0x80
        LDI   R2, 0x87
        LDI   R3, 0x55
        STORE R1, R2, R3    ; mem[0x80] = 8755 = LDI R7, 0x55
        LDI   R1, 0x81
        LDI   R2, 0xC8
        STORE R1, R2, R0    ; mem[0x81] = C800 = RET
        LDI   R1, 0xFF
        LDI   R2, 0x12
        LDI   R3, 0x34
        STORE R1, R2, R3    ; mem[255] = 1234 (last address)
        LDI   R2, 0x56
        LDI   R3, 0x78
        STORE R0, R2, R3    ; mem[0] = 5678 (first address, already executed)
        CALL  0x80          ; runs the stored subroutine
park:   JMP   park
"""


@cocotb.test()
async def test_store(dut):
    h = await start(dut)
    await h.set_halt(1)
    prog = assemble(ASM_STORE)
    await h.load(prog)
    await h.run(V_PC)
    await h.clks(100)
    h.check("PC parked after the stored subroutine returned", h.uo(), len(prog) - 1)
    await h.set_view(V_REG, 7)
    h.check("R7 = 55: the stored LDI ran", h.uo(), 0x55)
    await h.set_view(V_STATUS)
    h.check("status: stack depth 0 (the stored RET ran)", (h.uo() >> 2) & 7, 0)
    await h.set_halt(1)
    for addr, word in [(0x80, 0x8755), (0x81, 0xC800), (0xFF, 0x1234), (0x00, 0x5678)]:
        await h.set_load(1)
        await h.send_byte(addr)
        await h.set_load(0)
        h.check(f"readback of stored word @{addr:02x}", await h.read_word(), word, 16)
    h.summary()


# --------------------------------------------------------------------------------------------------
# STORE takes exactly 3 cycles (execute, write, refetch; step 9), and a STORE into the very next word
# runs the new word, not the old one (the next instruction is fetched again after the write). Same edge-gap method as test_jump_cost.
# --------------------------------------------------------------------------------------------------
ASM_STORE_COST = """
        LDI   R5, 0xF0
        LDI   R6, nxt
        LDI   R2, 0x38      ; 3801 = OUT_I 0, 0x01
        LDI   R3, 0x01
        OUT_I 0, 0x01
        DELAY 20
        OUT_I 1, 0x01       ; edge 0
        OUT_I 0, 0x01       ; edge 1: baseline
        STORE R5, R0, R0
        OUT_I 1, 0x01       ; edge 2: STORE costs 3
        STORE R6, R2, R3    ; overwrite the next word
nxt:    OUT_I 1, 0x01       ; old word: no edge. New word OUT_I 0: edge 3
park:   JMP   park
"""


@cocotb.test()
async def test_store_cost(dut):
    h = await start(dut)
    await h.set_halt(1)
    await h.load(assemble(ASM_STORE_COST))
    await h.run()
    await h.wait_for(lambda: h.pad_bit(0) == "0", 100, "pin 0 driven low")
    edges, prev, cyc = [], "0", 0
    while len(edges) < 4 and cyc < 300:
        await h.clks(1)
        cyc += 1
        now = h.pad_bit(0)
        if now != prev:
            edges.append(cyc)
        prev = now
    h.check("pin 0 edges seen (4th = the stored word ran)", len(edges), 4)
    for i, (name, gap) in enumerate([("baseline", 1), ("STORE", 4), ("STORE into next word", 4)]):
        if i + 1 < len(edges):
            h.check(f"cycles between edges, {name}", edges[i + 1] - edges[i], gap)
    h.summary()


# --------------------------------------------------------------------------------------------------
# STORE never writes while halted. While halted the memory output is mem[load address]; pointing the
# loader at the STORE itself would let an ungated STORE fire every cycle and overwrite the target.
# --------------------------------------------------------------------------------------------------
ASM_STORE_HALT = """
        LDI   R5, 0xF0
        LDI   R1, 0x11
loop:   STORE R5, R0, R1    ; mem[F0] = 0011
        JMP   loop
"""


@cocotb.test()
async def test_store_halted(dut):
    h = await start(dut)
    await h.set_halt(1)
    await h.load(assemble(ASM_STORE_HALT))
    await h.run()
    for k in range(5):          # halt in different cycles of the 4-cycle loop
        await h.clks(20 + k)
        await h.set_halt(1)
        await h.load([0xABCD], addr=0xF0)
        await h.set_load(1)
        await h.send_byte(2)    # read pointer at the STORE word
        await h.set_load(0)
        await h.clks(20)
        await h.set_load(1)
        await h.send_byte(0xF0)
        await h.set_load(0)
        h.check(f"halt {k}: mem[F0] untouched while halted", await h.read_word(), 0xABCD, 16)
        h.set_resume(1)
        await h.set_halt(0)
    await h.clks(20)
    await h.set_halt(1)
    await h.set_load(1)
    await h.send_byte(0xF0)
    await h.set_load(0)
    h.check("after resume: STORE writes again", await h.read_word(), 0x0011, 16)
    h.summary()


# --------------------------------------------------------------------------------------------------
# Pin owners (single core). PINOWN hands pins 0 and 1 to core 1, which does not exist yet: core 0's
# OUT_P, its ZERO mode and its serial unit must then leave those pins alone, at their old level.
# Handing them back restores control. A PINOWN word in front of the decoder while halted does nothing.
# --------------------------------------------------------------------------------------------------
ASM_PINOWN = """
        LDI    R1, 0x0F
        OUT_P  R1, R1           ; pins 3:0 = 1111
        LDI    R2, 0x03
        LDI    R3, 1
own1:   PINOWN R2, R3           ; pins 0, 1 -> core 1
        OUT_P  R0, R1           ; 3:0 = 0000, but only pins 2, 3 may change
        OUT_P  R0, R0, ZERO     ; unselected pins driven 0: pins 4-7 yes, 0 and 1 no
        LDI    R7, 0
        LDI    R6, 4
        RATE   R7, R6
        OUT_S  R0, 0, 8         ; serial zeros on pin 0, which core 0 no longer owns
        DELAY  300
        PINOWN R2, R0           ; pins 0, 1 back to core 0
        OUT_P  R0, R1           ; 3:0 = 0000
        DELAY  2000             ; the host halts in here
        OUT_P  R1, R1           ; 3:0 = 1111
park:   JMP    park
"""


@cocotb.test()
async def test_pinown(dut):
    h = await start(dut)
    await h.set_halt(1)
    prog = assemble(ASM_PINOWN)
    own1 = prog.index(assemble("PINOWN R2, R3")[0])
    await h.load(prog)
    await h.run()
    # Core 1 is disabled (halted), so the pins it owns are released: pins 0, 1 read z, and core 0
    # must not drive them (ZERO mode and OUT_S included)
    await h.wait_for(lambda: h.pad() == "000000zz", 100, "pins 0, 1 released to core 1, the rest driven 0")
    bad = 0
    for _ in range(200):        # covers the whole OUT_S (8 bits x 4 clocks) and part of the DELAY
        await h.clks(1)
        bad += h.pad() != "000000zz"
    h.check("cycles where core 0 changed a pin it gave away (OUT_S included)", bad, 0)
    await h.wait_for(lambda: h.pad() == "00000000", 400, "pins handed back: OUT_P clears 3:0")
    h.check_pad("after PINOWN back to core 0", "00000000")
    # Halt in the DELAY with the loader pointing at PINOWN R2, R3 (R2 = 3, R3 = 1 still)
    await h.clks(200)
    await h.set_halt(1)
    await h.set_load(1)
    await h.send_byte(own1)
    await h.set_load(0)
    await h.clks(20)
    h.set_resume(1)
    await h.set_halt(0)
    await h.wait_for(lambda: h.pad() == "00001111", 2500, "final OUT_P drives 3:0 = 1111")
    h.check_pad("PINOWN not executed while halted: core 0 still owns pins 0, 1", "00001111")
    h.summary()


# --------------------------------------------------------------------------------------------------
# After reset, the cores stay halted until the host releases HALT once (the `started` flag), even
# with HALT low: memory has no reset, so a core must never run what happens to be in it. Reset does
# not clear memory, so a program loaded before a second reset is still there: it must not run until
# a HALT pulse, then it must.
# --------------------------------------------------------------------------------------------------
ASM_START_HALTED = """
        OUT_I 1, 0x01
        OUT_I 0, 0x01
loop:   JMP   loop
"""


@cocotb.test()
async def test_start_halted(dut):
    # The pads and uo_out are hidden while not started, so a core running too early would not show on
    # them. Instead, leave with RESUME = 1 (continue from where the core is): if it was held, its PC
    # is still near 0 and the first instruction pulses pin 0; if it had run, its PC is elsewhere.
    h = await start(dut)
    await h.set_halt(1)
    await h.load(assemble(ASM_START_HALTED))
    await h.reset()  # HALT stays low from here
    await h.clks(200)
    h.check_pad("after reset, HALT low: pads released", "zzzzzzzz")
    await h.set_halt(1)
    await h.run(V_PC, resume=1)
    pcs, seen_high = [], False
    for _ in range(100):
        await h.clks(1)
        pcs.append(h.uo())
        seen_high = seen_high or h.pad_bit(0) == "1"
    first = next((v & 0x7F for v in pcs if v is not None), 0xFF)
    h.check("first PC after the first HALT pulse, RESUME = 1 (held, so <= 3)", int(first <= 3), 1)
    h.check("first instruction ran after the first HALT pulse", int(seen_high), 1)
    h.summary()


# --------------------------------------------------------------------------------------------------
# Config registers (step 6b part 4), written with CONFIG = 1 through the loader protocol:
# reset values, write and readback, unknown registers ignored, a program load in between still goes
# to memory, host-set pin owners (pins given to core 1 ignore core 0's OUT), and the enabled mask
# (a disabled core 0 does not run; enabling it again does).
# --------------------------------------------------------------------------------------------------
ASM_CONFIG = """
        OUT_I 1, 0xFF
loop:   JMP   loop
"""


@cocotb.test()
async def test_config(dut):
    h = await start(dut)
    await h.set_halt(1)
    h.check("reset: enabled mask", await h.read_config(0x00), 0x0001, 16)
    h.check("reset: pin owners", await h.read_config(0x01), 0x0000, 16)
    h.check("reset: write masks (all pages)", await h.read_config(0x02), 0x000F, 16)
    h.check("reset: priority (port 0)", await h.read_config(0x03), 0x0000, 16)
    h.check("reset: memory flags", await h.read_config(0x04), 0x0000, 16)
    h.check("unknown register reads 0", await h.read_config(0x05), 0x0000, 16)

    # A config write must not touch memory, and an unknown register changes nothing
    await h.load(assemble(ASM_CONFIG))
    await h.set_load(1, config=1)
    await h.send_byte(0x05)              # unknown register
    await h.send_word(0x00AA)
    await h.set_load(0)
    h.check("unknown register ignored: enabled", await h.read_config(0x00), 0x0001, 16)
    h.check("unknown register ignored: owners", await h.read_config(0x01), 0x0000, 16)
    await h.load(assemble(ASM_CONFIG))   # verifies the program is still intact

    # Owners: pins 1 and 0 to core 1 (absent), so core 0's OUT_I 1, 0xFF drives only pins 7-2
    await h.write_config(0x01, 0x03)
    h.check("unknown register still reads 0", await h.read_config(0x05), 0x0000, 16)
    await h.run()
    await h.wait_for(lambda: h.pad_bit(7) == "1", 100, "pin 7 high")
    h.check_pad("owners 0x03: core 0 drives only its pins", "111111zz")

    # Enabled mask: chip reset (pins and config back to reset; memory keeps the program), disable
    # core 0 and release HALT; it must not run, so its pins stay released
    await h.reset()
    await h.set_halt(1)
    await h.write_config(0x00, 0x00)     # core 0 disabled
    await h.run()
    await h.clks(200)
    h.check_pad("core 0 disabled: does not run", "zzzzzzzz")

    # Enable it again: it runs
    await h.set_halt(1)
    await h.write_config(0x00, 0x01)
    await h.run()
    await h.wait_for(lambda: h.pad_bit(0) == "1", 100, "pin 0 high")
    h.check_pad("core 0 enabled again: runs", "11111111")
    h.summary()


# --------------------------------------------------------------------------------------------------
# Two cores (step 6b part 6). Core 0 (at 0) squares pin 0, core 1 (at 256, page 1) squares pin 4, each with
# its own period. Pins 7-4 belong to core 1 (host config). Checks: both run at once and each stays
# cycle-exact; neither touches the other's pins (core 1 also uses ZERO and Z modes); halting ONE core
# leaves the other untouched (no glitch, same period) and releases only the halted core's pins;
# RESUME = 1 continues the halted core; the debug view follows the core in ui[3]; config writes are
# ignored in one-core mode; PINOWN hands a pin from a running core to the other.
# --------------------------------------------------------------------------------------------------
ASM_CORE0_SQ = """
        LDI   R1, 0x0F
loop:   OUT_I 1, 0x01
        DELAY 6
        OUT_I 0, 0x01
        DELAY 6
        JMP   loop
"""

ASM_CORE1_SQ = """
        LDI   R1, 0xF0
        OUT_P R0, R1, Z      ; pins 7-4 = 0 (outputs), unselected pins released: only core 1's may change
        LDI   R2, 0x10
        LDI   R5, 0x55
loop:   OUT_P R2, R2         ; pin 4 = 1 (hold the rest)
        DELAY 10
        OUT_P R0, R2, ZERO   ; pin 4 = 0, unselected driven 0: only core 1's pins may change
        DELAY 10
        JMP   loop
"""


# Expected (level, cycles) runs: high = OUT_I/OUT_P + DELAY, low adds the 2-cycle JMP
SQ0 = {("1", 7), ("0", 9)}
SQ1 = {("1", 11), ("0", 13)}


def periods(levels):
    """Lengths of the runs of equal levels, dropping the first and last (partial) runs and any
    released (z) samples before the pin starts being driven."""
    while levels and levels[0] == "z":
        levels = levels[1:]
    runs, n = [], 1
    for a, b in zip(levels, levels[1:]):
        if a == b:
            n += 1
        else:
            runs.append((a, n))
            n = 1
    return runs[1:]


async def record(h, n):
    out = []
    for _ in range(n):
        await h.clks(1)
        out.append(h.pad())
    return out


async def load_two_cores(h):
    await h.set_halt(1)
    await h.load(assemble(ASM_CORE0_SQ))
    await h.load(assemble(ASM_CORE1_SQ), page=1)
    await h.write_config(0x01, 0xF0)   # pins 7-4 to core 1
    await h.write_config(0x00, 0x03)   # both cores enabled
    await h.run()


def run_lengths(pads, pin):
    return periods([p[7 - pin] for p in pads])


@cocotb.test()
async def test_dual_core(dut):
    h = await start(dut)
    await load_two_cores(h)
    pads = await record(h, 400)
    p0, p4 = run_lengths(pads, 0), run_lengths(pads, 4)
    h.check("core 0: square wave on pin 0", int(len(p0) >= 8 and set(p0[:-1]) == SQ0), 1)
    h.check("core 1: square wave on pin 4", int(len(p4) >= 6 and set(p4[:-1]) == SQ1), 1)
    h.check("pins 3-1 never driven by core 1 (ZERO/Z modes)",
            int(all(p[4:7] == "zzz" for p in pads)), 1)
    h.check("pins 7-5 held at 0 by core 1", int(all(p[0:3] == "000" for p in pads[20:])), 1)

    # Debug view follows ui[3]: core 1's R5 = 55, core 0's R5 = 00; core 1 runs in page 1
    # (status page 1 bit 5), core 0 in page 0
    await h.set_view(V_REG, 5)
    h.check("debug core 0: R5", h.uo(), 0x00)
    h.dbg_core = 1
    h._set_ui_bit(3, 1)
    await h.clks(SETTLE)
    h.check("debug core 1: R5", h.uo(), 0x55)
    await h.set_view(V_STATUS, 1)
    h.check("debug core 1: code and data page 1", h.uo() & 0x30, 0x30)
    h.dbg_core = 0
    h._set_ui_bit(3, 0)
    await h.set_view(V_STATUS, 1)
    h.check("debug core 0: code and data page 0", h.uo() & 0x30, 0x00)
    h.summary()


@cocotb.test()
async def test_one_core_halt(dut):
    h = await start(dut)
    await load_two_cores(h)
    await h.clks(50)

    # Halt core 1 alone, record across the halt edge and while halted
    rec = cocotb.start_soon(record(h, 300))   # record straight through the halt edge
    await h.clks(20)
    await h.set_halt(1, core=1)
    pads = await rec
    p0 = run_lengths(pads, 0)
    h.check("core 1 halted: core 0 still exact on pin 0", int(set(p0[:-1]) == SQ0), 1)
    h.check("core 1 halted: pin 4 released", int(h.pad_bit(4) == "z"), 1)
    h.check("core 1 halted: core 0's pins 3-1 untouched", int(h.pad()[4:7] == "zzz"), 1)

    # Config writes are ignored in one-core mode
    await h.set_load(1, config=1)
    await h.send_byte(0x00)
    await h.send_word(0x0000)          # would disable both cores
    await h.set_load(0)
    h.check("one-core mode: config write ignored (core 0 still runs)",
            int(set(run_lengths(await record(h, 100), 0)[:-1]) == SQ0), 1)

    # Resume core 1 (RESUME = 1): it continues, both square waves again
    h.set_resume(1)
    await h.set_halt(0)
    h.set_resume(0)
    pads = await record(h, 300)
    p4 = run_lengths(pads, 4)
    h.check("core 1 resumed: square wave on pin 4", int(len(p4) >= 6 and set(p4[:-1]) == SQ1), 1)

    # Now halt core 0 alone: core 1 keeps going, core 0's pin 0 released
    rec = cocotb.start_soon(record(h, 300))
    await h.clks(20)
    await h.set_halt(1, core=0)
    pads = await rec
    p4 = run_lengths(pads, 4)
    h.check("core 0 halted: core 1 still exact on pin 4", int(set(p4[:-1]) == SQ1), 1)
    h.check("core 0 halted: pin 0 released", int(h.pad_bit(0) == "z"), 1)
    h.check("core 0 halted: pins 7-5 still held by core 1", int(h.pad()[0:3] == "000"), 1)
    h.set_resume(1)
    await h.set_halt(0)
    pads = await record(h, 200)
    p0 = run_lengths(pads, 0)
    h.check("core 0 resumed: square wave on pin 0", int(len(p0) >= 8 and set(p0[:-1]) == SQ0), 1)
    h.summary()


@cocotb.test()
async def test_pinown_dual(dut):
    # Core 1 owns pin 4 and hands it to core 0 with PINOWN; core 0 then drives it.
    c0 = """
        LDI   R1, 0x10
wait:   OUT_P R1, R1          ; try to drive pin 4 high every 4 cycles (ignored until core 0 owns it)
        DELAY 2
        JMP   wait
"""
    c1 = """
        LDI   R1, 0x10
        OUT_P R0, R1          ; pin 4 = 0
        DELAY 100
        LDI   R3, 0
        PINOWN R1, R3         ; pin 4 -> core 0
park:   JMP   park
"""
    h = await start(dut)
    await h.set_halt(1)
    await h.load(assemble(c0))
    await h.load(assemble(c1), page=1)
    await h.write_config(0x01, 0x10)
    await h.write_config(0x00, 0x03)
    await h.run()
    await h.clks(40)
    h.check("pin 4 owned by core 1: core 0's OUT_P ignored", int(h.pad_bit(4) == "0"), 1)
    await h.wait_for(lambda: h.pad_bit(4) == "1", 300, "core 0 drives pin 4 after the handover")
    h.check("after PINOWN from core 1: core 0 drives pin 4", int(h.pad_bit(4) == "1"), 1)
    h.summary()


# --------------------------------------------------------------------------------------------------
# Nibble loader (step 6b part 7). Both cores run square waves; core 1 alone is halted and reloaded
# through ui[3:0] (two nibbles per byte), read back, and restarted with a new period. Core 0 keeps
# its exact square wave on pin 0 the whole time, uio_in is never touched by the host, and the
# reload lands in core 1's half only (core 0's program reads back unchanged afterwards).
# --------------------------------------------------------------------------------------------------
ASM_CORE1_SQ_FAST = """
        LDI   R2, 0x10
loop:   OUT_P R2, R2
        DELAY 4
        OUT_P R0, R2
        DELAY 4
        JMP   loop
"""
SQ1_FAST = {("1", 5), ("0", 7)}


@cocotb.test()
async def test_nibble_load(dut):
    h = await start(dut)
    await load_two_cores(h)
    await h.clks(50)
    h.set_uio(0xA5)                       # the host's uio level; nibble mode must not need it
    rec = cocotb.start_soon(record(h, 6000))
    await h.clks(20)

    await h.set_halt(1, core=1)
    # A host that gives up after ONE nibble: dropping LOAD must restart at the high nibble
    await h.set_load(1)
    await h._nibble_strobe(0x8)
    await h.set_load(0)
    prog = assemble(ASM_CORE1_SQ_FAST)
    await h.load(prog, page=1)            # nibbles; load() also reads back and checks every word
    h.set_resume(0)
    await h.set_halt(0)
    pads = await rec

    h.check("reload of core 1: core 0's square wave never glitched",
            int(set(run_lengths(pads, 0)[:-1]) == SQ0), 1)
    await h.clks(20)
    p4 = run_lengths(await record(h, 200), 4)
    h.check("core 1 restarted with the new program", int(len(p4) >= 6 and set(p4[:-1]) == SQ1_FAST), 1)
    h.check("host's uio level unchanged (nibble mode never needs it)", h.uio, 0xA5)

    # Core 0's program is untouched: read it back with an all-core halt (bytes on uio)
    await h.set_halt(1)
    await h.set_load(1)
    await h.send_byte(0x00)
    await h.set_load(0)
    for i, w in enumerate(assemble(ASM_CORE0_SQ)):
        h.check(f"core 0 program intact @{i:02x}", await h.read_word(), w, 16)
    h.summary()


# --------------------------------------------------------------------------------------------------
# Nibble reload of CORE 0 (port 0 in one-core mode), the mirror of test_nibble_load. Core 1 keeps
# its exact square wave on pin 4 and its pins 7-5 driven, core 0's pin 0 is released while halted,
# and core 1's half of memory reads back unchanged afterwards.
# --------------------------------------------------------------------------------------------------
ASM_CORE0_SQ_FAST = """
loop:   OUT_I 1, 0x01
        DELAY 3
        OUT_I 0, 0x01
        DELAY 3
        JMP   loop
"""
SQ0_FAST = {("1", 4), ("0", 6)}


@cocotb.test()
async def test_nibble_load_core0(dut):
    h = await start(dut)
    await load_two_cores(h)
    await h.clks(50)
    rec = cocotb.start_soon(record(h, 6000))
    await h.clks(20)

    await h.set_halt(1, core=0)
    h.check("core 0 halted: pin 0 released", int(h.pad_bit(0) == "z"), 1)
    h.check("core 0 halted: pins 7-5 still driven by core 1", int(h.pad()[0:3] == "000"), 1)
    await h.load(assemble(ASM_CORE0_SQ_FAST), addr=0x00)   # nibbles on ui[3:0], read back
    h.set_resume(0)
    await h.set_halt(0)
    pads = await rec

    h.check("reload of core 0: core 1's square wave never glitched",
            int(set(run_lengths(pads, 4)[:-1]) == SQ1), 1)
    p0 = run_lengths(await record(h, 200), 0)
    h.check("core 0 restarted with the new program", int(len(p0) >= 8 and set(p0[:-1]) == SQ0_FAST), 1)

    # Core 1's program is untouched: read it back with an all-core halt
    await h.set_halt(1)
    await h.set_load(1, page=1)
    await h.send_byte(0x00)
    await h.set_load(0)
    for i, w in enumerate(assemble(ASM_CORE1_SQ)):
        h.check(f"core 1 program intact @1:{i:02x}", await h.read_word(), w, 16)
    h.summary()


# --------------------------------------------------------------------------------------------------
# Mailboxes (step 7). Helpers: show a core in the debug view, start two programs.
# --------------------------------------------------------------------------------------------------
async def view_core(h, core, view, reg=0):
    """Debug view of `core` (ui[3] while running): view, and register number or status page."""
    h.dbg_core = core
    h._set_ui_bit(3, core)
    await h.set_view(view, reg)
    return h.uo()


async def run_two(h, c0, c1, owners=0xF0):
    await h.set_halt(1)
    await h.load(assemble(c0))
    await h.load(assemble(c1), page=1)
    await h.write_config(0x01, owners)   # pins 7-4 to core 1
    await h.write_config(0x00, 0x03)     # both cores enabled
    await h.run()


# Queue contents, order, a message of 0, stalls and their status bits, MBOX bitmaps, invalid core
# numbers. Core 1 sleeps first, so core 0 fills its queue (depth 2) and stalls on the third SEND;
# then core 0 waits in RECV for core 1's reply.
ASM_MB_C0 = """
        LDI   R3, 0x77
        LDI   R2, 0x5A        ; RECV R2 below must not write while it waits
        LDI   R1, 0x00
        SEND  1, R1           ; a message of 0
        LDI   R1, 0xA5
        SEND  1, R1
        LDI   R1, 0x3C
        MBOX  R6, OUT         ; queue to core 1 full: 0x02
        MBOX  R7, IN          ; nothing from core 1: 0x00
        SEND  1, R1           ; stalls until core 1 takes one
        RECV  R2, 1           ; stalls until core 1 replies
        RECV  R3, 5           ; no core 5: a NOP, R3 keeps 0x77
        SEND  0, R1           ; to itself: a NOP, no stall
        LDI   R4, 0x11        ; reached only if the NOPs did not stall
park:   JMP   park
"""
ASM_MB_C1 = """
        DELAY 2000
        DELAY 2000
        RECV  R1, 0
        RECV  R2, 0
        RECV  R3, 0
        MBOX  R4, IN          ; all taken: 0x00
        DELAY 2000
        DELAY 2000
        LDI   R5, 0x99
        SEND  0, R5
park:   JMP   park
"""


@cocotb.test()
async def test_mailbox(dut):
    h = await start(dut)
    await run_two(h, ASM_MB_C0, ASM_MB_C1)
    t0 = h.cyc
    await h.clks(100)
    # Phase A: core 1 asleep, core 0 stalled on its third SEND
    h.check("A: core 0 status page 0: stalled on SEND", await view_core(h, 0, V_STATUS, 0), 0x01)
    h.check("A: core 0 page 1: 2 messages queued to core 1", (await view_core(h, 0, V_STATUS, 1) & 0x0F), 0x02)
    h.check("A: core 1 page 1: 2 messages waiting", (await view_core(h, 1, V_STATUS, 1) & 0x0F), 0x08)
    h.check("A: core 0 MBOX OUT (queue full)", await view_core(h, 0, V_REG, 6), 0x02)
    h.check("A: core 0 MBOX IN (nothing)", await view_core(h, 0, V_REG, 7), 0x00)
    h.check("pages 2-7 read 0", await view_core(h, 0, V_STATUS, 2), 0x00)
    # Phase B: core 1 took all three and sleeps again, core 0 waits in RECV
    await h.clks(t0 + 4300 - h.cyc)
    h.check("B: core 0 stalled on RECV", await view_core(h, 0, V_STATUS, 0), 0x02)
    h.check("B: core 0 R2 not written while RECV waits", await view_core(h, 0, V_REG, 2), 0x5A)
    for r, v in ((1, 0x00), (2, 0xA5), (3, 0x3C), (4, 0x00)):
        h.check(f"B: core 1 R{r}", await view_core(h, 1, V_REG, r), v)
    h.check("B: queues empty", (await view_core(h, 1, V_STATUS, 1) & 0x0F), 0x00)
    # End: the reply arrived, the invalid RECV and SEND did nothing and did not stall
    await h.clks(t0 + 8700 - h.cyc)
    h.check("end: core 0 R2 = reply", await view_core(h, 0, V_REG, 2), 0x99)
    h.check("end: core 0 R3 unchanged by RECV from core 5", await view_core(h, 0, V_REG, 3), 0x77)
    h.check("end: core 0 ran past the NOPs", await view_core(h, 0, V_REG, 4), 0x11)
    h.check("end: core 0 not stalled", await view_core(h, 0, V_STATUS, 0) & 0x03, 0x00)
    h.summary()


# Latency and throughput, cycle-exact: core 0 sends two messages back to back and then moves pin 0;
# core 1 waits in RECV, takes both and moves pin 4. Every pin 4 edge comes exactly 1 cycle after
# the pin 0 edge (SEND at t lets a waiting RECV complete at t + 1).
ASM_MBL_C0 = """
loop:   SEND  1, R1
        SEND  1, R1
        OUT_I 1, 0x01
        DELAY 5
        SEND  1, R1
        SEND  1, R1
        OUT_I 0, 0x01
        DELAY 9
        JMP   loop
"""
ASM_MBL_C1 = """
loop:   RECV  R2, 0
        RECV  R2, 0
        OUT_I 1, 0x10
        RECV  R2, 0
        RECV  R2, 0
        OUT_I 0, 0x10
        JMP   loop
"""


def edges(pads, pin):
    out, prev = [], None
    for i, p in enumerate(pads):
        v = p[7 - pin]
        if prev in ("0", "1") and v in ("0", "1") and v != prev:
            out.append(i)
        prev = v
    return out


@cocotb.test()
async def test_mailbox_latency(dut):
    h = await start(dut)
    await run_two(h, ASM_MBL_C0, ASM_MBL_C1)
    pads = await record(h, 300)
    e0, e4 = edges(pads, 0), edges(pads, 4)
    h.check("pin 0 edges seen", int(len(e0) >= 10), 1)
    e4 = [e for e in e4 if e > e0[0]]
    h.check("pin 4: one edge per pin 0 edge", int(len(e4) >= len(e0) - 1), 1)
    h.check("pin 4 edge exactly 1 cycle after pin 0 edge",
            int(all(b - a == 1 for a, b in zip(e0, e4))), 1)
    # high: OUT_I + DELAY 5 + 2 SENDs = 8; low: OUT_I + DELAY 9 + JMP (2) + 2 SENDs = 14
    gaps = [b - a for a, b in zip(e0, e0[1:])]
    h.check("pin 0 timing: SENDs never stall (8 high, 14 low)",
            int(set(gaps[0::2]) | set(gaps[1::2]) == {8, 14} and len(set(gaps[0::2])) == 1), 1)
    h.summary()


# Resume keeps the queues; a restart of either core empties every queue to and from it.
ASM_MBR_C0 = """
        LDI   R1, 0x42
        SEND  1, R1
        SEND  1, R1
park:   JMP   park
"""
ASM_MBR_C1 = """
park:   JMP   park
"""


@cocotb.test()
async def test_mailbox_restart(dut):
    h = await start(dut)
    await run_two(h, ASM_MBR_C0, ASM_MBR_C1)
    await h.clks(50)
    h.check("2 messages waiting at core 1", (await view_core(h, 1, V_STATUS, 1) & 0x0F), 0x08)
    await h.set_halt(1, core=1)
    h.set_resume(1)
    await h.set_halt(0)
    h.check("resume of core 1 keeps them", (await view_core(h, 1, V_STATUS, 1) & 0x0F), 0x08)
    await h.set_halt(1, core=1)
    h.set_resume(0)
    await h.set_halt(0)
    h.check("restart of core 1 empties its inbox", (await view_core(h, 1, V_STATUS, 1) & 0x0F), 0x00)
    h.check("core 0 sees its queue empty", (await view_core(h, 0, V_STATUS, 1) & 0x0F), 0x00)
    h.summary()


# Full-duplex UART bridge on two cores (test/assembling/uart_full_duplex_rx.asm and _tx.asm): core 0 receives on
# pin 1 and SENDs each byte to core 1, which transmits it on pin 4. The host sends its bytes back
# to back (no idle time between frames, which one core alone cannot follow), including a stretch 2 %
# fast and 2 % slow, while core 1 is already transmitting earlier bytes. Every byte must come out
# in order, each frame's edges within 2 % of a bit. (The slow bytes end in a 0 data bit: that caught
# a receiver re-arming before the stop bit and taking the last data bit for a start bit.)
@cocotb.test()
async def test_uart_full_duplex(dut):
    h = await start(dut)
    h.set_uio_bit(1, 1)                       # RX line idles high
    await h.set_halt(1)
    await h.load(assemble_file("uart_full_duplex_rx.asm"))
    await h.load(assemble_file("uart_full_duplex_tx.asm"), page=1)
    await h.write_config(0x01, 0x10)          # pin 4 (TX) to core 1
    await h.write_config(0x00, 0x03)          # both cores enabled
    await h.run(V_STATUS, 1)
    await h.clks(50)

    ideal = 60e6 / 115200
    sends = [(0x55, 1.00), (0x00, 1.00), (0xFF, 1.00), (0xA5, 0.98), (0x3C, 0.98), (0xC3, 0.98),
             (0x81, 1.02), (0x7E, 1.02)]
    tx, stop = [], [False]
    rec = cocotb.start_soon(record_pin(dut, 4, tx, stop))
    for byte, speed in sends:
        await uart_send(h, 1, byte, ideal * speed)   # back to back: the next start bit follows the stop bit
    await h.clks(int(25 * ideal))                    # let the transmitter drain its queue
    stop[0] = True
    await rec

    frames = uart_decode(tx)
    h.check("frames out on pin 4", len(frames), len(sends))
    for (t, start_bit, data, stop_bit), (byte, speed) in zip(frames, sends):
        h.check(f"byte {byte:02X} (sent at {speed * 100:.0f}% bit length)", data, byte)
        h.check(f"  start bit 0", int(start_bit == "1"), 0)
        h.check(f"  stop bit 1", int(stop_bit == "1"), 1)
    worst = 0.0
    for t0, *_ in frames:
        for t in range(t0 + 1, min(t0 + 10 * UART_BIT, len(tx))):
            if tx[t] != tx[t - 1]:
                pos = (t - t0) / ideal
                worst = max(worst, abs(pos - round(pos)))
    dut._log.info(f"worst edge error inside a frame: {worst * 100:.2f}% of a bit")
    h.check("edge timing within 2% of a bit", int(worst <= UART_TOL), 1)
    h.check("queues empty at the end (status page 1, core 0)", h.uo(), 0x00)
    h.summary()


@cocotb.test()
async def test_uart_upper(dut):
    """Full-duplex echo in upper case: uart_full_duplex_rx.asm on core 0, uart_upper_tx.asm on
    core 1 (TX on pin 0). Bytes arrive back to back, some 2 % fast; every answer must come out."""
    h = await start(dut)
    h.set_uio_bit(1, 1)
    await h.set_halt(1)
    await h.load(assemble_file("uart_full_duplex_rx.asm"))
    await h.load(assemble_file("uart_upper_tx.asm"), page=1)
    await h.write_config(0x01, 0x01)          # pin 0 (TX) to core 1
    await h.write_config(0x00, 0x03)
    await h.run(V_STATUS, 1)
    await h.clks(50)
    ideal = 60e6 / 115200
    text = b"Hi, az@[`{ OK!"
    tx, stop = [], [False]
    rec = cocotb.start_soon(record_pin(dut, 0, tx, stop))
    for i, byte in enumerate(text):
        await uart_send(h, 1, byte, ideal * (0.98 if i % 3 == 0 else 1.0))
    await h.clks(int(25 * ideal))
    stop[0] = True
    await rec
    frames = uart_decode(tx)
    want = text.upper()
    h.check("frames out on pin 0", len(frames), len(want))
    for (t, start_bit, data, stop_bit), byte in zip(frames, want):
        h.check(f"answer {chr(byte)!r}", data, byte)
        h.check("  stop bit 1", int(stop_bit == "1"), 1)
    h.summary()


# --------------------------------------------------------------------------------------------------
# Pages (step 11, 512 words). Core 0 alone. Page 0 and page 1 both hold code at 0x10 and 0x40
# (decoys in the wrong page), so every check shows which page ran:
#   PAGE CODE, 1 only affects the next TAKEN jump (a not-taken JMPA and plain stepping stay in
#   page 0); CALL lands in page 1 and RET comes back to page 0 and resets the pending page (the JMP
#   after it stays in page 0); PAGE DATA, 1 makes STORE write page 1; JMP to the stored word runs
#   it there; stepping past 255 wraps to 0 inside page 1.
# --------------------------------------------------------------------------------------------------
ASM_PAGE0 = """
        PAGE  CODE, 1
        LDI   R2, 0x11
        LDI   R3, 0
        JMPA  R2, R3, NEZ     ; not taken: stays in page 0
        LDI   R5, 0x22
        CALL  0x10            ; page 1
        LDI   R7, 0x33        ; back from RET in page 0
        JMP   0x20            ; RET set the pending page to 0: stays in page 0
        .org  0x10
        LDI   R6, 0xBB        ; decoy
        RET
        .org  0x20
        PAGE  DATA, 1
        LDI   R1, 0x40
        LDI   R2, 0x84
        LDI   R3, 0x99
        STORE R1, R2, R3      ; page 1 @40 = 8499 = LDI R4, 0x99
        PAGE  CODE, 1
        JMP   0x40
        .org  0x40
        LDI   R4, 0x55        ; decoy
p0:     JMP   p0
        .org  0x50
        RET                   ; subroutine in page 0, called from page 1
"""
ASM_PAGE1 = """
        LDI   R1, 0xA1        ; reached only by the wrap inside page 1
        PAGE  CODE, 0
        CALL  0x50            ; from page 1 into page 0 ...
        LDI   R2, 0x12        ; ... and RET back to page 1
        PAGE  DATA, 0         ; code page 1, data page 0
pa:     JMP   pa
        .org  0x10
        LDI   R6, 0x66
        RET
        .org  0x40
        NOP                   ; replaced by the STORE
        JMP   0xFE
        .org  0xFE
        NOP
        NOP                   ; 0xFF: the next fetch is page 1 @00
"""


@cocotb.test()
async def test_paging(dut):
    h = await start(dut)
    await h.set_halt(1)
    await h.load(assemble(ASM_PAGE0))
    await h.load(assemble(ASM_PAGE1), page=1)
    await h.run()
    await h.clks(200)
    for r, v, what in ((5, 0x22, "not-taken JMPA kept page 0"), (6, 0x66, "CALL went to page 1"),
                       (7, 0x33, "RET came back to page 0"), (4, 0x99, "STORE wrote page 1, JMP ran it there"),
                       (1, 0xA1, "255 wrapped to 0 inside page 1"),
                       (2, 0x12, "CALL from page 1 returned to page 1")):
        h.check(f"R{r}: {what}", await view_core(h, 0, V_REG, r), v)
    h.check("status page 1: code page 1, data page 0", await view_core(h, 0, V_STATUS, 1) & 0x30, 0x20)
    await h.set_halt(1)
    await h.set_load(1, page=0)
    await h.send_byte(0x40)
    await h.set_load(0)
    h.check("page 0 @40 untouched by the STORE", await h.read_word(), 0x8455, 16)
    await h.set_load(1, page=1)
    await h.send_byte(0x40)
    await h.set_load(0)
    h.check("page 1 @40 = stored word", await h.read_word(), 0x8499, 16)
    # Restart: back to page 0 address 0, and stepping on stays in page 0. A new program there parks
    # in page 0; page 1 @00-01 hold other code.
    await h.load(assemble("LDI R3, 0x5A\nLDI R6, 0x6B\npark: JMP park"))
    await h.run(resume=0)
    await h.clks(20)
    h.check("restart: ran page 0 @00", await view_core(h, 0, V_REG, 3), 0x5A)
    h.check("restart: stepped on in page 0", await view_core(h, 0, V_REG, 6), 0x6B)
    h.check("restart: code and data page 0", await view_core(h, 0, V_STATUS, 1) & 0x30, 0x00)
    h.summary()


# Halt and resume around page-crossing jumps, and restart of core 1 into its own page. Core 0 loops
# between page 0 @20 and page 1 @30 (PAGE CODE + JMP each way); the same addresses in the other page
# are decoys that set R7 = EE. Core 0 is halted alone and resumed 12 times, 1 cycle further on each
# time, so the halt lands on every point of the loop (bubbles after the jumps included). Core 1
# runs in page 1 @00 and is restarted alone: it must start again in page 1, not page 0.
ASM_PGR0 = """
        JMP   0x20
        .org  0x20
        PAGE  CODE, 1
        JMP   0x30
        .org  0x30
        LDI   R7, 0xEE        ; decoy
d0:     JMP   d0
"""
ASM_PGR1 = """
        ADD   R3, R3, R5      ; core 1: R3 counts its starts (R5 = 0 on the very first)
        LDI   R5, 1
c1:     JMP   c1
        .org  0x20
        LDI   R7, 0xEE        ; decoy
d1:     JMP   d1
        .org  0x30
        PAGE  CODE, 0
        JMP   0x20
"""


@cocotb.test()
async def test_paging_resume(dut):
    h = await start(dut)
    await h.set_halt(1)
    await h.load(assemble(ASM_PGR0))
    await h.load(assemble(ASM_PGR1), page=1)
    await h.write_config(0x00, 0x03)
    await h.run()
    for k in range(12):
        await h.clks(k)
        await h.set_halt(1, core=0)
        h.set_resume(1)
        await h.set_halt(0)
    await h.clks(20)
    h.check("core 0: no decoy ran after 12 resumes", await view_core(h, 0, V_REG, 7), 0x00)
    h.check("core 1: started once", await view_core(h, 1, V_REG, 3), 0x00)
    await h.set_halt(1, core=1)
    h.set_resume(0)
    await h.set_halt(0)
    await h.clks(20)
    h.check("core 1: restart ran page 1 @00 again", await view_core(h, 1, V_REG, 3), 0x01)
    h.check("core 1: no decoy", await view_core(h, 1, V_REG, 7), 0x00)
    h.summary()


# --------------------------------------------------------------------------------------------------
# Memory controller (step 8). Config 0x02 = page write masks (bit 2i + p: core i may STORE into
# page p), 0x03 = priority (1: core 1's port wins a same-address double write), 0x04 = sticky flags
# ([2i] fault, [2i+1] collision of core i; write 1 to clear). Status page 1: [7] fault, [6] collision.
# --------------------------------------------------------------------------------------------------
ASM_MC_PROT0 = """
        LDI   R1, 0x60
        LDI   R2, 0xC0
        LDI   R3, 0xDE
        PAGE  DATA, 1
        STORE R1, R2, R3      ; page 1: not allowed for core 0, dropped, fault
        LDI   R7, 0x77        ; carries on (a dropped STORE still takes its 3 cycles, never stalls)
        PAGE  DATA, 0
        STORE R1, R2, R3      ; page 0: allowed
park:   JMP   park
"""


@cocotb.test()
async def test_mem_protect(dut):
    h = await start(dut)
    await h.set_halt(1)
    await h.load(assemble(ASM_MC_PROT0))
    await h.load([0x1111], addr=0x60, page=1)
    h.check("reset: masks allow everything", (await h.read_config(0x02)) & 0xFF, 0x0F)
    await h.write_config(0x02, 0x09)          # core 0: page 0 only; core 1: page 1 only
    await h.run()
    await h.clks(60)
    h.check("R7: core 0 ran on past the dropped STORE", await view_core(h, 0, V_REG, 7), 0x77)
    h.check("status page 1: fault set, no collision", await view_core(h, 0, V_STATUS, 1) & 0xC0, 0x80)
    await h.set_halt(1)
    h.check("config 0x04: core 0 fault", (await h.read_config(0x04)) & 0xFF, 0x01)
    await h.set_load(1, page=1)
    await h.send_byte(0x60)
    await h.set_load(0)
    h.check("page 1 @60 unchanged (STORE dropped)", await h.read_word(), 0x1111, 16)
    await h.set_load(1, page=0)
    await h.send_byte(0x60)
    await h.set_load(0)
    h.check("page 0 @60 written (allowed)", await h.read_word(), 0xC0DE, 16)
    await h.write_config(0x04, 0x01, expect=0x00)   # clear the fault: reads back 0
    await h.run(V_STATUS, 1, resume=1)              # resume: core 0 stays parked, no new fault
    await h.clks(20)
    h.check("cleared: status page 1 bit 7 = 0", h.uo() & 0x80, 0x00)
    h.summary()


# Both cores STORE the same address (page 1 @70) in the same cycle: they start on the same HALT fall
# and run the same number of instructions before it. The priority setting picks the word that lands;
# both cores' collision bits are set either way.
ASM_MC_COLL0 = """
        LDI   R1, 0x70
        LDI   R2, 0xAA
        LDI   R3, 0x00
        PAGE  DATA, 1
        STORE R1, R2, R3
park:   JMP   park
"""
ASM_MC_COLL1 = """
        LDI   R1, 0x70
        LDI   R2, 0xBB
        LDI   R3, 0x11
        NOP
        STORE R1, R2, R3
park:   JMP   park
"""


@cocotb.test()
async def test_mem_collision(dut):
    h = await start(dut)
    await h.set_halt(1)
    await h.load(assemble(ASM_MC_COLL0))
    await h.load(assemble(ASM_MC_COLL1), page=1)
    await h.write_config(0x00, 0x03)
    for prio, word in ((0, 0xAA00), (1, 0xBB11)):
        await h.write_config(0x03, prio)
        await h.write_config(0x04, 0x0F, expect=0x00)   # clear the flags
        await h.run(resume=0)
        await h.clks(40)
        h.check(f"prio {prio}: core 0 status: collision", await view_core(h, 0, V_STATUS, 1) & 0xC0, 0x40)
        h.check(f"prio {prio}: core 1 status: collision", await view_core(h, 1, V_STATUS, 1) & 0xC0, 0x40)
        await h.set_halt(1)
        h.check(f"prio {prio}: config 0x04 = both collision bits", (await h.read_config(0x04)) & 0xFF, 0x0A)
        await h.set_load(1, page=1)
        await h.send_byte(0x70)
        await h.set_load(0)
        h.check(f"prio {prio}: the winner's word landed", await h.read_word(), word, 16)
    h.summary()


# Deadlock (step 7 test list): core 0 waits in RECV for a message core 1 never sends. The status
# bit shows it; a one-core halt and reload of core 0 recovers while core 1 keeps running.
@cocotb.test()
async def test_mailbox_deadlock(dut):
    h = await start(dut)
    await run_two(h, "RECV R1, 1\nLDI R4, 0x99\npark: JMP park",
                  "LDI R2, 0x10\nloop: OUT_P R2, R2\nOUT_P R0, R2\nJMP loop")
    await h.clks(50)
    h.check("core 0 stuck: status page 0 RECV bit", await view_core(h, 0, V_STATUS, 0) & 0x03, 0x02)
    h.check("core 0 never got past RECV", await view_core(h, 0, V_REG, 4), 0x00)
    await h.set_halt(1, core=0)
    await h.load(assemble("LDI R4, 0x44\npark: JMP park"))
    h.set_resume(0)
    await h.set_halt(0)
    await h.clks(20)
    h.check("core 0 recovered: new program ran", await view_core(h, 0, V_REG, 4), 0x44)
    h.check("core 0 no longer stalled", await view_core(h, 0, V_STATUS, 0) & 0x03, 0x00)
    pads = await record(h, 60)
    h.check("core 1 kept toggling pin 4", int(len(run_lengths(pads, 4)) >= 10), 1)
    h.summary()


# --------------------------------------------------------------------------------------------------
# Low-speed USB transmit (stretch goal), both cores, firmware only. Core 1 builds a DATA0 packet
# (payload FC FF 48) and computes its CRC16; core 0 does NRZI, bit stuffing and the end of packet on
# D+ (pin 0) and D- (pin 1) at 40 clocks per bit. The host decodes the pins on its own:
# every line change must fall on the 40-cycle bit grid, stuffed bits must be 0 after six 1s,
# the bytes must be SYNC, PID, payload, and a CRC16 that matches the reference (CRC-16/USB),
# then SE0 for 2 bits, J for 1 bit, and release.
# --------------------------------------------------------------------------------------------------
def crc16_usb(data):
    crc = 0xFFFF
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = (crc >> 1) ^ 0xA001 if crc & 1 else crc >> 1
    return crc ^ 0xFFFF


async def usb_capture(h, limit=8000):
    """Record (D+, D-) per clock from now until the lines are released after a packet."""
    line, seen = [], False
    for _ in range(limit):
        await h.clks(1)
        p = h.pad()
        line.append(p[7] + p[6])
        seen = seen or line[-1] == "10"
        if seen and line[-1] == "zz":
            break
    return line


def usb_check(h, line, pid, payload, stuffed, tag):
    """Decode one captured packet on its own and check it against SYNC, pid, payload, CRC16."""
    h.check(f"{tag}: D+/D- released after the packet", int(line[-1] == "zz"), 1)
    start_t = next(i for i, s in enumerate(line) if s == "10")     # first K: SYNC starts
    h.check(f"{tag}: idle J before the packet", int(all(s == "01" for s in line[start_t - 20:start_t])), 1)
    bad_edges = [t - start_t for t in range(start_t + 1, len(line))
                 if line[t] != line[t - 1] and (t - start_t) % 40]
    h.check(f"{tag}: every line change on the 40-cycle bit grid", len(bad_edges), 0)
    states = [line[start_t + 40 * k + 20] for k in range((len(line) - start_t) // 40)]
    bits, prev, ones, stuff_errs, n_stuffed, k = [], "01", 0, 0, 0, 0
    while k < len(states) and states[k] in ("01", "10"):
        bit = int(states[k] == prev)
        prev = states[k]
        if ones == 6:                         # stuffed bit: must be 0, and is dropped
            stuff_errs += bit
            n_stuffed += 1
            ones = 0
        else:
            bits.append(bit)
            ones = ones + 1 if bit else 0
        k += 1
    h.check(f"{tag}: EOP: SE0, SE0, J", int(states[k:k + 3] == ["00", "00", "01"]), 1)
    h.check(f"{tag}: stuffed bits are all 0", stuff_errs, 0)
    h.check(f"{tag}: stuffed bits", n_stuffed, stuffed)
    h.check(f"{tag}: whole bytes", len(bits) % 8, 0)
    got = [sum(bits[i + j] << j for j in range(8)) for i in range(0, len(bits) - 7, 8)]
    crc = crc16_usb(bytes(payload))
    want = [0x80, pid] + list(payload) + [crc & 0xFF, crc >> 8]
    h.dut._log.info(f"{tag}: bytes on the wire: " + " ".join(f"{b:02X}" for b in got))
    h.check(f"{tag}: byte count", len(got), len(want))
    for i, (g, w) in enumerate(zip(got, want)):
        h.check(f"{tag}: byte {i}", g, w)


def usb_stuff_count(pid, payload):
    """Stuffed bits the packet needs (an independent count, from the bit stream)."""
    crc = crc16_usb(bytes(payload))
    n = ones = 0
    for b in [0x80, pid] + list(payload) + [crc & 0xFF, crc >> 8]:
        for k in range(8):
            if (b >> k) & 1:
                ones += 1
                if ones == 6:
                    n, ones = n + 1, 0
            else:
                ones = 0
    return n


@cocotb.test()
async def test_usb_ls_tx(dut):
    h = await start(dut)
    h.check("CRC-16/USB reference (check value)", crc16_usb(b"123456789"), 0xB4C8)
    await h.set_halt(1)
    await h.load(assemble_file("usb_ls_tx.asm"))
    await h.load(assemble_file("usb_ls_packet.asm"), page=1)
    await h.write_config(0x00, 0x03)          # both cores enabled; all pins stay with core 0
    await h.run()
    usb_check(h, await usb_capture(h), 0xC3, [0xFC, 0xFF, 0x48], 2, "DATA0 FC FF 48")
    h.check("stuff count model agrees (FC ends with six 1s, FF has eight)",
            usb_stuff_count(0xC3, [0xFC, 0xFF, 0x48]), 2)
    h.summary()


# --------------------------------------------------------------------------------------------------
# USB packets chosen by the host: usb_packet.py writes core 1's program for any PID and payload.
# Core 0 (the line coder) keeps running; the host reloads only core 1 (one-core halt, nibbles on
# ui[3:0]) for each packet. Checks the generator reproduces usb_ls_packet.asm, then sends an empty
# DATA1, a full 8-byte DATA0 of 0xFF (stuffing in every byte) and a random 8-byte payload.
# --------------------------------------------------------------------------------------------------
@cocotb.test()
async def test_usb_host_payload(dut):
    sys.path.insert(0, os.path.join(os.path.dirname(__file__), "assembling"))
    from usb_packet import packet_asm
    h = await start(dut)
    h.check("generator reproduces usb_ls_packet.asm",
            int(assemble(packet_asm(0xC3, [0xFC, 0xFF, 0x48])) == assemble_file("usb_ls_packet.asm")), 1)
    rng = random.Random(int(os.environ.get("RAND_SEED", "1")))
    packets = [(0x4B, []), (0xC3, [0xFF] * 8), (0x4B, [rng.randint(0, 255) for _ in range(8)])]
    await h.set_halt(1)
    await h.load(assemble_file("usb_ls_tx.asm"))
    await h.load(assemble(packet_asm(*packets[0])), page=1)
    await h.write_config(0x00, 0x03)
    await h.run()
    for n, (pid, payload) in enumerate(packets):
        if n:
            await h.set_halt(1, core=1)           # core 0 keeps running, waiting in RECV
            await h.load(assemble(packet_asm(pid, payload)), page=1)
            h.set_resume(0)
            await h.set_halt(0)
        tag = f"packet {n} (PID {pid:02X}, {len(payload)} bytes)"
        usb_check(h, await usb_capture(h, 12000), pid, payload, usb_stuff_count(pid, payload), tag)
    h.summary()


# --------------------------------------------------------------------------------------------------
# Randomized programs against a Python model of the core (constrained random). Both cores run a
# random program at the same time, each on its own page and its own 4 pins. Each program loads
# every register with a random value, then runs a random mix of LDI, MOV, every ALU and unary op,
# DELAY, LOAD from a .word table, STORE then LOAD back, OUT_P with random masks (including the other
# core's pins, which must not change) and modes, forward JMPA/JMPB with random registers and
# conditions (taken or not), JMP, and CALLs to random subroutines; then it stops in a loop. Each
# core's marker pin goes low at the start and high at the end, so the host measures its exact cycle
# count; the model predicts it (every jump 2 cycles, LOAD and STORE 3, DELAY n). Afterwards every
# register of both cores and every pin is compared with the model.
# Seed: RAND_SEED (default 1), programs: RAND_PROGS (default 12). The seed is logged.
# --------------------------------------------------------------------------------------------------
import random  # noqa: E402

ALU_OPS = {"XOR": lambda a, b: a ^ b, "ADD": lambda a, b: (a + b) & 0xFF, "SUB": lambda a, b: (a - b) & 0xFF,
           "AND": lambda a, b: a & b, "OR": lambda a, b: a | b}
UNARY_OPS = {"NOT": lambda a: ~a & 0xFF, "SHR": lambda a: a >> 1, "ROR": lambda a: (a >> 1) | ((a & 1) << 7),
             "SWAP": lambda a: ((a << 4) | (a >> 4)) & 0xFF}
DATA_BASE, DATA_WORDS, STORE_BASE, STORE_WORDS = 0xC0, 20, 0xD0, 4   # table C0-D3; STOREs go to D0-D3


def random_program(rng, marker=0, owned=0x0F, n_main=40, n_subs=3):
    """One random program for a core that owns the pins in `owned`; pin `marker` goes low at the
    start and high at the end. Returns (asm, init regs, main, subs, data words)."""
    r = lambda lo=0: rng.randint(lo, 7)  # noqa: E731
    mbit = 1 << marker

    def alu():
        if rng.random() < 0.3:
            return ("UN", rng.choice(list(UNARY_OPS)), r(1), r())
        return ("ALU", rng.choice(list(ALU_OPS)), r(1), r(), r())

    main, subs = [], []
    for k in range(n_subs):
        subs.append((f"sub{k}", [alu() for _ in range(rng.randint(1, 4))]))
    label_n = 0
    for _ in range(n_main):
        kind = rng.choices(["LDI", "MOV", "ALU", "DELAY", "JMPA", "JMPB", "JMP", "CALL", "LOAD", "STORE", "OUTP"],
                           [3, 2, 8, 1, 2, 2, 1, 1, 2, 1, 2])[0]
        if kind == "LDI":
            main.append(("LDI", r(1), rng.randint(0, 255)))
        elif kind == "MOV":
            main.append(("MOV", r(1), r()))
        elif kind == "ALU":
            main.append(alu())
        elif kind == "DELAY":
            main.append(("DELAY", rng.randint(1, 6)))
        elif kind == "LOAD":
            main.append(("LDI", 6, DATA_BASE + rng.randrange(DATA_WORDS)))
            main.append(("LOAD", r(), 6, rng.choice("LH")))
        elif kind == "STORE":
            main.append(("LDI", 6, STORE_BASE + rng.randrange(STORE_WORDS)))
            main.append(("STORE", 6, r(), r()))
        elif kind == "OUTP":
            main.append(("LDI", 6, rng.randint(0, 255) & ~mbit))   # may name pins of the other core
            main.append(("OUTP", r(), 6, rng.choice(["HOLD", "ZERO", "Z"])))
        elif kind in ("JMPA", "JMPB", "JMP"):
            lab = f"L{label_n}"
            label_n += 1
            if kind == "JMPA":
                cond = rng.choice(["EQZ", "NEZ", "BIT1", "BIT0"])
                main.append(("LDI", 7, lab))
                main.append(("JMPA", r(), cond, rng.randint(0, 7), lab))
            elif kind == "JMPB":
                main.append(("LDI", 7, lab))
                main.append(("JMPB", r(), r(), rng.choice(["EQ", "NE", "LT", "GE"]), lab))
            else:
                main.append(("JMP", lab))
            for _ in range(rng.randint(1, 3)):          # skipped when the jump is taken
                main.append(alu())
            main.append(("LABEL", lab))
        else:
            main.append(("CALL", rng.choice(subs)[0]))

    lines = [f"        OUT_I 1, {mbit}", f"        OUT_I 0, {mbit}, Z     ; start: marker low, other pins released"]
    init = [rng.randint(0, 255) for _ in range(8)]
    for k in range(1, 8):
        lines.append(f"        LDI   R{k}, {init[k]}")

    def text(ins):
        t = ins[0]
        if t == "LDI":
            return f"LDI   R{ins[1]}, {ins[2]}"
        if t == "MOV":
            return f"MOV   R{ins[1]}, R{ins[2]}"
        if t == "ALU":
            return f"{ins[1]:<5} R{ins[2]}, R{ins[3]}, R{ins[4]}"
        if t == "UN":
            return f"{ins[1]:<5} R{ins[2]}, R{ins[3]}"
        if t == "DELAY":
            return f"DELAY {ins[1]}"
        if t == "LOAD":
            return f"LOAD  R{ins[1]}, R{ins[2]}, {ins[3]}"
        if t == "STORE":
            return f"STORE R{ins[1]}, R{ins[2]}, R{ins[3]}"
        if t == "OUTP":
            return f"OUT_P R{ins[1]}, R{ins[2]}, {ins[3]}"
        if t == "JMPA":
            bit = f" {ins[3]}" if ins[2] in ("BIT1", "BIT0") else ""
            return f"JMPA  R7, R{ins[1]}, {ins[2]}{bit}"
        if t == "JMPB":
            return f"JMPB  R7, R{ins[1]}, R{ins[2]}, {ins[3]}"
        if t == "JMP":
            return f"JMP   {ins[1]}"
        if t == "CALL":
            return f"CALL  {ins[1]}"
        raise ValueError(t)

    for ins in main:
        lines.append(f"{ins[1]}:" if ins[0] == "LABEL" else "        " + text(ins))
    lines += [f"        OUT_I 1, {mbit}        ; end: marker high", "end:    JMP   end"]
    for name, body in subs:
        lines.append(f"{name}:")
        lines += ["        " + text(b) for b in body] + ["        RET"]
    data = [rng.randint(0, 0xFFFF) for _ in range(DATA_WORDS)]
    lines.append(f"        .org  {DATA_BASE}")
    lines.append("        .word " + ", ".join(str(w) for w in data))
    return "\n".join(lines) + "\n", init, main, dict(subs), data


def label_addresses(asm):
    """Every instruction line of a random program is one word (labels and data come after)."""
    addr, out = 0, {}
    for line in asm.splitlines():
        t = line.split(";")[0].strip()
        if not t or t.startswith("."):
            continue
        if t.endswith(":"):
            out[t[:-1]] = addr
        else:
            if ":" in t:
                out[t.split(":")[0]] = addr
            addr += 1
    return out


def model_run(init, main, subs, addr, data, owned, marker):
    """Registers, cycle count between the two marker edges, and the final level of every owned pin
    other than the marker ('0', '1' or 'z')."""
    R = list(init)
    R[0] = 0
    mem = {DATA_BASE + k: w for k, w in enumerate(data)}
    pins = {p: "z" for p in range(8) if (owned >> p) & 1}
    cyc = 7                                             # the 7 LDIs after the start edge

    def wr(d, v):
        if d:
            R[d] = v & 0xFF

    def step(ins):
        nonlocal cyc
        t = ins[0]
        if t == "LDI":
            wr(ins[1], addr[ins[2]] if isinstance(ins[2], str) else ins[2])
        elif t == "MOV":
            wr(ins[1], R[ins[2]])
        elif t == "ALU":
            wr(ins[2], ALU_OPS[ins[1]](R[ins[3]], R[ins[4]]))
        elif t == "UN":
            wr(ins[2], UNARY_OPS[ins[1]](R[ins[3]]))
        elif t == "LOAD":
            w = mem[R[ins[2]]]
            wr(ins[1], w >> 8 if ins[3] == "H" else w)
            cyc += 2
        elif t == "STORE":
            mem[R[ins[1]]] = (R[ins[2]] << 8) | R[ins[3]]
            cyc += 2
        elif t == "OUTP":
            val, mask = R[ins[1]], R[ins[2]]
            for p in pins:
                if (mask >> p) & 1:
                    pins[p] = str((val >> p) & 1)
                elif ins[3] == "ZERO":
                    pins[p] = "0"
                elif ins[3] == "Z":
                    pins[p] = "z"
        cyc += ins[1] if t == "DELAY" else 1

    labels = {ins[1]: k for k, ins in enumerate(main) if ins[0] == "LABEL"}
    pc = 0
    while pc < len(main):
        ins = main[pc]
        t = ins[0]
        if t == "JMPA":
            v = R[ins[1]]
            ok = {"EQZ": v == 0, "NEZ": v != 0, "BIT1": (v >> ins[3]) & 1 == 1,
                  "BIT0": (v >> ins[3]) & 1 == 0}[ins[2]]
            cyc += 2
            if ok:
                pc = labels[ins[4]]
        elif t == "JMPB":
            a, b = R[ins[1]], R[ins[2]]
            ok = {"EQ": a == b, "NE": a != b, "LT": a < b, "GE": a >= b}[ins[3]]
            cyc += 2
            if ok:
                pc = labels[ins[4]]
        elif t == "JMP":
            cyc += 2
            pc = labels[ins[1]]
        elif t == "CALL":
            cyc += 2
            for b in subs[ins[1]]:
                step(b)
            cyc += 2                                     # RET
        elif t != "LABEL":
            step(ins)
        pc += 1
    del pins[marker]
    return R, cyc + 1, pins


# Core 0 owns pins 0-3 (marker 0), core 1 pins 4-7 (marker 4). Both run a random program at once,
# each on its own page; OUT_P masks also name the other core's pins, which must not change.
RAND_CORES = [(0, 0x0F), (4, 0xF0)]


@cocotb.test()
async def test_random_programs(dut):
    seed = int(os.environ.get("RAND_SEED", "1"))
    n = int(os.environ.get("RAND_PROGS", "12"))
    dut._log.info(f"RAND_SEED={seed} RAND_PROGS={n}")
    rng = random.Random(seed)
    h = await start(dut)
    words_all = 0
    for p in range(n):
        progs = []
        await h.set_halt(1)
        for c, (marker, owned) in enumerate(RAND_CORES):
            asm, init, main, subs, data = random_program(rng, marker, owned)
            words = assemble(asm)
            words_all += len(words)
            progs.append((asm, model_run(init, main, subs, label_addresses(asm), data, owned, marker)))
            await h.load(words, verify=False, page=c)
        await h.write_config(0x01, 0xF0)
        await h.write_config(0x00, 0x03)
        await h.run()
        t = {m: [None, None] for m, _ in RAND_CORES}
        for cyc in range(4000):
            await h.clks(1)
            for m in t:
                b = h.pad_bit(m)
                if t[m][0] is None and b == "0":
                    t[m][0] = cyc
                elif t[m][0] is not None and t[m][1] is None and b == "1":
                    t[m][1] = cyc
            if all(e[1] is not None for e in t.values()):
                break
        for c, (marker, owned) in enumerate(RAND_CORES):
            asm, (exp_regs, exp_cyc, exp_pins) = progs[c]
            s, e = t[marker]
            h.check(f"program {p} core {c}: cycles", None if e is None else e - s, exp_cyc, width=16)
            for k in range(1, 8):
                h.check(f"program {p} core {c}: R{k}", await view_core(h, c, V_REG, k), exp_regs[k])
            got = "".join(h.pad_bit(q) for q in sorted(exp_pins))
            want = "".join(exp_pins[q] for q in sorted(exp_pins))
            if got == want:
                dut._log.info(f"PASS  program {p} core {c}: pins {got}")
            else:
                dut._log.error(f"FAIL  program {p} core {c}: pins {got}, expected {want}")
                h.errors += 1
        if h.errors:
            for c, (asm, _) in enumerate(progs):
                dut._log.error(f"failing program, core {c}:\n" + asm)
            break
    dut._log.info(f"{n} program pairs, {words_all} words in all")
    h.summary()


# --------------------------------------------------------------------------------------------------
# SPI modes 0-3 in firmware (spi_modes.asm, full duplex). The slave model follows the mode strictly:
# CPHA 0 samples MOSI on the leading edge and shifts MISO on the trailing edge (first bit at CS
# fall); CPHA 1 shifts on the leading edge and samples on the trailing edge. It also checks the SCK
# idle level at both CS edges, 8 clock pulses, and that MOSI is stable for 2 cycles before each
# sampling edge.
# --------------------------------------------------------------------------------------------------
async def spi_mode_slave(h, cpol, cpha, reply, log, stop):
    idle = str(cpol)
    out = [(reply >> (7 - k)) & 1 for k in range(8)]
    got, lead, trail, nxt, unstable = 0, 0, 0, 0, 0
    prev_sck, prev_cs, mosi_hist = idle, "1", ["0", "0", "0"]
    while not stop[0]:
        await ClockCycles(h.dut.clk, 1)
        await Timer(1, unit="ns")
        sck, cs, mosi = h.pad_bit(1), h.pad_bit(3), h.pad_bit(0)
        if cs != prev_cs and {cs, prev_cs} == {"0", "1"}:
            log.setdefault("sck_at_cs", []).append(sck)
            if cs == "0" and cpha == 0:
                h.set_uio_bit(2, out[0])
                nxt = 1
        if cs == "0" and sck != prev_sck:
            leading = prev_sck == idle
            lead += leading
            trail += not leading
            sample = leading if cpha == 0 else not leading
            if sample:
                if len(set(mosi_hist[-2:] + [mosi])) != 1:
                    unstable += 1
                got = (got << 1) | (mosi == "1")
            elif nxt < 8:
                h.set_uio_bit(2, out[nxt])
                nxt += 1
        mosi_hist.append(mosi)
        prev_sck, prev_cs = sck, cs
    log.update(got=got, lead=lead, trail=trail, unstable=unstable)


@cocotb.test()
async def test_spi_modes(dut):
    h = await start(dut)
    src = open(os.path.join(os.path.dirname(__file__), "assembling", "spi_modes.asm")).read()
    for mode, reply in ((0, 0x3C), (1, 0x96), (2, 0x5A), (3, 0xC1)):
        cpol, cpha = mode >> 1, mode & 1
        prog = assemble(src.replace(".equ IDLE, 0", f".equ IDLE, {2 * cpol}")
                           .replace(".equ PHASE, 0", f".equ PHASE, {cpha}"))
        h.set_uio_bit(2, 0)
        await h.set_halt(1)
        await h.load(prog)
        log, stop = {}, [False]
        slave = cocotb.start_soon(spi_mode_slave(h, cpol, cpha, reply, log, stop))
        await h.run(V_PC)
        park = next(i for i, w in enumerate(prog) if w >> 11 == 0b11010 and (w & 0xFF) == i)
        await h.wait_for(lambda: h.uo() == park, 5000, "program reaches park")
        await h.clks(10)
        stop[0] = True
        await slave
        h.check(f"mode {mode}: slave received 0xA5", log["got"], 0xA5)
        h.check(f"mode {mode}: 8 leading and 8 trailing edges", log["lead"] * 16 + log["trail"], 8 * 16 + 8)
        h.check(f"mode {mode}: SCK at idle ({cpol}) at CS fall and rise",
                int(log.get("sck_at_cs") == [str(cpol)] * 2), 1)
        h.check(f"mode {mode}: MOSI stable before every sampling edge", log["unstable"], 0)
        await h.set_view(V_REG, 2)
        h.check(f"mode {mode}: R2 = slave reply", h.uo(), reply)
    h.summary()


# --------------------------------------------------------------------------------------------------
# PS/2 receive (ps2_rx.asm). The host model is a PS/2 device: it drives DATA and CLK (open-drain:
# the chip must never drive either pin), DATA changes in the middle of the CLK-high phase, the
# chip reads on the falling edge. Four frames, one with a wrong parity bit and one with a bad stop
# bit; the program stores {errors, byte} per frame from 0xF0, read back through the loader.
# The clock is fast here (200 cycles per bit) to keep the simulation short; WAIT does the timing.
# --------------------------------------------------------------------------------------------------
async def ps2_send(h, byte, half=100, parity_ok=True, stop=1):
    par = 1 ^ (bin(byte).count("1") & 1)
    if not parity_ok:
        par ^= 1
    bits = [0] + [(byte >> k) & 1 for k in range(8)] + [par, stop]
    for b in bits:
        h.set_uio_bit(0, b)                     # data changes while CLK is high
        await h.clks(half // 2)
        h.set_uio_bit(1, 0)
        await h.clks(half)
        h.set_uio_bit(1, 1)
        await h.clks(half // 2)
    h.set_uio_bit(0, 1)
    await h.clks(4 * half)


@cocotb.test()
async def test_ps2_rx(dut):
    h = await start(dut)
    h.set_uio_bit(0, 1)
    h.set_uio_bit(1, 1)                           # both lines idle high (pull-ups)
    await h.set_halt(1)
    await h.load(assemble_file("ps2_rx.asm"))
    await h.run()
    driven, stop = [], [False]

    async def watch():
        while not stop[0]:
            await h.clks(1)
            if h.pad_bit(0) != "z" or h.pad_bit(1) != "z":
                driven.append(1)
    w = cocotb.start_soon(watch())
    await h.clks(20)
    frames = [(0x1C, True, 1), (0xF0, True, 1), (0x1C, False, 1), (0x5A, True, 0)]
    for byte, pok, stp in frames:
        await ps2_send(h, byte, parity_ok=pok, stop=stp)
    stop[0] = True
    await w
    h.check("cycles the chip drove DATA or CLK", len(driven), 0)
    await h.set_halt(1)
    got = await h.read_mem(0xF0, 5)
    want = [0x001C, 0x00F0, 0x021C, 0x045A]
    for k, (g, wv) in enumerate(zip(got, want)):
        h.check(f"frame {k}: {{errors, byte}}", g, wv, 16)
    h.check("no fifth frame stored", int(got[4] not in want), 1)
    h.summary()


# --------------------------------------------------------------------------------------------------
# SWD read of DPIDR (swd_read.asm). The host model is the target: it checks the line reset
# (at least 50 ones), the request byte and its parity, that the chip releases SWDIO for the whole
# target phase (turnaround, ACK, data, parity, turnaround), then answers ACK OK and the ID with
# its parity. Run twice: a good parity, then a corrupted one that the program must flag.
# --------------------------------------------------------------------------------------------------
async def swd_target(h, value, good_parity, log, stop):
    bits = [1, 0, 0] + [(value >> k) & 1 for k in range(32)]
    bits.append((bin(value).count("1") & 1) ^ (0 if good_parity else 1))
    ones, max_ones, req, state, n, prev = 0, 0, [], "reset", 0, "1"
    contention = 0
    while not stop[0]:
        await ClockCycles(h.dut.clk, 1)
        await Timer(1, unit="ns")
        clk, dio = h.pad_bit(1), h.pad_bit(0)
        if state in ("target", "trn2") and dio != "z":
            contention += 1
        if prev == "0" and clk == "1":                 # rising edge
            if state == "reset":
                ones = ones + 1 if dio == "1" else 0
                max_ones = max(max_ones, ones)
                if dio == "0" and max_ones >= 50:
                    state = "idle"
            elif state == "idle":
                if dio == "1":
                    req, state = [1], "req"
            elif state == "req":
                req.append(int(dio == "1"))
                if len(req) == 8:
                    state, n = "trn", 0
            elif state == "trn":                       # turnaround edge: present ACK bit 0
                state = "target"
                h.set_uio_bit(0, bits[0])
                n = 1
            elif state == "target":
                if n < len(bits):
                    h.set_uio_bit(0, bits[n])
                    n += 1
                else:
                    state = "trn2"                     # the host samples parity on this edge
            elif state == "trn2":
                state = "done"                         # turnaround back: the host may drive again
            elif state == "done":
                log["after"] = log.get("after", 0) + 1
        prev = clk
    log.update(max_ones=max_ones, req=sum(b << k for k, b in enumerate(req)), contention=contention,
               state=state)


@cocotb.test()
async def test_swd_read(dut):
    h = await start(dut)
    idcode = 0x2BA01477
    prog = assemble_file("swd_read.asm")
    for good in (True, False):
        await h.set_halt(1)
        await h.load(prog)
        log, stop = {}, [False]
        t = cocotb.start_soon(swd_target(h, idcode, good, log, stop))
        await h.run(V_PC)
        park = next(i for i, w in enumerate(prog) if w >> 11 == 0b11010 and (w & 0xFF) == i)
        await h.wait_for(lambda: h.uo() == park, 20000, "program reaches park")
        stop[0] = True
        await t
        tag = "good parity" if good else "bad parity"
        h.check(f"{tag}: line reset of at least 50 ones", int(log["max_ones"] >= 50), 1)
        h.check(f"{tag}: request byte", log["req"], 0xA5)
        h.check(f"{tag}: chip released SWDIO during the target phase", log["contention"], 0)
        h.check(f"{tag}: transaction finished, idle cycles after", int(log["state"] == "done" and log.get("after", 0) == 8), 1)
        h.check(f"{tag}: ACK OK (R4)", await view_core(h, 0, V_REG, 4), 0x20)
        h.check(f"{tag}: parity flag (R3)", await view_core(h, 0, V_REG, 3), 0 if good else 1)
        await h.set_halt(1)
        h.check(f"{tag}: DPIDR read", sum(w << (16 * k) for k, w in enumerate(await h.read_mem(0xF0, 2))),
                idcode, 32)
        h.set_uio_bit(0, 0)
    h.summary()


# --------------------------------------------------------------------------------------------------
# LOAD and the unary ALU ops (SHR, ROR, SWAP). LOAD reads a byte of a word of the data page: a .word
# table, a word STOREd just before (read after write), and page 1 after PAGE DATA, 1. Writing R0 is
# dropped. Cost: LOAD takes 3 cycles (edge gaps, as in test_store_cost), and the next instruction
# can use the loaded register at once.
# --------------------------------------------------------------------------------------------------
ASM_LOAD = """
        LDI   R1, table
        OUT_I 0, 0x01
        DELAY 20
        OUT_I 1, 0x01       ; edge 0
        OUT_I 0, 0x01       ; edge 1: baseline
        LOAD  R2, R1, H     ; 0xA7
        OUT_I 1, 0x01       ; edge 2: LOAD costs 3
        LOAD  R3, R1, L     ; 0x3C
        ADD   R4, R2, R3    ; uses R3 at once: E3
        OUT_I 0, 0x01       ; edge 3: 3 + 1 + 1
        SHR   R5, R2        ; 53
        ROR   R6, R2        ; D3
        SWAP  R7, R2        ; 7A
        LOAD  R0, R1, H     ; dropped
        STORE R1, R3, R5    ; table = 3C53
        LOAD  R1, R1, L     ; read after write: 53 (R1 is the address and the result)
        LDI   R2, 0x10
        PAGE  DATA, 1
        LOAD  R2, R2, H     ; page 1 word 10 high byte: 0x96
        NOT   R3, R2        ; 69
        OUT_I 1, 0x01       ; edge 4
park:   JMP   park
table:  .word 0xA73C
"""


@cocotb.test()
async def test_load_shift(dut):
    h = await start(dut)
    await h.set_halt(1)
    await h.load([0x9600 | k for k in range(0x11)], page=1)   # word 10 of page 1 = 0x9610
    await h.load(assemble(ASM_LOAD))
    await h.run()
    await h.wait_for(lambda: h.pad_bit(0) == "0", 100, "pin 0 driven low")
    edges, prev, cyc = [], "0", 0
    while len(edges) < 5 and cyc < 300:
        await h.clks(1)
        cyc += 1
        now = h.pad_bit(0)
        if now != prev:
            edges.append(cyc)
        prev = now
    h.check("pin 0 edges seen", len(edges), 5)
    for i, (name, gap) in enumerate([("baseline", 1), ("LOAD", 4), ("LOAD + ADD on its result", 5)]):
        if i + 1 < len(edges):
            h.check(f"cycles between edges, {name}", edges[i + 1] - edges[i], gap)
    for k, v in [(1, 0x53), (2, 0x96), (3, 0x69), (4, 0xE3), (5, 0x53), (6, 0xD3), (7, 0x7A)]:
        await h.set_view(V_REG, k)
        h.check(f"R{k}", h.uo(), v)
    h.summary()


# --------------------------------------------------------------------------------------------------
# LOAD Rd, Ra+: the byte goes to Rd and Ra steps to the next word; still 3 cycles; Rd = Ra keeps the
# loaded byte. WAIT Rp, Rm, Rt: times out after Rt periods of RATE (Rt * N + 1 cycles, Rt = 0 after),
# ends early on a match (Rt = periods left), and with Rt = 0 only tests the pins (1 after a match).
# --------------------------------------------------------------------------------------------------
ASM_LOAD_INC = """
        LDI   R1, 0x10
        LOAD  R2, R1+, L      ; 0x34, R1 = 0x11
        LOAD  R3, R1+, H      ; 0x56, R1 = 0x12
        LOAD  R4, R1, L       ; 0xBC, R1 stays 0x12
        LDI   R6, 0x10
        LOAD  R6, R6+, H      ; Rd = Ra: the loaded 0x12 wins over 0x11
        OUT_I 1, 0x01
        LOAD  R7, R1+, L      ; 0xBC, R1 = 0x13
        OUT_I 0, 0x01         ; 4 cycles after the edge above
park:   JMP   park
        .org  0x10
        .word 0x1234, 0x5678, 0x9ABC
"""


async def pin0_edges(h, n, limit=400):
    edges, prev, cyc = [], h.pad_bit(0), 0
    while len(edges) < n and cyc < limit:
        await h.clks(1)
        cyc += 1
        now = h.pad_bit(0)
        if now != prev:
            edges.append(cyc)
        prev = now
    return edges


@cocotb.test()
async def test_load_increment(dut):
    h = await start(dut)
    await h.set_halt(1)
    await h.load(assemble(ASM_LOAD_INC))
    h.set_uio(0)
    await h.run()
    edges = await pin0_edges(h, 2)
    h.check("pin 0 edges seen", len(edges), 2)
    if len(edges) == 2:
        h.check("LOAD Ra+ takes 3 cycles (edge gap 4)", edges[1] - edges[0], 4)
    for k, v in [(1, 0x13), (2, 0x34), (3, 0x56), (4, 0xBC), (6, 0x12), (7, 0xBC)]:
        await h.set_view(V_REG, k)
        h.check(f"R{k}", h.uo(), v)
    h.summary()


ASM_WAIT_TO = """
        LDI   R6, 0
        LDI   R7, 10
        RATE  R6, R7          ; N = 10 clocks
        LDI   R1, 0x02        ; pattern: pin 1 high
        LDI   R2, 0x02        ; mask: pin 1
        LDI   R3, 5
        OUT_I 1, 0x01         ; edge 1
        WAIT  R1, R2, R3      ; pin 1 stays low: times out, 5 * 10 + 1 cycles
        OUT_I 0, 0x01         ; edge 2
        MOV   R4, R3          ; 0: timed out
        LDI   R3, 200
        OUT_I 1, 0x01         ; edge 3
        WAIT  R1, R2, R3      ; the host raises pin 1: ends early
        OUT_I 0, 0x01         ; edge 4
        MOV   R5, R3          ; periods left
        LDI   R3, 0
        WAIT  R1, R2, R3      ; Rt = 0 and a match: 1 cycle, R3 = 1
        MOV   R6, R3
        LDI   R1, 0
        LDI   R3, 0
        WAIT  R1, R2, R3      ; Rt = 0, no match: 1 cycle, R3 = 0
        MOV   R7, R3
        WAIT  R1, R2          ; plain WAIT: pin 1 low again
        OUT_I 1, 0x01         ; edge 5
park:   JMP   park
"""


@cocotb.test()
async def test_wait_timeout(dut):
    h = await start(dut)
    await h.set_halt(1)
    await h.load(assemble(ASM_WAIT_TO))
    h.set_uio(0)
    await h.run()
    edges = await pin0_edges(h, 3)
    h.check("edges 1-3 seen", len(edges), 3)
    if len(edges) >= 2:
        h.check("timed-out WAIT: 5 * 10 + 1 cycles (edge gap 52)", edges[1] - edges[0], 52)
    await h.clks(30)
    h.set_uio(0x02)                       # pin 1 high: the second WAIT matches
    more = await pin0_edges(h, 1)
    h.check("edge 4 seen", len(more), 1)
    await h.clks(20)
    h.set_uio(0x00)                       # pin 1 low: the plain WAIT ends
    last = await pin0_edges(h, 1)
    h.check("edge 5 (plain WAIT still works)", len(last), 1)
    await h.set_view(V_REG, 4)
    h.check("R4: 0 after a timeout", h.uo(), 0)
    await h.set_view(V_REG, 5)
    left = h.uo()
    dut._log.info(f"periods left after the early match: {left}")
    h.check("R5: periods left after a match (about 200 - 3)", int(194 <= left <= 199), 1)
    await h.set_view(V_REG, 6)
    h.check("R6: Rt = 0 with a match gives 1", h.uo(), 1)
    await h.set_view(V_REG, 7)
    h.check("R7: Rt = 0 without a match gives 0", h.uo(), 0)
    h.summary()


# --------------------------------------------------------------------------------------------------
# HALT in any cycle of a LOAD: the halted core neither loses nor repeats the load. The loader is
# pointed elsewhere while halted, so the memory output then shows other data.
# --------------------------------------------------------------------------------------------------
ASM_LOAD_HALT = """
        LDI   R1, table
        LDI   R5, 1
        LOAD  R2, R1, H
        LOAD  R3, R1, L
        ADD   R4, R2, R3
        LOAD  R5, R1, L     ; overwrite R5
        ADD   R6, R5, R5
        LOAD  R7, R1+, H    ; R1 = table + 1, exactly once
        OUT_I 1, 0x01
park:   JMP   park
table:  .word 0x2117
"""


@cocotb.test()
async def test_load_halt(dut):
    h = await start(dut)
    prog = assemble(ASM_LOAD_HALT)
    table = len(prog) - 1
    for k in range(0, 28):
        await h.set_halt(1)
        await h.load(prog)
        h.set_uio(0)
        await h.run(resume=0)
        await h.clks(k)
        h._set_ui_bit(7, 1)         # HALT straight away (halt mode ui[6] = 0: all cores)
        await h.clks(SETTLE)
        await h.set_load(1)
        await h.send_byte(0x05)     # memory output: another word while halted
        await h.set_load(0)
        await h.clks(20)
        await h.run(resume=1)
        await h.clks(60)
        for r, v in [(1, table + 1), (2, 0x21), (3, 0x17), (4, 0x38), (5, 0x17), (6, 0x2E), (7, 0x21)]:
            await h.set_view(V_REG, r)
            h.check(f"halt after {k} clocks: R{r}", h.uo(), v)
        if h.errors:
            break
    h.summary()


# --------------------------------------------------------------------------------------------------
# The demo-board host script (host/flexpio_host.py) against the simulated chip, without a board.
# FakeBoard replaces only the Board class (the ttboard SDK calls); everything else is the real
# script, run in a thread through cocotb's bridge/resume: each pin write waits a few clocks, and
# time.sleep_us/sleep_ms wait clocks. It runs the script's own load with readback (all-core mode),
# run with a debug view, config writes and the UART bridge demo (a byte in on pin 1 comes out on pin 4), the USB demo and
# usb_send, which reloads core 1 alone in nibble mode while core 0 keeps running.
# --------------------------------------------------------------------------------------------------
from cocotb.task import bridge, resume  # noqa: E402


def fake_board(dut):
    @resume
    async def settle(n=2):
        await ClockCycles(dut.clk, n)
        await Timer(1, unit="ns")

    @resume
    async def reset():
        dut.rst_n.value = 0
        await ClockCycles(dut.clk, 10)
        dut.rst_n.value = 1
        await ClockCycles(dut.clk, 10)

    class FakeTime:
        @staticmethod
        def sleep_us(n):
            settle(max(6, n))           # >= 5 clocks, as the script expects of 2 us at 60 MHz

        @staticmethod
        def sleep_ms(n):
            settle(20)

    class TT:
        def reset_project(self, on):
            if on:
                reset()

    class FakeBoard:
        def __init__(self):
            self.tt = TT()
            self.drive = False

        def ui(self, v):
            dut.ui_in.value = v
            settle()

        def uo(self):
            return dut.uo_out.value.to_unsigned()

        def uio_drive(self, on):
            self.drive = on

        def uio(self, v):
            assert self.drive, "host wrote uio without driving it"
            dut.uio_in.value = v
            settle()

    return FakeBoard, FakeTime


@cocotb.test()
async def test_host_script(dut):
    import tempfile
    sys.path.insert(0, os.path.join(os.path.dirname(__file__), "host"))
    sys.path.insert(0, os.path.join(os.path.dirname(__file__), "assembling"))
    import flexpio_host
    from assembler import to_hex
    from usb_packet import packet_asm
    h = await start(dut)
    FakeBoard, FakeTime = fake_board(dut)
    flexpio_host.time = FakeTime
    tmp = tempfile.mkdtemp()
    for name in ["uart_full_duplex_rx", "uart_full_duplex_tx", "usb_ls_tx", "usb_ls_packet"]:
        with open(os.path.join(tmp, name + ".hex"), "w") as f:
            f.write(to_hex(assemble_file(name + ".asm")))
    with open(os.path.join(tmp, "pkt.hex"), "w") as f:
        f.write(to_hex(assemble(packet_asm(0x4B, [0x12, 0x34]))))
    cwd = os.getcwd()
    os.chdir(tmp)
    out = {}

    @bridge
    def part1():
        fp = flexpio_host.FlexPIO(FakeBoard())
        fp.halt()
        words = [(0x1111 * k) & 0xFFFF for k in range(1, 9)]
        fp.load(words)                              # raises on a readback mismatch
        out["mem"] = fp.read_mem(2, 3)
        fp.load(assemble("LDI R3, 0x5C\npark: JMP park"))
        fp.run(view=1, reg=3)
        out["r3"] = fp.view(1, reg=3)
        return fp

    try:
        fp = await part1()
        h.check("script: load with readback, then run: R3", out["r3"], 0x5C)
        h.check("script: read_mem(2, 3)", int(out["mem"] == [0x3333, 0x4444, 0x5555]), 1)

        h.set_uio(0x02)                             # RX idles high from here
        await bridge(lambda: fp.demo_uart_bridge())()
        h.set_uio(0x02)
        await h.clks(50)
        ideal = 60e6 / 115200
        tx, stop = [], [False]
        rec = cocotb.start_soon(record_pin(dut, 4, tx, stop))
        for b in (0xA5, 0x3C):
            await uart_send(h, 1, b, ideal)
        await h.clks(int(25 * ideal))
        stop[0] = True
        await rec
        frames = uart_decode(tx)
        h.check("script UART bridge: frames out on pin 4", len(frames), 2)
        for (t, s, data, e), b in zip(frames, (0xA5, 0x3C)):
            h.check(f"script UART bridge: byte {b:02X}", data, b)

        h.set_uio(0)
        await bridge(lambda: fp.demo_usb())()
        usb_check(h, await usb_capture(h, 12000), 0xC3, [0xFC, 0xFF, 0x48], 2, "script demo_usb")
        await bridge(lambda: fp.usb_send("pkt.hex"))()
        usb_check(h, await usb_capture(h, 12000), 0x4B, [0x12, 0x34],
                  usb_stuff_count(0x4B, [0x12, 0x34]), "script usb_send")
        h.check("script: SELFTEST words = selftest.asm", int(flexpio_host.SELFTEST == assemble_file("selftest.asm")), 1)
        bad = await bridge(lambda: fp.check_all(["uart_full_duplex_rx", "usb_ls_tx", "missing"]))()
        h.check("script check_all: only the missing file fails", int([n for n, _ in bad] == ["missing"]), 1)
        h.set_uio(0)
        await bridge(lambda: fp.halt())()
        bad = await bridge(lambda: fp.check_all(files=False))()
        h.check("script check_all: self-test on both cores", len(bad), 0)
        got = await bridge(lambda: fp.results(1, addr=11))()      # selftest's table word 0xC33C
        h.check("script results(): one-core halt, read, resume", got[0], 0x3C)
        h.check("script results(): core 0 runs again (R7)", await bridge(lambda: fp.view(1, reg=7))(), 0xC3)
    finally:
        os.chdir(cwd)
    h.summary()


# --------------------------------------------------------------------------------------------------
# WS2812 / NeoPixel (ws2812.asm): 800 kHz on pin 0, colours read from a .word table with LOAD.
# The host decodes the line on its own: rising edges exactly 75 cycles apart inside a frame, every
# high pulse 24 cycles (0) or 48 (1) (the LED tolerance is +-9 cycles: these are exact), 72 bits =
# the 9 table bytes MSB first, then a low reset of more than 50 us (3000 cycles) and the same frame again.
# --------------------------------------------------------------------------------------------------
WS2812_BYTES = [0xFF, 0x00, 0x80, 0x12, 0x34, 0x56, 0xA5, 0x5A, 0x0F]


@cocotb.test()
async def test_ws2812(dut):
    h = await start(dut)
    await h.set_halt(1)
    await h.load(assemble_file("ws2812.asm"))
    await h.run()
    line, stop = [], [False]
    rec = cocotb.start_soon(record_pin(dut, 0, line, stop))
    await h.clks(2 * (72 * 75 + 3600) + 200)
    stop[0] = True
    await rec
    rises = [t for t in range(1, len(line)) if line[t] == "1" and line[t - 1] != "1"]
    frames, cur = [], [rises[0]]
    for a, b in zip(rises, rises[1:]):
        if b - a > 1000:
            frames.append((cur, b - a))
            cur = []
        cur.append(b)
    h.check("frames seen (with the reset between)", int(len(frames) >= 1), 1)
    for f, (r, gap) in enumerate(frames[:2]):
        h.check(f"frame {f}: bits", len(r), 72)
        h.check(f"frame {f}: bit periods not 75 cycles", sum(b - a != 75 for a, b in zip(r, r[1:])), 0)
        widths = [next(k for k in range(t, len(line)) if line[k] != "1") - t for t in r]
        h.check(f"frame {f}: pulses not 24 or 48 cycles", sum(w not in (24, 48) for w in widths), 0)
        bits = [int(w == 48) for w in widths]
        got = [sum(bits[8 * i + k] << (7 - k) for k in range(8)) for i in range(len(bits) // 8)]
        h.check(f"frame {f}: bytes", int(got == WS2812_BYTES), 1)
        dut._log.info(f"frame {f}: " + " ".join(f"{b:02X}" for b in got))
        h.check(f"frame {f}: reset low > 3000 cycles", int(gap - widths[-1] > 3000), 1)
    h.summary()


# --------------------------------------------------------------------------------------------------
# 1-Wire Read ROM (onewire_rom.asm) against an event-driven device model on pin 0. The bus is a
# wired AND: low when the chip drives 0 or the device pulls; the chip must never drive it high.
# The device checks the reset pulse (>= 480 us), answers with a 120 us presence pulse, decodes the
# command from the low time of each slot (< 15 us = 1), then answers 64 read slots with its ROM
# code (holds the bus low for 30 us for a 0). The program stores the ROM and the presence flag.
# --------------------------------------------------------------------------------------------------
from cocotb.triggers import Edge, First  # noqa: E402
from cocotb.utils import get_sim_time  # noqa: E402

CLK_NS = 10                               # simulation clock period
SIM_MHZ = 12                              # the timed examples are assembled for a 12 MHz clock in
US_NS = SIM_MHZ * CLK_NS                  # simulation (5x fewer cycles); one microsecond in sim time


def assemble_for_mhz(name, pad_name, mhz=SIM_MHZ, overhead=4):
    """Assemble a timed example for another clock: its `.equ pad_name` is MHz - overhead."""
    with open(os.path.join(os.path.dirname(__file__), "assembling", name)) as f:
        src = f.read()
    src, n = re.subn(rf"(\.equ\s+{pad_name}\s*,\s*)\d+", rf"\g<1>{mhz - overhead}", src, flags=re.I)
    assert n == 1, f"{pad_name} not found in {name}"
    return assemble(src)


def crc8_maxim(data):
    crc = 0
    for b in data:
        for _ in range(8):
            mix = (crc ^ b) & 1
            crc >>= 1
            if mix:
                crc ^= 0x8C
            b >>= 1
    return crc


async def onewire_device(h, rom, log, present=True):
    dut = h.dut
    pull = [False]
    log.update(high_driven=0, lows=[], cmd=None)

    def line_update():
        m = h.pad_bit(0)
        log["high_driven"] += m == "1"
        h.set_uio_bit(0, 0 if (m == "0" or pull[0]) else 1)

    async def change():
        await First(Edge(dut.uio_oe), Edge(dut.uio_out))
        line_update()

    async def master_low():
        while h.pad_bit(0) != "0":
            await change()
        t0 = get_sim_time("ns")
        return t0

    async def master_release():
        while h.pad_bit(0) == "0":
            await change()
        return get_sim_time("ns")

    line_update()
    t0 = await master_low()
    log["reset_us"] = (await master_release() - t0) / US_NS
    if present:
        await Timer(30 * US_NS, unit="ns")
        pull[0] = True
        line_update()
        await Timer(120 * US_NS, unit="ns")
        pull[0] = False
        line_update()
    cmd = 0
    for k in range(8):
        t0 = await master_low()
        low = (await master_release() - t0) / US_NS
        log["lows"].append(low)
        cmd |= (low < 15) << k
    log["cmd"] = cmd
    bits = [(rom[i // 8] >> (i % 8)) & 1 for i in range(64)]
    for b in bits:
        t0 = await master_low()
        if not b:
            pull[0] = True
            line_update()
            await Timer(30 * US_NS, unit="ns")
            pull[0] = False
            line_update()
        await master_release()
    log["done"] = True


@cocotb.test()
async def test_onewire(dut):
    h = await start(dut)
    rom = [0x28, 0xA2, 0x5C, 0x7E, 0x0B, 0x00, 0x00]
    rom.append(crc8_maxim(rom))
    h.check("CRC8 reference (Maxim app note 27 example)",
            crc8_maxim([0x02, 0x1C, 0xB8, 0x01, 0x00, 0x00, 0x00]), 0xA2)
    await h.set_halt(1)
    await h.load(assemble_for_mhz("onewire_rom.asm", "US_PAD"))
    log = {}
    dev = cocotb.start_soon(onewire_device(h, rom, log))
    await h.run()
    for _ in range(100):
        await h.clks(SIM_MHZ * 100)
        if log.get("done"):
            break
    await h.clks(SIM_MHZ * 100)
    h.check("device saw the whole transaction", int(log.get("done", False)), 1)
    dev.cancel()
    await h.set_halt(1)
    h.check("chip never drove the bus high", log["high_driven"], 0)
    h.check("reset pulse >= 480 us", int(log["reset_us"] >= 480), 1)
    h.check("command Read ROM", log["cmd"] or 0, 0x33)
    ok = all((1 <= t <= 15) or (60 <= t <= 120) for t in log["lows"])
    h.check("write slots: 1-15 us (1) or 60-120 us (0) low", int(ok), 1)
    got = await h.read_mem(0xF0, 9)
    h.check("presence flag (0 = present)", got[8], 0)
    for i in range(8):
        h.check(f"ROM byte {i}", got[i], rom[i], 16)
    h.summary()


@cocotb.test()
async def test_onewire_no_device(dut):
    """Nothing on the bus: the pull-up keeps it high. The program must store presence = 1 and stop:
    no slot after the reset pulse."""
    h = await start(dut)
    await h.set_halt(1)
    await h.load(assemble_for_mhz("onewire_rom.asm", "US_PAD"))
    lows = []

    async def watch():
        while True:
            await First(Edge(dut.uio_oe), Edge(dut.uio_out))
            m = h.pad_bit(0)
            h.set_uio_bit(0, 0 if m == "0" else 1)
            if m == "0":
                lows.append(get_sim_time("ns"))
    h.set_uio_bit(0, 1)
    w = cocotb.start_soon(watch())
    await h.run()
    await h.clks(SIM_MHZ * 3000)                 # reset + presence window + 2 ms
    w.cancel()
    await h.set_halt(1)
    h.check("only the reset pulse pulled the bus low", len(lows), 1)
    got = await h.read_mem(0xF8, 1)
    h.check("presence flag (1 = no device)", got[0], 1)
    h.summary()


async def ds18b20_device(h, scratch, log, busy_slots=5):
    """DS18B20 on pin 0: presence after every reset, ROM command (only Skip ROM 0xCC), then a
    function: Convert T (0x44: the next busy_slots read slots answer 0, then 1) or Read
    Scratchpad (0xBE: the 9 bytes, LSB first). Logs every command byte."""
    dut = h.dut
    pull = [False]
    log.update(high_driven=0, cmds=[], resets=0, bad_slots=0)

    def line_update():
        m = h.pad_bit(0)
        log["high_driven"] += m == "1"
        h.set_uio_bit(0, 0 if (m == "0" or pull[0]) else 1)

    async def change():
        await First(Edge(dut.uio_oe), Edge(dut.uio_out))
        line_update()

    async def low_time():
        while h.pad_bit(0) != "0":
            await change()
        t0 = get_sim_time("ns")
        while h.pad_bit(0) == "0":
            await change()
        return (get_sim_time("ns") - t0) / US_NS

    async def send_bit(b):
        while h.pad_bit(0) != "0":
            await change()
        if not b:
            pull[0] = True
            line_update()
            await Timer(30 * US_NS, unit="ns")
            pull[0] = False
            line_update()
        t = await low_time() if h.pad_bit(0) == "0" else 0
        if t > 15:
            log["bad_slots"] += 1

    line_update()
    while True:
        t = await low_time()
        if t < 480:
            log["bad_slots"] += 1                 # a slot where a reset was due
            continue
        log["resets"] += 1
        await Timer(30 * US_NS, unit="ns")
        pull[0] = True
        line_update()
        await Timer(120 * US_NS, unit="ns")
        pull[0] = False
        line_update()
        for _ in range(2):                        # ROM command, function command
            cmd = 0
            for k in range(8):
                low = await low_time()
                if not (1 <= low <= 15 or 60 <= low <= 120):
                    log["bad_slots"] += 1
                cmd |= (low < 15) << k
            log["cmds"].append(cmd)
            if cmd != 0xCC:
                break
        if cmd == 0x44:
            for i in range(busy_slots + 1):
                await send_bit(i == busy_slots)
            log["converted"] = log.get("converted", 0) + 1
        elif cmd == 0xBE:
            for i in range(72):
                await send_bit((scratch[i // 8] >> (i % 8)) & 1)
            log["reads"] = log.get("reads", 0) + 1


@cocotb.test()
async def test_ds18b20(dut):
    """ds18b20_temp.asm against the DS18B20 model at -10.125 C (0xFF5E): commands in order, the
    conversion polled to the end, the 9 scratchpad bytes stored, and the host decoding them."""
    h = await start(dut)
    scratch = [0x5E, 0xFF, 0x4B, 0x46, 0x7F, 0xFF, 0x02, 0x10]
    scratch.append(crc8_maxim(scratch))
    await h.set_halt(1)
    await h.load(assemble_for_mhz("ds18b20_temp.asm", "US_PAD"))
    log = {}
    dev = cocotb.start_soon(ds18b20_device(h, scratch, log))
    await h.run()
    for _ in range(200):
        await h.clks(SIM_MHZ * 100)
        if log.get("reads"):
            break
    await h.clks(SIM_MHZ * 200)
    dev.cancel()
    await h.set_halt(1)
    h.check("chip never drove the bus high", log["high_driven"], 0)
    h.check("all slots well formed", log["bad_slots"], 0)
    h.check("commands CC 44 CC BE", int(log["cmds"][:4] == [0xCC, 0x44, 0xCC, 0xBE]), 1)
    h.check("one conversion", log.get("converted", 0), 1)
    h.check("one scratchpad read", log.get("reads", 0), 1)
    got = await h.read_mem(0xF0, 10)
    h.check("presence flag (0 = present)", got[9], 0)
    for i in range(9):
        h.check(f"scratchpad byte {i}", got[i], scratch[i], 16)
    sys.path.insert(0, os.path.join(os.path.dirname(__file__), "host"))
    import flexpio_host
    h.check("host decodes -10.125 C (x16)", int(flexpio_host.ds18b20_celsius(got[:9]) * 16) & 0xFFFF, 0xFF5E, 16)
    bad = list(got[:9])
    bad[0] ^= 1
    h.check("host rejects a bad CRC", int(flexpio_host.ds18b20_celsius(bad) is None), 1)
    h.summary()


# --------------------------------------------------------------------------------------------------
# NEC infrared decoder (nec_ir.asm). The host plays an IR receiver's output on pin 0 (idle high,
# low during a mark): a good frame, a repeat code (must be ignored), noise (a short mark), and a
# frame with a corrupted command. The decoder must count 2 frames and flag the second. Assembled
# for a 0.5 MHz clock (10 us = 5 cycles) to keep the simulation short; NEC frames last 68 ms.
# --------------------------------------------------------------------------------------------------
IR_MHZ = 0.5


async def nec_send(h, raw=None, repeat=False, noise=False):
    us = lambda t: Timer(round(t * IR_MHZ * CLK_NS * 1000), unit="ps")  # noqa: E731

    async def mark(t):
        h.set_uio_bit(0, 0)
        await us(t)
        h.set_uio_bit(0, 1)

    if noise:
        await mark(800)
        await us(5000)
        return
    await mark(9000)
    await us(2250 if repeat else 4500)
    if not repeat:
        for b in raw:
            for k in range(8):
                await mark(562.5)
                await us(1687.5 if (b >> k) & 1 else 562.5)
    await mark(562.5)
    await us(20000)


@cocotb.test()
async def test_nec_ir(dut):
    h = await start(dut)
    h.set_uio_bit(0, 1)
    await h.set_halt(1)
    await h.load(assemble_for_mhz("nec_ir.asm", "T10_PAD", mhz=round(10 * IR_MHZ)))
    await h.run()
    await h.clks(20)

    async def result():
        await h.set_halt(1)
        got = await h.read_mem(0xF0, 3)
        h.set_uio_bit(0, 1)                 # the loader used uio: the IR line idles high again
        h.set_uio(0x01)
        await h.run(resume=1)
        return got

    await nec_send(h, [0x04, 0xFB, 0x08, 0xF7])
    got = await result()
    h.check("frame 1: {errors, command}", got[0], 0x0008, 16)
    h.check("frame 1: address", got[1], 0x0004, 16)
    h.check("frame 1: frames decoded", got[2], 1, 16)
    await nec_send(h, repeat=True)
    await nec_send(h, noise=True)
    await nec_send(h, [0x9A, 0x65, 0x5C, 0xA2])       # ~0x5C = 0xA3: command check fails
    got = await result()
    h.check("frame 2: {errors, command} (command check failed)", got[0], 0x025C, 16)
    h.check("frame 2: address", got[1], 0x009A, 16)
    h.check("frames decoded (repeat code and noise ignored)", got[2], 2, 16)
    h.summary()
