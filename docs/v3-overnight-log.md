# v3 overnight log (2026-12-07 → 12-08)

You asked me to keep working on the v3 refactor while you slept, make the decisions, leave checkpoints, and write it all down. This file is that record. Read the **Summary** first. Everything below it is detail you only need if you want to check or reverse something.

## Summary

- **v3 is built and works in simulation.** Branch `v3` (pushed). All 19 example programs pass on it, and the last full suite passed 32 of 32 tests.
- **Formal checks:** the data memory, the instruction memory and the core all pass, and mutations were caught or explained.
- **The core formal check found a real bug, now fixed:** after a halt, the instruction a core had stopped at ran twice on resume. The new `test_halt_resume_exact` shows it: 3006 instead of 3000 without the fix.
- **Biggest decision:** N2, data memory without write buffers. Read it first.
- **Not done:**
  - Both GDS runs (step 0 on `v3-step0`, and real v3) were still running when I stopped: check GitHub Actions.
  - The final full-suite run with the resume fix was still running. The fix commit is tested only by `test_halt_resume_exact` and the formal check.
  - The docs (`isa.md`, `info.md`, write-up) don't yet reflect decisions N2-N11.
  - The ISA sheet and real-board testing of `flexpio_host.py` are left for you.

## How to undo things

Every step is its own commit on branch `v3`, and the important points also have a tag. To go back to one:

```bash
git switch v3
git reset --hard <tag-or-commit>      # throws away everything after that point on your local branch
```

To undo just one decision, `git revert <commit>` creates a new commit that removes it and keeps the rest.

| Checkpoint | What is there |
|---|---|
| tag `v2-dual-core` (`b8a77ad`) | The finished v2: the fallback submission. Never moved. |
| branch `v3-step0` (`295a1d5`) | The step-0 floorplan and timing test design (not the real v3). |
| `e0d5b5b` | Step 1a: frozen encoding (`src/flexpio_isa.vh`) and the v3 assembler |
| `37f9682` | Step 1b: Python reference model |
| tag `v3-cp1-rtl-first-pass` (`fe311cb`) | First full v3 RTL: core, memories, SPI host port, pins; 11 tests pass |
| tag `v3-cp2-examples` (`6f998c3`) | All 19 example programs on v3, each with its device-model test; data-memory formal check |

*(More rows are added as checkpoints are made.)*

## Decisions made tonight

Each one says what the options were, what I picked and why, and how hard it is to change. "Easy" means a few lines; "medium" means one module and its tests.

### N1. New modules instead of editing the v2 ones
- **Options:** (a) change every v2 module in place; (b) write the v3 modules fresh, reusing v2 code where it still fits.
- **Picked (b).** Almost every v2 module changes width or encoding (8 → 16-bit registers, 16 → 32-bit instructions, 8 → 24 pins, no pages, no loader). Editing in place would leave a mix that is hard to read. v2 is safe on the tag `v2-dual-core`.
- **What carried over:** the pipeline shape (fetch → instruction register → execute, 2-cycle jumps), the serial unit's timing (`bits × N + 2`), the WAIT timeout, the mailbox (now 16-bit), the pin modes, the instruction-memory forwarding.
- **New files:** `core.v`, `pins.v`, `dmem.v`, `host.v`; rewritten: `project.v`, `imem.v`, `serial_unit.v`. Removed (still in v2): `pio_core.v`, `program_counter.v`, `instruction_decoder.v`, `alu.v`, `jump_unit.v`, `register_file.v`, `stall_unit.v`, `pin_driver.v`, `loader.v`, `config_regs.v`, `instruction_memory.v`.
- **Reverse:** not really (it is the v3 build). The old files are one `git checkout v2-dual-core -- src/<file>` away.

### N2. Data memory: "read on the writing port" instead of write buffers  ⚠ changes the spec
- **The problem (spec decision 11):** if core 0 reads a word in the same cycle that core 1 writes it, the SRAM gives garbage for the whole word.
- **Spec's fix:** a 2-entry write buffer per port, holding the write back until the other port is not reading that word, plus forwarding from the buffers.
- **Picked instead:** do the read **on the writing port**, together with the write. The macro's datasheet says a read and a write on the *same* port in one cycle returns the new word ("write-through"). So the reader simply gets the word including the other core's new byte.
- **Why:** same guarantees as the spec (no core ever waits, no write is lost, every read is defined), much less logic (no buffers, no buffer forwarding, no overflow case), and easier to prove.
- **The only visible difference:** a read that races a write of the same word in the same cycle sees the **new** value (with buffers it would have seen the old one). Both are valid for two cores racing; programs cannot rely on either order anyway.
- **Checked:** a formal check (`formal/dmem.sby`) of every read against a reference memory, for any requests from both cores and the host; plus the tests.
- **Reverse:** medium (`dmem.v` only; the core does not change).

### N3. Registers reset to 0 with the chip
- **Options:** leave registers unreset (random at power-up, X in simulation), or reset them to 0.
- **Picked:** reset to 0 at chip reset (not on RESTART, which keeps them, as in v2).
- **Why:** the Python model starts at 0, PEEK shows clean values, simulation has no X. Cost is small (about 2.4k µm² for 240 flops with reset).
- **Reverse:** easy (`core.v`, one always block).

### N4. Host writes: one pending write instead of a 4-byte FIFO
- A host byte takes at least 48 clocks to arrive (SCK ≤ f/6 × 8 bits), and a free memory port almost always comes within a few cycles. So one pending write is enough. If a second one arrives while the first still waits, it is dropped and `HOST_OVERRUN` (flag bit 7) is set.
- `READ_DMEM`: if the next byte is not ready when it must be sent (a core kept the port busy for a whole byte time), the chip sends `FF` and sets `HOST_OVERRUN`.
- **Reverse:** medium (`host.v`).

### N5. Host commands: details the spec left open
- `WRITE_CFG` / `READ_CFG` **auto-increment the register**, so one transaction can write the owner and free registers together (`22 00 <owners> <free>`).
- Unknown and deferred commands (`READ_IMEM`, `STEP`, `PUSH`, `POP`, `STATUS`) are **ignored**; the chip sends `00`.
- `PEEK` status bytes: byte 0 = `{halted, stalled, LOAD 2nd cycle, DELAY, WAIT, serial busy, SEND stall, RECV stall}`, byte 1 = `{collision, pin fault, write-protect fault, 0, 0, stack depth}` of that core, bytes 2-3 = the mailbox IN and OUT maps.
- Config `0x07`-`0x09` (deferred features) read 0 and ignore writes.
- **Reverse:** easy.

### N6. Pins: details the spec left open
- **`uo[7]`** (the host's SDO): a program write to it is skipped and sets the pin-fault flag, like any pin the core does not own. `PINOWN` never reports it as held.
- **Side-set base above 14** (so the 2 pins would reach past `uo[6]`): the side-set is skipped and sets the pin-fault flag.
- **Serial unit:** its data and clock pins can be any of pins 0-15 (uio, uo); an `OUT_S` naming a `ui` pin drives nothing. Between transfers the clock pin is **not** driven by the serial unit: set its idle level (the CPOL level) with `OUT_I` first, as the test does.
- **Reverse:** easy.

### N7. Halt in the middle of a LOAD
- A `LOAD` takes 2 cycles. If the core is halted in its second cycle, the second cycle still writes the register (the data was already read), and the `LOAD` is not repeated on resume.

### N8. Step 0 floorplan and power (see the step 0 entry below for the run result)
- Data memory (512×16) at the bottom left, instruction memory 0 (512×32) stacked above it with a 50 µm routing channel, instruction memory 1 at the bottom right. All flipped so their pins face up.
- The 2P macros share one internal column layout (the 512×16 is the 512×32 minus 8 column pairs on each side), so with the data memory offset by 141.44 µm every power column lines up, and one stripe grid (70.72 µm pitch) lands on all three.
- Power: Tiny Tapeout's own `ExtendPowerStripes` step (the challenge FAQ's fix) replaces our v2 `odb_sram_stripes.py`, which only knew the 512×16.

### N10. Examples: results go to the data memory, inputs come from the host
- In v2, programs stored results with `STORE` into the instruction memory and the host halted the core to read them through the loader.
- In v3 every example keeps its results in the **data memory**, at fixed addresses written in its header, and the host reads them with `READ_DMEM` **while the core keeps running**. Where a program needs data (UART text, WS2812 colours, USB packets) the host writes it into the data memory, again without stopping anything.
- `usb_packet.py` (it generated a program per USB packet) is gone: the host now writes the packet into the data memory.
- `spi_modes.asm` stays as a firmware (bit-banged) example because it is full duplex; the hardware SPI modes are tested by `test_serial_spi_modes`.

### N11. The board script talks SPI by bit-banging `ui_in`
- `test/host/flexpio_host.py` is rewritten for the SPI host port. It toggles CS/SCK/SDI through the ttboard SDK's `ui_in` and reads SDO from `uo_out[7]`: slow (tens of kHz) but it needs nothing board-specific.
- **Faster option for later:** the RP2350's hardware SPI or a PIO program on the same pins (up to 10 MHz). Only `FlexPIO.xfer` would change.
- **Not tested on a real board** (only through a simulated board in `test_host_script`).

### N12. Formal results
- `formal/core.sby` (v3, depth 18): mutations caught: a wrong RET target, a wrong CALL return address, broken LOAD timing. Survivors: branch decisions (the harness takes the core's own decision; the random test checks it against the model), and `out_we` on exec instead of finish (equivalent: OUT never stalls).
- Locally, `aigsmt z3` is needed to replay ABC traces (`core_local.sby`, git-ignored). CI has yices.

### N9. Old tests and formal checks kept for reference
- `test/legacy_v2_test.py` (not run) and `formal/legacy_v2/` hold the v2 versions, for porting in step 5. They are deleted once everything is ported.

## Step log

1. **Step 0** (branch `v3-step0`): a minimal two-core design with the three macros, pushed for a GDS run. Result: see "GDS results" below.
2. **Step 1** (`e0d5b5b`, `37f9682`): encoding frozen in `src/flexpio_isa.vh`; v3 assembler (reads the opcodes from that header, accepts v2 syntax where the meaning is unchanged, rejects the rest with a hint); Python reference model with its own checks.
3. **Steps 2-4, first pass** (tag `v3-cp1-rtl-first-pass`): the whole v3 chip in RTL. The tests talk to it only through the SPI host port, like the real board.
4. **Edge cases** (`b9440d5`): same-cycle races between the cores (pin claims, CSTOREs, merged and colliding STOREs), pin faults, host-set owners, the host patching a running core.
5. **Examples** (tag `v3-cp2-examples`): all 18 v2 examples ported plus a new one (UART text from the host); each runs against its device model from the v2 tests. UART (5 programs), SPI (3), I2C, PS/2, SWD, WS2812, 1-Wire, DS18B20, NEC IR, USB, self-test.
6. **Formal**: `formal/dmem.sby` (new) passes; `mailbox.sby` passes; the v2 core and imem checks are parked in `formal/legacy_v2/` until they are ported.
7. **Board script**: rewritten for the SPI port (N11).
