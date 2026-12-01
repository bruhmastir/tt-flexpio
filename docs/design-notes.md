# FlexPIO design notes

A running log of design decisions and open questions. Write a new entry when a decision changes; this is not documentation for others yet.

- **Live ISA spec:** Google Sheet "FlexPIO ISA" (sheet "ISA Bit Layout"). It is authoritative for opcode values and field layout.
- **RTL opcode source of truth:** [`src/flexpio_isa.vh`](../src/flexpio_isa.vh). Keep it in sync with the sheet.

## Target (Jane Street protocol-emulator ASIC challenge)

| Item | Value |
|---|---|
| Deadline | **18 January 2027** |
| Process / flow | IHP 130 nm CMOS5L via the Tiny Tapeout IHP Verilog template (its `main` branch now targets CMOS5L) |
| Area | 8x4 tiles ≈ 1.0 mm², budget about **32K logic cells** (about 1K per tile) |
| Pins | 8 in (`ui_in`), 8 out (`uo_out`), 8 bidirectional (`uio_*`), plus clk and rst_n |
| Clock | 60 MHz confirmed OK; pad round trip about 10 ns, max output toggle about 66 MHz |
| Protocols | Required: UART, SPI, I2C. Stretch: low-speed USB, 10 Mbit Ethernet. Others: JTAG, SWD, PS/2, CAN |
| Judging | **Flexibility first**, then protocols shown, novelty, design and **verification**, and the **write-up** (weighted heavily) |
| Submission | Public repo: RTL, tests, passing GDS and precheck, ISA and architecture docs, assembler and example programs, verification write-up, a note on how AI tools were used |

Things the rules require that are easy to forget:
- A **program loading path** from a host (the RP2350 on the demo board).
- Every flop **reset by rst_n**. The design loses state when deselected, so the host must reload the program.
- **Gate-level simulation** is strongly recommended.

## ISA decisions

- 16-bit instructions. Opcode = `instr[15:11]`. Register fields: `[10:8]` destination or address register, `[7:5]` reg1, `[4:2]` reg2.
- Groups: IO `00XXX`, stalls `010XX`, data movement `1000X`, ALU `10XXX` except `1000X`, control flow `11XXX`. 20 opcodes used, 12 free.
- **The ALU gets only `opcode[2:0]`.** It is only used for `10XXX` opcodes, and `[2:0]` distinguishes the six ALU ops. ALU port width fixed to 3 bits.
- **Decoder style:** each opcode is matched by its name in a `case`, giving one flag per instruction; class signals are ORs of those flags. Unassigned opcodes set no flags, so they behave as NOPs automatically.
- **OUT_P / OUT_I semantics (user, 2026-11-29):** pins selected by the mask are driven to the value: OUT_I uses `out_val [8]` on every selected pin, OUT_P uses the data register bit for each pin. **The flag only decides what happens to the unselected pins.**
- **OUT_P / OUT_I mode flag `[10:9]`, applied to unselected pins:**

  | Code | Meaning |
  |---|---|
  | `00` | hold (keep previous level and direction) |
  | `01` | **Reserved** (decided 2026-11-29); `pin_driver.v` treats it as hold. User's idea for later: the opposite of `10`, i.e. drive unselected pins to 1. ("Toggle" was dropped: it came from a misunderstanding of the flag semantics.) |
  | `10` | drive 0 |
  | `11` | high-Z (release the pin; this is what I2C open-drain needs) |
- **WAIT:** stall while `(pins & mask) != (pattern & mask)`. Pattern is reg1 `[7:5]`, mask is reg2 `[4:2]`.
- **DELAY** (timing decided 2026-12-01): the hardware field `[10:0]` = K stalls for exactly K extra cycles, so the instruction takes K+1 cycles (K = 0 acts as a NOP). The assembler hides the +1: source `DELAY N` means **N cycles in total**, emitted as K = N-1. `DELAY 1` becomes a NOP (`0000`), and `DELAY 0` emits nothing (labels must be resolved after this). Range: 1-2048 cycles. Verified in `test/stall/` (DELAY 3 = 4 cycles, DELAY 2 = 3 cycles in hardware terms).
- **CALL/RET:** hardware return stack, **depth 4** (changed from 2 on 2026-11-29). It is a 4-entry shift register, about 32 flops at `ADDR_W` = 8. Overflow drops the oldest entry; underflow returns to address 0.
- **JMP/CALL address field is `[7:0]` (8 bits)** (decided 2026-11-29, sheet updated). The ISA can reach 256 words; the instruction memory size is an RTL parameter `ADDR_W` (start at 7, i.e. 128 words).
- **Jump conditions** (decided 2026-11-29). One comparator serves both classes:

  | Code | JMPB (reg1 vs reg2) | JMPA (reg1, n = `[4:2]`) |
  |---|---|---|
  | `00` | a == b | reg == 0 |
  | `01` | a != b | reg != 0 |
  | `10` | a < b (unsigned) | bit n == 1 |
  | `11` | a >= b | bit n == 0 |

  The JMPA bit index n comes from `[4:2]` (decoder output `bit_index`). (sheet updated 2026-11-29)
- **IN_S / OUT_S share a layout** (user changed the sheet 2026-11-29): register `[10:8]` (destination for IN_S, data for OUT_S), target pin `[7:5]`, bit count `[4:2]`. OUT_S's data register is read through port 3.
- **Write-data source** stays 2 bits (all four codes used: `00` immediate, `01` I/O unit, `10` register, `11` ALU). The I/O unit chooses parallel (IN_P) or shifted (IN_S) data using the decoder's `is_in_s` flag.
- **Comparisons for jumps live in a separate jump-condition unit, not the ALU** (Claude recommendation 2026-11-29). The old 4th ALU bit (ALU vs compare) is no longer needed.
- **JMPA / JMPB are the two conditional-jump classes, not jumps by themselves:**
  - JMPB compares two registers: address reg `[10:8]`, reg1 `[7:5]`, reg2 `[4:2]`, condition `[1:0]`.
  - JMPA tests a single register: address reg `[10:8]`, reg1 `[7:5]`, condition `[1:0]`.

## Open questions

1. ~~JMPA/JMPB condition encodings~~: decided (see ISA decisions).
2. **JMPB reads three registers** (address, reg1, reg2), but the register file has 2 read ports. Options:
   - **Decided 2026-11-29: third read port added** (`rd_addr3`/`rd_data3`, about 60 cells), which keeps every instruction single-cycle.
   - Use a fixed address register, e.g. R7.
   - Take two cycles.
3. Decoder outputs still missing before the top level can be wired:
   - `call_en`
   - `target_src` (immediate vs register target)
   - a third read address
   - OUT mode, Val and pin mask
   - OUT_S bit count and target pin
   - the 11-bit DELAY count
   - a way to tell IN_P from IN_S
   - the JMPA bit index `[4:2]` and an 8-bit target address
4. ~~Return-stack overflow~~: built 2026-11-29 as a 2-entry shift register. Overflow drops the oldest return address; RET with an empty stack goes to address 0.
5. ~~Output mode `01`~~: reserved.
6. ~~Bit count encoding~~: decided 2026-11-29, **`000` = 8 bits, `001`–`111` = 1–7 bits**. Same convention as the RP2040 PIO (where 0 = 32); raw values read directly in hex dumps and waveforms; a 3-bit down-counter handles it naturally.
7. ~~Serial bit rate~~: **decided 2026-11-29, option B.** A rate register used only by the serial unit; OUT_S/IN_S move one bit every N clocks and the core waits until the transfer is done. N is set by a new **`RATE`** instruction that reads a **16-bit value from two registers**, so it can be changed anywhere in a program.
   - Encoding (in the sheet): opcode `01100`; high byte register `[7:5]`, low byte register `[4:2]` (read ports 1 and 2); `[10:8]` and `[1:0]` unused.
   - **N = 0 means 65536**, the slowest rate. Same "0 means maximum" rule as the bit count, and a 16-bit down-counter does it naturally. **N resets to 1.**
   - Original options considered:
   - a global core clock divider (like the RP2040 PIO's CLKDIV);
   - a rate register for the serial unit only, set by an instruction from the reserved 011XX range.
   Needed range: UART 9600 baud at 60 MHz is about 6250 clocks per bit, so at least 13 bits. SPI also needs a clock pin toggled for each bit (PIO solves this with "side-set").

## Area estimates

| Block | Rough cells | Notes |
|---|---|---|
| Instruction memory, 128 × 16 flops | **about 6K** (about 2K flops, 2K write-enable muxes, 2K read-mux cells) | About 20% of the budget. Fine for now |
| Register file, 8 × 8 | about 0.3K | |
| Return stack, depth 2 | about 30 | |
| Decoder, ALU, PC | under 1K | |

**SRAM macro:** this is an option later if a bigger program store is needed.
- Main catch: SRAM reads are **synchronous**, so a fetch takes one clock. The fetch and PC timing would have to change.
- It also needs hard-macro placement, Metal4 power hookup and LibreLane config work. Ken Pettit's walkthrough covers these.
- Plan: keep the instruction memory behind a clean read and write interface so it can be swapped later.

## Program loading

- **Not an instruction.** The core can't run an instruction to load a program that isn't there yet.
- The host loads the program while the core is halted:
  - one `ui_in` pin holds the core in run/halt;
  - a few pins form an SPI-like serial write port: clock, data, maybe a select line;
  - the write address auto-increments.
  - Optional: a readback path, which helps both bring-up and verification.
- **When:** reserve the pins **now**, at the start of the top-level phase, so the pinout is stable. Implement it **after** the core executes programs from the simulation memory.

## Phase plan (one thing at a time)

| Phase | Focus | Decide only these |
|---|---|---|
| 1. ISA freeze | Finish the decoder, settle the open questions above | Condition codes, third read port, toggle mode, decoder outputs |
| 2. Core datapath | Top level: register file, ALU, write mux, PC with CALL/RET and conditional jumps, DELAY and WAIT stalls, pin logic | **Pinout** (including the reserved loader pins) |
| 3. First protocol | Update the assembler and tests. Get **UART TX** out of a pin in cocotb, then UART RX | — |
| 4. Program loader | Host write path into the instruction memory, plus a test | Loader protocol details |
| 5. Hardening early | Run the TT flow and GitHub Actions to GDS; check area and timing at the target clock | Clock frequency |
| 6. More protocols | SPI (modes 0–3), I2C at 100/400 kHz; stretch goals if time allows | — |
| 7. Verification and write-up | Gate-level simulation, randomized and constrained tests, README, ISA doc, verification write-up, AI-use note | — |

Run phase 5 as soon as phase 2 compiles; don't leave it to the end.

## Schedule and constraints

- Target about **4 weeks** of work from 2026-11-29. The user has exams almost every week of December. Move fast, but this is a learning project.
- Teach as we go, when each phase arrives: the chip flow (hardening), each protocol (UART, SPI, I2C, ...), gate-level simulation and the write-up.

## AI-use record (for the write-up)

- **Before the rewrite** (October 2026): Gemini helped explain concepts and with scaffolding.
- **The rewrite** (`src/` new ISA, about 2026-10-31 to 11-02): all code written by the user. AI was only asked questions when stuck.
- **From 2026-11-29: Claude (Claude Code).** Log here what Claude writes versus what the user writes.
  - 2026-12-01, user: wrote section 5 of `project.v` (input synchronizer, pin_driver hookup, halt pin release, halt gating of register writes and pin updates) and the `test/pins/` testbench and program. Claude reviewed it, found the multi-driver bug and the "side effects repeat while halted" bug, then on request made `tb_pins.v` self-checking (PASS/FAIL task, non-idempotent `ADD R5, R5, R1` halt test, confirmed it fails without the gating) and wrote `test/run.sh`.
  - 2026-12-01, user: wrote the stall logic (DELAY counter, WAIT, halt) and fixed it through three review rounds; decided the DELAY timing and the assembler rule. Claude reviewed it, explained the bugs (missing arrival-cycle stall, halt restarting the count, stuck active flag), and wrote the first testbench `test/stall/tb_stall.v`, which the user then edited.
  - 2026-11-29, user: widened the JMP/CALL address to `[7:0]` in the sheet; chose loader pins and readback.
  - 2026-11-30, user: wrote the top level `project.v` sections 1-3 (module header, pin names, all wire declarations, the six module instantiations, write-data mux, jump-target mux). Claude guided section by section (port tables, an ALU instantiation as the worked example, the `case` form of the write-data mux and the `in_data` IN_P line) and reviewed it, catching a mis-ordered write-data mux and a duplicate `jmp_addr`.
  - 2026-11-30, Claude: wrote the column H "Details" text for the ISA sheet; the user pasted it in. Recorded the selectable debug view as decided in these notes.
  - 2026-11-29, Claude: fixed the return-stack comment in `program_counter.v` (depth 4). User reverted `ADDR_W` to 7.
  - 2026-11-29, user: extended the return stack to depth 4 in `program_counter.v` and set its `ADDR_W` default to 8. Claude reviewed it and verified it in simulation (4-deep nesting, stall, overflow, underflow, PC wrap).
  - 2026-11-29, Claude: `jump_unit.v` (new; checked against a reference model with 200k random cases); `program_counter.v` rewritten with CALL/RET (depth-2 stack), conditional jumps and the stall input (directed test: nested calls, overflow, underflow, stall). Source lists updated in `info.yaml` and `test/Makefile`; `tt/` added to `.gitignore`.
  - 2026-11-29, Claude: RATE added to `flexpio_isa.vh` and the decoder (`is_rate`).
  - 2026-11-29, Claude: decoder outputs (call_en, 8-bit target_addr, target_src, rd_addr3, bit_index, out_mode/out_val, is_out_i/is_out_s/is_in_s, delay_count, target_pin, bit_count); `ADDR_W` parameter on `program_counter.v` and `instruction_memory.v`; new `pin_driver.v`; opcodes 011XX marked reserved. Verified by simulating all 32 opcodes, field extraction and pin_driver modes 00/10/11.
  - 2026-11-29, Claude: added the third read port to `register_file.v`.
  - 2026-11-29, Claude: `src/flexpio_isa.vh`, the decoder refactor to per-opcode flags, `info.yaml` tiles, and this notes doc. Design guidance: decoder style, toggle mode, jump unit, loader, area.

## Program loader (proposed 2026-11-29)

- `ui_in[7]` = **LOAD/HALT**. While high, the core is halted and the PC is held.
- The host writes bytes on `uio[7:0]` (bidirectional pins, set to input in this mode). Each instruction is two bytes: `[15:8]`, then `[7:0]`.
- **Strobe:** use a dedicated `ui_in` pin (for example `ui_in[6]`) that the host toggles for each byte, rather than "one byte every clock". The RP2350 can't reliably present a new byte on every 60 MHz clock. The core synchronises the strobe and acts on its edge.
- The write address auto-increments and resets to 0 when LOAD goes high.
- **Readback:** while halted, stream the instruction memory back out on `uo_out[7:0]`, two bytes per word, using the same strobe. This verifies the load.
- When LOAD goes low, the core starts at PC 0.
- Agreed 2026-11-29: 1 halt pin, 1 strobe pin, readback on `uo_out`. While halted, all `uio_oe = 0`, so the `uio` pins are inputs and only the host drives them; the core drives nothing. (The user first suggested "uio locked high"; that would fight the host's data, so the safe state is released.)

## Pinout (phase 2, agreed 2026-11-29)

| Pins | Running | Halted (loading) |
|---|---|---|
| `ui_in[7]` | HALT/LOAD = 0 | HALT/LOAD = 1 |
| `ui_in[6]` | ignored | STROBE: the host toggles it once per byte |
| `ui_in[5]` | RESUME (see below) | — |
| `ui_in[4:0]` | debug view select: `[4:3]` view, `[2:0]` register number | spare |
| `uio[7:0]` | the core's 8 GPIO pins (`pin_driver`) | inputs: program bytes |
| `uo_out[7:0]` | **debug view** (selected by `ui_in[4:0]`) | readback, one byte per strobe |

- **Why the debug view matters:** gate-level simulation runs on the synthesized netlist, where internal signal names are gone. The pins are the only reliable way to observe the core there. It also helps cocotb tests and demos.
- **Loader address:** resets to 0 every time HALT rises.
- **PC after HALT falls:** `ui_in[5]` RESUME (**decided 2026-11-29**). 0 = restart at address 0 (default); 1 = continue from where it was halted. That gives pause/resume and single-stepping for debugging.
- **Debug view select (decided 2026-11-30):** `ui_in[4:3]` picks what `uo_out` shows while running:

  | `ui_in[4:3]` | `uo_out` shows |
  |---|---|
  | `00` | `{stalled, PC[6:0]}` |
  | `01` | register R`ui_in[2:0]` |
  | `10` | live pin state (`uio_in`) |
  | `11` | status: halted, DELAY/WAIT stall, serial busy, return-stack depth, ... |

  This uses all spare `ui_in` pins, but it is only a mux, so pins can be reclaimed later (e.g. for pin mapping).

## Stretch goals and scalability (2026-11-29)

- **Instruction memory is not what limits USB or Ethernet; speed and data buffering are.**
  - **Low-speed USB:** 1.5 Mbit/s, so 40 clocks per bit at 60 MHz. Line coding (NRZI, bit stuffing, CRC5/CRC16, end-of-packet detection) is feasible as firmware, roughly 100–300 words. The upper protocol layers would run on the host. Needs 2 `uio` pins (D+, D-).
  - **10 Mbit Ethernet:** Manchester coding means transitions at 20 MHz, about 3 clocks per half-bit. That is **impossible one instruction per bit**. It needs hardware helpers (a serializer with Manchester encode, CRC32) plus an external transceiver and magnetics Pmod. Frames are 64–1518 bytes, so they must stream to the host.
- **Scalability plan:**
  - Make the instruction memory size a parameter, behind a clean interface.
  - Later options, in order of value: a hardware shift and serialize unit (helps every protocol); a byte FIFO or stream path to the host; a PIO-style pin-mapping register (the core's 8 virtual pins mapped onto `uio`/`ui`/`uo`); multiple cores for running protocols concurrently.
- **Hooks to keep Ethernet reachable** (agreed 2026-11-29; **built** the same day: `pin_driver.v` with `alt_sel/alt_out/alt_oe`, 011XX reserved in `flexpio_isa.vh`, `ADDR_W` parameter on the PC and instruction memory):
  1. All pin outputs go through **one pin-driver block** that has a second source input, so a future serializer can drive pins instead of instructions.
  2. **Reserve the free `011XX` opcodes** for future peripheral instructions (configure, push to and pop from a shift/serializer unit).
  3. Keep the instruction memory size parameterised.
  - Realistic expectation: Ethernet **TX** is plausible with a hardware Manchester serializer plus CRC32. **RX** is hard: recovering the clock from a 20 MHz signal sampled at 60 MHz is about 3× oversampling, which is marginal.
- **An SRAM macro is not needed now.** If ever, it is more justified for a data buffer than for instructions.

## Change log

- 2026-11-29: Added `src/flexpio_isa.vh` and refactored the decoder to per-opcode flags. Checked: all 32 opcodes simulated; the 12 unassigned opcodes produce no control signals. `info.yaml` tiles changed 6x4 → 8x4.
