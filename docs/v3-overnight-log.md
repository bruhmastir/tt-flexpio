# v3 overnight log (2026-12-07 → 12-08)

You asked me to keep working on the v3 refactor while you slept, make the decisions, leave checkpoints, and write it all down. This file is that record. Read the **Summary** first. Everything below it is detail you only need if you want to check or reverse something.

## Summary

*(Filled in at the end of the night.)*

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

### N9. Old tests and formal checks kept for reference
- `test/legacy_v2_test.py` (not run) and `formal/legacy_v2/` hold the v2 versions, for porting in step 5. They are deleted once everything is ported.

## Step log

*(Added as steps finish.)*
