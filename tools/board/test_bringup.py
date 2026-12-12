"""Runs tools/board/bringup.py against the RTL, with test.py's simulated demo board.

Run from test/ (tools/board/run_sim.sh does this):
    make COCOTB_TEST_MODULES=test_bringup PYTHONPATH=../tools/board:../test/host:.
The clock sweep and the RP2350 pin read-back need the real SDK; the pin step is checked here
instead by watching uio_out/uo_out directly.
"""
import os
import sys

import cocotb
from cocotb.task import bridge
from cocotb.triggers import ClockCycles

HERE = os.path.dirname(os.path.abspath(__file__))
from test import setup, fake_board, assemble  # noqa: E402  (test/test.py: board fake and assembler)
import flexpio_host  # noqa: E402
import bringup  # noqa: E402


def asm(name):
    with open(os.path.join(HERE, name)) as f:
        return assemble(f.read())


@cocotb.test()
async def test_bringup_script(dut):
    """Every bring-up step passes on the simulated board, and fails on a broken chip."""
    assert bringup.ECHO == asm("echo.asm"), "ECHO words differ from echo.asm"
    assert bringup.PINWALK == asm("pinwalk.asm"), "PINWALK words differ from pinwalk.asm"
    await setup(dut)
    FakeBoard, FakeTime = fake_board(dut)
    flexpio_host.time = FakeTime
    log = []
    b = await bridge(lambda: bringup.Bringup(flexpio_host.FlexPIO(FakeBoard()), log.append))()
    # smaller memory sweeps keep the simulation short; the board runs them in full
    bringup.DMEM_BYTES, bringup.IMEM_WORDS = 256, 32
    res = await bridge(lambda: b.run())()
    dut._log.info("\n".join(log))
    assert all(res.values()), log
    assert log[-1] == "bring-up: all passed", log

    # the pin step, checked on the chip's outputs
    fp = b.fp
    await bridge(lambda: (fp.halt(), fp.give_pins(), fp.clear_flags(), fp.write_imem(0, 0, bringup.PINWALK),
                          fp.restart(1)))()
    for v in [0x01, 0x80, 0x5A, 0xFE]:
        got = await bridge(lambda: (fp.xfer([0x40, 0, v]), b._pop(0))[1])()
        assert got == [v], (v, got)
        await ClockCycles(dut.clk, 4)
        assert int(dut.uio_out.value) == v and int(dut.uio_oe.value) == 0xFF, (v, dut.uio_out.value)
        assert int(dut.uo_out.value) & 0x7F == v & 0x7F, (v, dut.uo_out.value)
    assert await bridge(lambda: fp.flags())() == 0

    # a broken chip: data memory stuck at one value must fail the dmem step
    orig = b.fp.read_dmem
    b.fp.read_dmem = lambda addr, n: [0] * n
    bad = await bridge(lambda: b.dmem())()
    b.fp.read_dmem = orig
    assert bad, "dmem step passed with a dead read path"
