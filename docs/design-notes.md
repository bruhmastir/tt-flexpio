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

### v2 area budget (estimate 2026-12-04, Claude; fill in from the GDS run on `668d099`)
Scale from the v1 run: 15,791 cells = 21.3 % utilisation, so **1 % ≈ 740 cells**, and the 8x4 area holds very roughly 74K cells at 100 %. Above about 60-70 % placement and timing get hard, so the **working limit is about 45K cells**.

| Block | v1 measured / estimate | v2 estimate (2 cores, 256 words, flip-flop memory) | From the GDS run |
|---|---|---|---|
| Instruction memory (flops, write enables, read muxes) | ~6K + ~2.3K hold fixes (128 words, 1 read port) | ~12K + ~4.5K hold fixes (256 words, 2 read ports, 2 write ports, forwards) | |
| One core (decoder, regs, ALU, PC, stack, stall, serial) | ~5K | ~5K each, **~10K** | |
| Loader, nibble front end, config regs, debug mux, pin driver, sync | ~2K | ~2.5K | |
| **Total now** | 15.8K (21 %) | **~29K (~39 %)** | |
| Step 7 mailboxes (2-deep queues, status pages) | | ~0.2K | |
| Step 8 memory controller (2 ranges, compares, sticky bits, priority) | | ~0.5K | |
| **After step 8** | | **~30K (~40 %)** | |
| Step 9 SRAM macro instead of flops | | saves ~16K cells but the macro takes ~1.8 tiles (~22 % of the area) plus keep-out space | |

- **Reading it:** steps 7-8 are small; the memory is most of the design. If the run shows more than about 50 % utilisation, the first lever is `ADDR_W` 7 (halves the memory, ~8K cells) or the SRAM macro.
- **Check when the run finishes:** utilisation, cell count, flop count (expect ~4.1K memory + ~0.6K other), hold-fix count, worst slack at the slow corner and which path it is.
- A local yosys count was tried; the WebAssembly build runs out of memory on the 256-word flop memory, so these numbers stay estimates until the run reports.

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

### Phase 2 sections (top level `project.v`, added 2026-12-01)

The loader (phase 4) was pulled forward into phase 2 as section 6, because the top level needs its pins and the memory write port anyway.

| # | Section | Status |
|---|---|---|
| 1 | Module header and pin names | done 2026-11-30 |
| 2 | Instantiate the core modules | done 2026-11-30 |
| 3 | Write-data mux and jump-target mux | done 2026-11-30 |
| 4 | Stall logic (DELAY, WAIT, halt); `test/stall/` | done 2026-12-01 |
| 5 | Pins: input synchronizer, `pin_driver`, halt release and gating; `test/pins/` | done 2026-12-01 |
| 6 | Program loader: control-pin sync, edge detect, loader state, IMEM write port, readback, RESUME; `test/loader/` | done 2026-12-01 |
| 7 | Debug view mux on `uo_out`; `test/debug/` | done 2026-12-01 |

After section 7: the serial unit (OUT_S / IN_S / RATE) as its own module, then phase 5 (run the flow to GDS early).

## Schedule and constraints

- Target about **4 weeks** of work from 2026-11-29. The user has exams almost every week of December. Move fast, but this is a learning project.
- Teach as we go, when each phase arrives: the chip flow (hardening), each protocol (UART, SPI, I2C, ...), gate-level simulation and the write-up.
- **Estimate (2026-12-01).** Phases 1-2 took 3 intense days (Nov 29 - Dec 1). Remaining work, in focused days:

  | Work | Days |
  |---|---|
  | Phase 5 first pass: run the TT flow, check area and timing | 1 |
  | Serial unit (OUT_S / IN_S / RATE) + test | 2-3 |
  | Phase 3: assembler for the new ISA, UART TX/RX programs, cocotb tests | 4-5 |
  | Phase 6: SPI, then I2C (open-drain, ACK, clock stretching) | 4-6 |
  | Phase 7: gate-level sim, randomized tests, README, ISA doc, write-up | 4-6 |
  | **Total** | **15-21** |

  At roughly half pace during December exams, that lands around **early to mid January**, leaving about a week of buffer before **18 Jan 2027**. Stretch goals are not in this estimate.
- **Stretch goal picked early (2026-12-05): (2) low-speed USB TX in firmware**, because UART, SPI and I2C were done and verified a month ahead of the checkpoint, and it needs no RTL change (no timing risk). (1) is already covered by the serial unit for UART/SPI; (3) stays out of reach without new hardware. See "Low-speed USB transmit" below.
- **Stretch-goal checkpoint: about 2027-01-01.** If UART, SPI and I2C are done and verified by then, pick one stretch goal; otherwise skip stretch goals and polish. Best value first: (1) a hardware shift/serializer unit (speeds up every protocol), (2) low-speed USB TX demo in firmware, (3) Ethernet TX (needs the serializer plus CRC32; unlikely in time).

## AI-use record (for the write-up)

- **Summary (2026-12-20, from git and this log):** v1's RTL and the first half of v2's were written by the user, with Claude reviewing and contributing the pieces listed below (Claude co-author trailers on 7 of the 18 commits touching `src/` up to `v1-single-core`, 22 of 28 from there to `v2-dual-core`). From v2 step 6b part 5 (2026-12-04) on, and for all of v3, Claude wrote the RTL at the user's request: all 66 non-merge commits touching `src/` since `v2-dual-core` carry the trailer, and 97.9 % of the current RTL lines in `src/` were last changed in such a commit. The flow and physical work, the tests, formal checks, example programs, tools and docs (including the write-up) are Claude's. The user set the goals, made the architecture decisions (the v3 decisions 1-18 and the earlier ones in this file) and approved each step. A separate Claude session acted as the judge in the review rounds.
  - 2026-12-20, Claude (judge's nit, user's standing go-ahead for judge suggestions): `docs/writeup-draft.md` renamed `docs/writeup.md`; the entries below keep the old name.
- **Before the rewrite** (October 2026): Gemini helped explain concepts and with scaffolding.
- **The rewrite** (`src/` new ISA, about 2026-10-31 to 11-02): all code written by the user. AI was only asked questions when stuck.
- **From 2026-11-29: Claude (Claude Code).** Log here what Claude writes versus what the user writes.
  - 2026-12-02, Claude: updated `README.md` again (serial unit, assembler and UART example, cocotb and serial tests, hardening status).
  - 2026-12-02, Claude: rewrote `README.md` for the current design (pinout, loader protocol, debug view, ISA table, tests, hardening results, AI-use note).
  - 2026-12-02, user: registered `uo_out` (timing fix for 60 MHz) and made the core start halted after reset (`started` flag, `halt = halt_pin || !started`); set `clock_hz` 60 MHz and `CLOCK_PERIOD` 16.7 ns. Claude analysed the first hardening run, proposed both fixes, reviewed them, and updated `tb_pins`/`tb_stall` (start-up HALT pulse; RESUME = 1 for the mid-delay halt).
  - 2026-12-01, user: gated the loader LOAD-edge branches with halt so debug-view changes while running are ignored (first attempt made the strobe branch unreachable; caught by the loader and debug tests, Claude explained the `else if` cause).
  - 2026-12-01, user: wrote section 7 (register-file debug read port, separate DELAY/WAIT stall outputs, return-stack depth counter, debug-view mux on `uo_out`). Claude reviewed it (unconnected `dbg_view`, missing `stack_depth` reset) and wrote `test/common/host_tasks.vh` (shared pin-level host tasks, `tb_loader.v` refactored onto it) and `test/debug/tb_debug.v` (29 pin-only checks: all ALU results via the register view, PC and stall bit, status byte with stack depth 2 inside nested CALLs, pin view, return to readback on halt); confirmed it catches three deliberately broken designs.
  - 2026-12-01, user: wrote section 6 (control-pin synchronizers and edge detectors, `src/loader.v`, IMEM write port and read-address mux, `uo_out` readback, PC/stall-unit `restart` for RESUME) and moved the stall logic into `src/stall_unit.v`; designed the LOAD pin and the start-address byte. Claude wrote the loader spec from the agreed protocol, reviewed each job (edge detectors on the unsafe flop, registered write data one cycle late, missing loader instance, halt wrapping the reset, DELAY state lost during readback and restart), and on request wrote `test/loader/tb_loader.v` (24 pin-only checks: load, readback, non-zero start address, address-only load, pin release, run, RESUME continue and restart), confirmed it catches three deliberately broken designs.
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

  - 2026-12-02, Claude: serial-unit decisions write-up and `serial_unit.v` spec in these notes (design agreed with the user: bit-order and SPI-clock flags, mid-bit sampling, I2C in firmware with a hardware option later). RTL to be written by the user.
  - 2026-12-02, user: `src/serial_unit.v` (from the spec; added the 17-bit `mid` overflow guard), `serial_flags` decoder output, `project.v` hookup, `info.yaml` source list. Claude reviewed it (found the decoder still blocking the IN_S register write, and `rx_data` used before its declaration; user fixed both).
  - 2026-12-02, Claude: `test/serial/tb_serial.v` (34 pin-level checks: UART-style TX/RX, SPI mode 0 TX/RX in both bit orders, 5-bit transfers, busy = count x N, N = 0 with a 200-cycle halt mid-bit and RESUME = 1, pads released while halted), `serial_unit.v` added to `test/run.sh`. Shown to fail on four broken copies (sampling at count 0, no done cycle, no MSB alignment, halt not freezing).
  - 2026-12-02, Claude: cocotb port in `test/test.py` (5 tests, pins only, so the TT gate-level test can run them): loader, debug views, halt-does-not-repeat, serial, serial N = 0 with halt. Shown to fail on broken copies. Found that while halted the decoder sees `mem[load_addr]`, not the PC's instruction, so the halt test now points the loader at the ADD; the old `tb_pins.v` halt check did not really exercise the gate.
  - 2026-12-02, Claude: `test/assembling/spi_read.asm` (3-wire SPI mode 0 master: command 9F, two reply bytes) and `test_spi_read` in `test/test.py` (host plays the slave: command, replies in R2/R3, 24 SCK edges, CS framing, SIO overlap limited to the 1-cycle turnaround). Shown to fail on three broken RTL copies (no clock during IN_S, sampling at count 0, IN_S driving the data pin) and on the program without the SIO release. Also recorded the second hardening run and the tight-timing warning in these notes.
  - 2026-12-02, Claude: `test/assembling/i2c_rw.asm` (firmware I2C master, fast mode ~375 kHz, open-drain via `OUT_P R0, Rlow, Z`, clock stretching via `WAIT`; writes 0x3C to device 0x50 and reads it back) and `test_i2c` in `test/test.py` (host models the pull-up bus and a slave that stretches SCL for 300 cycles; checks data, addresses, ACK/NACK, START/STOP, open-drain, SDA stable while SCL high, SCL low >= 1.3 us and high >= 0.6 us). Shown to fail on the program without the stretching WAIT, the program driving instead of releasing, and an RTL copy where mode Z drives high.
  - 2026-12-02, Claude: filled the `info.yaml` pinout from the agreed pinout table.
  - 2026-12-02, user: `IN_S` clock on data pin − 1 in `serial_unit.v` (option C, for 4-wire SPI). Claude proposed the options and the line, then updated `test_serial`/`tb_serial.v` for the new clock pin, moved `spi_read.asm` to the two-pin 3-wire wiring, wrote `spi_4wire.asm` and `test_spi_4wire`, and added time limits (a cocotb loop bound and a 50 ms watchdog in `tb_serial.v`) after the old test hung waiting for clock edges that no longer came. All three SPI tests fail on the old `+1` rule.
  - 2026-12-02, Claude: drafted `docs/info.md` (TT datasheet: how it works, pinout, loading, example programs, external hardware), updated `README.md` (SPI, I2C, tests, hardening table), and drafted `docs/writeup-draft.md` for the user to rewrite.
  - 2026-12-02, Claude: wrote the v2 draft spec (dual core, shared SRAM, 2-stage pipeline, pin controller, mailbox instructions) from decisions made with the user; checked the IHP SRAM macros (sizes, ports, CMOS5L link).
  - 2026-12-02, user: timing fixes from the second hardening run's critical path (HALT → fetch mux → 128:1 read → decode → pin override → `uio_out`): registered `uio_out`/`uio_oe`, and a replica flop `halt_imem_q` (D = `ui_in_sync1[7] || !(started || halt_fall)`) that drives only the `imem_raddr` mux. Claude analysed the timing report, proposed both fixes and the simulation equality check, and showed the check fires on a one-cycle-late version.
  - 2026-12-04, Claude: reviewed the user's step 6a refactor (`pio_core.v`, `generate` loop in `project.v`) in three rounds: outputs never driven, `output reg` on ports driven by submodules, `START_ADDR` unused, read enable wrong (`!halt` instead of `halt || !stall`), core 1 executing core 0's instructions with `NUM_CORES = 2` before the second memory port exists, status bit order changed; the user made all fixes. Claude repointed the `pins`/`stall` Verilog benches at `gen_cores[0].u_core`, added `pio_core.v` to `info.yaml`, and converted `project.v` indentation to tabs.
  - 2026-12-04, Claude: reviewed the user's step 5 pin controller (per-pin owner, per-core inputs, owner-masked serial override) and, with the user's approval, fixed two things in it: the `PINOWN` opcode (`00110`, not `01110`, which is `SEND`) and an `else if` that dropped pin updates on a `PINOWN` cycle. Added `PINOWN` to the assembler, wrote `test_pinown` (fails on broken copies: OUT ignoring the owner, serial ignoring the owner, PINOWN never applied, owner from the wrong register, `exec_valid` without `!halt`; `alt_out` ignoring the owner cannot be caught until core 1 exists), and updated the comments, README and info.md.
  - 2026-12-04, Claude: wrote step 4b in `imem.v` (registered write port plus forward), with the user's one-time approval to write this RTL and push it so GDS could run overnight. 17/17 cocotb tests and the Verilog benches pass; without the forward, `test_store_cost` fails.
  - 2026-12-04, Claude: added the timing session's two SRAM notes to step 9 (drop the 4b write registers, move the bypass one cycle later).
  - 2026-12-04, Claude: added build step 4b (registered memory write port) at the timing session's request, and showed in simulation (a scratch copy of the RTL) that registering the write breaks a `STORE` into the next word and that forwarding the pending write fixes it (17/17).
  - 2026-12-03, Claude: explained step 4 (`STORE` as a 2-cycle jump-type instruction to `pc_e + 1`, sharing the write port with the loader) and reviewed the user's implementation; found by test that removing the stall unit's `valid_e` gate brought back the "DELAY restarts after resume" bug (the user put it back). Claude updated `STORE` comments in `flexpio_isa.vh`/`instruction_decoder.v`, wrote `test_store`, `test_store_cost` and `test_store_halted` (they fail on broken copies: 1-cycle store, swapped bytes, address from the loader, no write, `exec_valid` without `!halt`), and updated README/info.md.
  - 2026-12-03, Claude: explained step 3 (256 words); the user set `ADDR_W = 8` and chose the full 8-bit PC view. Claude tidied the PC-view block's indentation and comments, re-derived the example timing comments for 2-cycle jumps (UART stop bits now `DELAY 518`), updated the debug tests for the new PC view, and wrote `test_full_memory` and `test_high_addresses` (they fail on `ADDR_W` 7, a 7-bit PC view and a 7-bit register jump target).
  - 2026-12-03, Claude: explained the 2-stage pipeline (fetch/execute, bubbles, stalls with a read enable, halt and resume), reviewed the user's `imem.v`/`program_counter.v` pipeline in three rounds, and found by simulation tracing five remaining bugs (taken `JMPA`/`JMPB` not counted as jumps, memory read disabled while halted in a stall, the loader word executing on the HALT-fall cycle, `DELAY` restarting after resume, resume during a bubble repeating the jump); the user wrote all fixes. Claude updated the test build (`imem.v` in `Makefile`, `run.sh`, `info.yaml`), raised the host settle time to 5 clocks for the registered read, moved the Verilog benches to `pc_e`, and wrote `test_jump_cost` and `test_halt_in_bubble` (both fail on broken copies: not-taken 1 cycle, no bubble, resume to `pc_e` in a bubble).
  - 2026-12-04, Claude: steps 6b parts 5-7, written by Claude at the user's request (exams): the `ui` pinout regroup, the second core (mode/core select, per-core memory ports for the loader, released pins of a halted core, debug core select), and the nibble loader front end; host helper changes for the new pins (halt mode before HALT, `ui[3]` restored after HALT falls, nibble send/readback); tests `test_dual_core`, `test_one_core_halt`, `test_pinown_dual`, `test_nibble_load`; mutation checks; pin docs in `info.yaml`, README and `info.md`. Committed and pushed with the user's approval for the GDS run (part 8).
  - 2026-12-04, Claude: step 6b part 4 (config registers). The user wrote `config_regs.v` and the `project.v`/`pin_driver.v` changes; the user, too tired before an exam, asked Claude to fix whatever was missing. Claude fixed: host owner port declared but not used in `pin_driver` and not connected; register numbers 2+ aliasing onto 0/1 (only bit 0 of the address was used); no config readback; a zero-width replication in the reset value with `NUM_CORES = 1`; the pin driver loading the old owners (made `owner_we` one cycle later); CONFIG level-sensitive on a pin shared with the debug view (now latched at LOAD rise, cleared at HALT rise). Added `config_regs.v` to `info.yaml`, the Makefile and `run.sh`, host helpers `write_config`/`read_config` and CONFIG handling in `set_load` (Python and Verilog), and `test_config`. Mutation-checked: 11 of 13 caught; not caught: `halt_c` alone ignoring `enabled` (masked because the memory read mux still follows the loader) and `halt_fall_c` ignoring `enabled` (a restart pulse to a core that stays halted, no visible effect).
  - 2026-12-04, Claude: step 6b part 3 (per-core halt wiring `sel_q`/`halt_c`/`halt_fall_c`/`halt_imem_q`, all cores selected for now; user's RTL): explained it, reviewed it, and wrote `test_start_halted` after mutation checks showed nothing tested the start-up hold (a core ignoring `!started` passed all 18 tests; the new test catches it and `started` set at reset). Not caught by any test: `halt_imem_q` without the sync1 lookahead (timing only), and the selection logic itself, which cannot matter until part 5.
  - 2026-12-04, Claude: step 6b part 2 (per-core `PINOWN` inputs, user's RTL): explained the change, review found the `out_r`/`oe_r` update and then the `owner <= owner_next` line deleted in turn; wrote `test/pindrv/tb_pindrv.v` (two `PINOWN`s in one cycle, core 0 priority, same-cycle OUT uses the old owner, per-owner OUT/ZERO/Z and serial override, including core 1's `alt_out` that `test_pinown` could not reach), mutation-checked 10/10.
  - 2026-12-04, Claude: step 6b part 1 (dual-port memory, user's RTL): review (forward priority had to match the array's port 0 priority), repointed the pins/stall benches to `instr0`, and wrote `test/imem2p/tb_imem2p.v` (both ports at once, same-address write, cross-port forwarding, read enables), mutation-checked 7/7.
  - 2026-12-04, Claude: wrote the step 6b decisions into the v2 spec (per-core halt pins, nibble loader replacing the user's register + `STORE` idea, enabled mask reset `01`, released pins of a halted core) and, at the user's request, regrouped `ui_in` so the nibble bits are `ui[3:0]`.
  - 2026-12-03, Claude: completed the v2 spec from decisions the user made (fixed 2-cycle jumps, per-sender 9-bit mailboxes, per-core halt, memory controller with host-set write-protect ranges, bypass and priority, config writes through `ui[3]`), and wrote the build order and test plan.
  - 2026-12-04, Claude (while waiting for the GDS run on `668d099`, at the user's request): the detailed step 7 mailbox design and its parts, then updated with the user's decisions (2-deep FIFO per direction, status view pages, sticky-bit config registers for step 8); a v2 area budget estimate to fill in from the GDS run; `docs/how-it-works-6b.md`, an explainer of parts 5-7 for the write-up; `test_nibble_load_core0` (reload core 0 alone through port 0 while core 1 runs), mutation-checked 4 of 5 caught (the miss is equivalent: `nib_hi` is overwritten on the same edge it is read). 25/25 cocotb tests and all benches pass. Mutation runs must pass `SRC_DIR=` on the `make` command line; as an environment variable the Makefile's own assignment wins and the real sources are tested.
  - 2026-12-05, Claude (user asked Claude to write the step 9 RTL during exams): read the failing GDS log (routing congestion); pushed side branch `dual-core-addr7` (ADDR_W 7) with the user's go-ahead for a parallel run; fetched the CMOS5L SRAM macro files and datasheet; wrote the `USE_SRAM` branch of `imem.v`, the simulation model setup, and the SRAM cases in `tb_imem2p`; mutation-checked; surveyed other CMOS5L SRAM projects for the flow config.
  - 2026-12-05, Claude (user asked Claude to write step 10): checked which SRAM macros the CMOS5L flow provides (512x16 2-port exists, 1.3 ns slower); proposed and wrote the instruction register with the fetch address going straight into the SRAM (`program_counter.v` rewritten, `pio_core.v` instruction register, held-output update in both `imem` builds, first-start port handover in `project.v`); found the first-start handover bug by tracing; ran both builds and a mutation check; wrote the step 10 notes.
  - 2026-12-05, Claude (user asked for a second version to compare in GDS): wrote variant B on branch `dual-core-dec2` (decode in stage 2, registered control flags in `pio_core.v`); tested both builds and benches, mutation-checked.
  - 2026-12-05, Claude: analysed variant A's GDS reports (top setup paths mapped to RTL with the netlist, low-hold endpoints against setup slack); proposed and wrote the two-step forwarding in `imem.v` and the `tb_imem2p` held-output cases on both branches, field outputs straight from the instruction register in variant B; set density 60 and hold margins 0.05 as the user asked.
  - 2026-12-05, Claude: compared the GDS runs of both variants with the fix; merged variant B into `dual-core` after the user chose it.
  - 2026-12-05, Claude (user asked Claude to build everything left): `test_random_programs` (constrained-random programs against a Python model, registers and exact cycle counts; 4 of 4 RTL mutations caught); `spi_modes.asm` + `test_spi_modes`; `ps2_rx.asm` + `test_ps2_rx`; `swd_read.asm` + `test_swd_read` (6 of 6 program mutations caught across PS/2 and SWD); `usb_packet.py`, core 0 looping for the next packet, `test_usb_host_payload`; `test/host/flexpio_host.py` and `docs/demo.md` (untested on hardware); the pipeline wording in the spec section; README, `info.md`.
  - 2026-12-05, Claude (user asked for both the docs and a stretch goal): the low-speed USB transmit demo (`usb_ls_tx.asm`, `usb_ls_packet.asm`, `test_usb_ls_tx` with its own NRZI/unstuff decoder and a reference CRC-16/USB; 6 of 6 program mutations caught); wrote `docs/isa.md`; updated README (status, config registers, status pages, examples, hardening table, file list) and `info.md`; read the step 8 GDS result.
  - 2026-12-05, Claude (user asked Claude to plan and build the next step): built step 8 (page write masks, write priority, sticky fault/collision flags and their config registers, status bits) and the deadlock test; mutation-checked; read the step 11 GDS result.
  - 2026-12-05, Claude (user approved the paging draft and asked Claude to build it): wrote step 11 (512x16 macro, pages in `program_counter.v`, `PAGE`, data page, loader page bit, core 1 in page 1, status bits, flow config), moved the tests to page 1, added two paging tests, mutation-checked.
  - 2026-12-05, Claude (user asked for the full-duplex UART demo and a paging draft): wrote `uart_full_duplex.asm` and `test_uart_full_duplex` (found and fixed a receiver re-arming on a slow sender's last data bit in the new program); drafted step 11 (512 words with paging) for review.
  - 2026-12-05, Claude (user asked Claude to build the mailboxes during deadlines): wrote step 7 parts 1-3 to the agreed design (`mailbox.v`, decoder, core and top-level wiring, status pages, assembler `SEND`/`RECV`/`MBOX`), the `test/mbox` bench and three cocotb tests; mutation-checked; updated README and `info.md`.
  - 2026-12-05 overnight, Claude (user asked Claude to finish step 9 unattended, with fixes and pushes; 3-cycle `STORE` approved by the user; 60 MHz to stay): wrote the macro flow config (`config.json` `MACROS`, power-stripe plugin and adapted `odb_sram_stripes.py`, blackbox stub), fixed a config key error, analysed the GDS timing reports, and made the two timing fixes (raw `we1` on the read/forward path; then registered writes with a 3-cycle `STORE`), with bench, test and doc updates. The other session's proposal (registered writes with a 2-cycle `STORE`) was declined because the write would take the port's only address in the cycle the next word must be fetched; the extra cycle solves that.
  - 2026-12-08, Claude (user asked the GDS/timing session to fix v3 setup timing on its own branch): found that the last setup repair ran on placement estimates (-0.6 ns) where sign-off found -6.9 ns, turned on the post-global-route timing repair in `config.json`, and made the register-file write registered with a read bypass (`regfile.v`, same cycle counts); all 35 cocotb tests pass.
  - 2026-12-08, Claude (user asked for at least +3 ns setup at the slow corner): found the slowest path started at the host's SPI byte and decoded RESTART into both cores in one cycle; registered the restart pulse in `host.v` (one clock later, halted cleared with it, so a core never runs a cycle in between); all 35 cocotb tests pass.
  - 2026-12-08, Claude: made the late `finish` signal select last in the next-fetch-address mux (`program_counter.v`) and gate only the register write enable, not the 16-bit write-data mux (`core.v`); same behaviour, all 35 cocotb tests pass.
  - 2026-12-09, Claude (user: make the v3-2k/v3-timing merge the base and keep improving timing): on branch `v3-opread`, read Ra/Rb one cycle early into flops (`regfile.v`, index from the memory output when the instruction register loads, `core.v`), with this cycle's write passed through, so the ALU starts from a flop; all 35 cocotb tests pass.
  - 2026-12-09, Claude: registered the host's PEEK register index (`dbg_reg` in `host.v`), which was decoded from the arriving SPI byte and reached the cores' finish logic through the shared Rd read port (the worst path after the early Ra/Rb read, -0.03 ns); all 35 cocotb tests pass.
  - 2026-12-09, Claude: moved the early Ra/Rb read's bypass of the current write to after the flops (`regfile.v`: the flops read the array and the pending write; the pending write is applied after them), so the late write enable/data reach no read flop (run 6aa5c8e was -1.03 ns through that bypass); all 35 cocotb tests pass.
  - 2026-12-09, Claude (on the building session's suggestion): registered the collision and pin-fault events before the sticky flags in `host.v` (worst path of run 151849b, +2.20 ns); all 35 cocotb tests pass.
  - 2026-12-11, Claude: timing pre-decode in `regfile.v`/`core.v` (Ra/Rb flops keep their register unless the instruction register advances; the ALUI immediate select is decoded from the fetched instruction into a flop).
  - 2026-12-10 to 2026-12-12, Claude (user: make it route and pass timing without dropping features, documented and reversible): routing trials on separate branches (`docs/branches.md`); chose global-route reserve 0.10, clock nets on Metal3/Metal4 and a 25 µm macro halo (`src/config.json`, each commented with how to revert); candidate `v3-final-pd` with setup +2.35 ns.
  - 2026-12-12, Claude (user: work through the judge's review): rewrote `docs/isa.md` and `docs/info.md` against the RTL, updated README, `branches.md`, the write-up's physical section (open slew/cap/fanout/antenna warnings from the sign-off reports), `info.yaml`'s description; the RTL tests now default to the 2 KB data memory the chip has.
  - 2026-12-12, Claude (verification session, at the user's request after the challenge review): decision-18 evidence. Wrote `tools/mutate.py` (47 mutants over the CRC unit, line coding, chaining/resync, host FIFOs+IRQ and write protection; block tests first, full suite for survivors) and the reports in `verif/`; `test/test_verif.py` (seven tests, each closing a gap a surviving mutant or coverage showed: core-1 write protection, IRQ enables and default threshold, 16-bit CRC, CRC feed skipping stuff bits, NRZI restart on a line-code change, IN_S behind a chained OUT_S, every serial length and N = 1/2), raising the mutation score from 35/47 to 44/47 (misses: one unreachable, two one-clock resync phase shifts); `tools/cov_mon.sv` + `tools/coverage.py`, a functional coverage monitor and report (130 of 140 points); `tools/board/bringup.py`, the first-silicon bring-up script (host port, config, full memory marches, self-test, FIFO echo and IRQ pin, output pins, clock sweep), checked in simulation by `tools/board/test_bringup.py`; `flexpio_host.py` READ_IMEM/STEP/PUSH/POP/STATUS helpers and the v3 pin table in `docs/demo.md`.
  - 2026-12-12, Claude (user: fix the RTL quirks found in review on separate branches, merge if all passes): three small RTL fixes, one branch each (`v3-quirk-brq`, `v3-quirk-flags`, `v3-quirk-crc`), combined in `v3-quirks`; see the change log entry of the same date.
  - 2026-12-12, Claude (user: one always-passing tapeout branch): `main` is the tapeout branch (`docs/branches.md`); `v3-next` (the RTL fixes on the 0.15-reserve build without the pre-decode) passed GDS, precheck and the gate-level test (run 48969841504: setup +1.68 ns, hold +0.07 ns) and README/write-up numbers were updated to it. Found that every OpenROAD step ran on one thread (`OPENROAD_THREADS` unset, LibreLane passed None); branch `v3-pd-mt` retries the pre-decode with 4 threads.
  - 2026-12-13, Claude (user: work through the second review's four items; check the timing basis and the SRAM fast library; more hold margin): eight directed tests in `test/test_verif.py` close the last ten coverage points (140 of 140, `verif/coverage.md`), among them the same-clock cross read of one data-memory word on both cores; README: the open warnings explained in place, the write-through assumption with its firmware workaround, and the timing basis (post-route STA on extracted parasitics, 0.25 ns uncertainty and 5 % derate included). Found the PDK's SRAM fast library is at -55 C while the fast corner is -40 C, and that its hold requirements grow towards the typical corner, so the fast-corner hold checks at the SRAM pins are slightly optimistic: `tools/sta/macro_pins.tcl` (a report-only GDS step) reports them with the SRAM's typical library as a bound. The 5 antenna nets are real (the SRAM LEF has gate areas). Trial branches: `v3-hold` (hold repair margin 0.2 ns), `v3-ant` (antenna repair 10 iterations, 30 % margin).
  - 2026-12-13, Claude: trial results. `v3-ant` (run 49072086163): antenna nets 5 -> 2, hold +0.068 ns and setup +1.678 ns as before, 0 DRC, 0 LVS; adopted. `v3-hold` (run 49071285086): hold +0.133 ns but setup fell to +0.93 ns, utilisation 69.3 %, antenna nets 7; not adopted (the +0.068 ns already includes the 0.25 ns clock uncertainty and 5 % derate). The SRAM-pin report failed in that run (`ORD-2010`: the netlist was read without the technology); it now reads the routed database and runs one corner per call.
  - 2026-12-13, Claude: candidate `31d95cf` (review tests, antenna repair, SRAM-pin report), GDS run 49089385232: setup +1.678 ns, hold +0.068 ns, 0 DRC, LVS match, precheck pass, 63 of 63 tests on the gate-level netlist, 2 antenna nets (core 0's `B_DIN[19]`, `B_DIN[29]`), 32 slew, 56 cap, 166 fanout. SRAM-pin report: hold into the SRAM pins +0.215 ns fast, +0.436 typical, +0.770 slow, +0.009 ns with fast cells and the SRAM's typical library (the bound for its -55 C fast library). main fast-forwarded to it.
  - 2026-12-14, Claude (user: run the judge's antenna trial): the two remaining nets feed core 0's instruction-memory port B, its only write port, so the README says so. The antenna report shows the gate's Metal3 piece has no diode (required ratio 200 on Metal3, 94,752 from Metal4): the keep-out over the gap above that memory has no cell rows, so the repair's diodes sat far away and joined through Metal4. Trial `v3-pindiode`: rows right above the pins (outside the 25 um halo) and a flow step (`librelane_plugin_pin_diodes.py`, `odb_pin_diodes.py`) that puts a diode on each net there before antenna repair. A buffer beside the pin was tried first on the routed database and dropped: it moves the long wire onto the buffer's input, which needs a nearby diode just the same. First build (run 49346717079) had two 20 um windows in the keep-out: their Metal1 rails crossed no power stripe (PSM-0038) and detailed placement failed on two cells placed in them (DPL-0036). Second build: the keep-out starts two rows higher across its full width instead.
  - 2026-12-14, Claude (user: get rid of the antennas and keep the bound from going negative): the second build (run 49348039653, 82d58e3) passed everything with 0 antenna nets, hold +0.101 / setup +2.111 ns, 63/63 GL, but the SRAM-pin bound corner `fast_sramtyp` fell from +0.009 to -0.027 ns (u_imem1.u_sram/B_DIN[18], 4 pins below 0, all port B data/address of core 1 or 0, none near the diodes: placement variation). Fix: place and route now reads `src/pnr.sdc` (generic SDC + `set_timing_derate -cell_check -early 1.8` on the three SRAM macros), sign-off reads `src/signoff.sdc` (the generic SDC unchanged; needed because sign-off otherwise falls back to `PNR_SDC_FILE`). Checked on that build's layout: `signoff.sdc` gives the sign-off numbers exactly; with 1.8 every SRAM input pin's derated fast slack is at most 0.058 ns above its bound slack, so the 0.1 ns hold margin should leave the bound >= +0.04. `macro_pins.tcl` resets the scale to 1.0 after reading the final SDC (written from the PnR constraints). Third build on this branch.
  - 2026-12-15, Claude: third build (run 49400241905, 257c558) passed gds, precheck, GL (63/63), viewer, test, docs and formal: **0 antenna nets**, setup +1.509 ns (slow), hold +0.106 ns (fast), 0 violations, routing DRC 0, KLayout DRC 0, LVS 0, utilisation 68.1 % / 48.8 % standard cells, 25,688 cells, 81 hold buffers, 10.55 mW; warnings 20 slew / 16 cap / 152 fanout. SRAM-pin hold: fast +0.258, typ +0.290 (design worst), slow +0.611 (design worst), **fast_sramtyp bound +0.151 ns** (u_imem1.u_sram/B_REN). Setup is 0.17 ns below main's 1c0fcbe build (+1.678), inside the run-to-run spread. Both diodes (`ANTENNA_pin0`, `ANTENNA_pin1`) are in the final netlist.

## Program loader (protocol decided 2026-12-01)

Pins: `ui_in[7]` HALT, `ui_in[6]` STROBE, `ui_in[5]` RESUME, `ui_in[4]` LOAD (shared: debug-select bit while running, LOAD while halted). Program bytes arrive on `uio_in[7:0]`; readback goes out on `uo_out[7:0]`. HALT, STROBE and LOAD are synchronised (2 flops) before use.

- **HALT = 1:** everything stops (PC held, no register writes, no pin updates); all `uio_oe = 0` so only the host drives `uio`.
- **STROBE:** the host toggles it once per byte; both edges count.
- **Write (HALT = 1, LOAD = 1).** When LOAD rises, the loader expects an **address byte first**: the first strobed byte is the start address (top bit ignored while `ADDR_W = 7`). After that, bytes come in pairs, `[15:8]` then `[7:0]`; each pair is written to the current address, which then increments.
- **Readback (HALT = 1, LOAD falls to 0).** The address goes back to the start address of the last write, so strobing reads back exactly what was written: `uo_out` shows `[15:8]`, then `[7:0]`, one byte per strobe. Nothing is written while LOAD = 0.
- **Leaving halt (HALT falls):** RESUME = 1 continues from the PC where the core was halted; RESUME = 0 starts from address 0.
- Typical sequence: HALT=1, LOAD=1, strobe address byte + instruction bytes, LOAD=0, strobe to read back and compare, HALT=0.
- **No read protection, on purpose.** Whoever can read the memory can also write it and drive every pin, so hiding it protects nothing; readback is a debug and verification feature. (User question 2026-12-01.)
- History: first proposed with a single HALT/LOAD pin and the address always starting at 0. The user then asked how readback avoids overwriting; options were a read-only pin vs. verify-by-reloading; the user proposed a separate LOAD pin (2026-12-01), and that the first byte sets the start address.

### `loader.v` spec (phase 2 section 6, 2026-12-01)

**Ports**

| Dir | Name | Width | Meaning |
|---|---|---|---|
| in | `clk`, `rst_n` | 1 | |
| in | `halt`, `load` | 1 | synced levels (`ui_in_sync2[7]`, `[4]`) |
| in | `halt_rise`, `load_rise`, `load_fall`, `strobe_edge` | 1 | one-cycle pulses from the top level |
| in | `data_in` | 8 | `uio_sync2`: the byte the host presents |
| in | `instr` | 16 | IMEM read data (the word at `load_addr` while halted) |
| out | `imem_we` | 1 | write enable, high for one cycle |
| out | `imem_waddr` | `ADDR_W` | = `load_addr` |
| out | `imem_wdata` | 16 | = `{hi_byte, data_in}` |
| out | `load_addr` | `ADDR_W` | also the IMEM read address while halted (mux in top level) |
| out | `readback_byte` | 8 | `instr[15:8]` in state 1, `instr[7:0]` in state 2 |

**Registers:** `load_addr`, `start_addr` (`ADDR_W` each), `hi_byte` (8), `byte_state` (2): 0 = expect address byte, 1 = expect/show high byte, 2 = expect/show low byte.

`strobe = strobe_edge && halt` (strobes while running are ignored).

**Events, highest priority first (one `if / else if` chain):**

| # | When | Then |
|---|---|---|
| 1 | `halt_rise` | `load` = 1: state 0. `load` = 0: state 1, `load_addr <= start_addr`. |
| 2 | `load_rise` | if `strobe` in the same cycle: take `data_in` as the address (`load_addr`, `start_addr`), state 1; else state 0. |
| 3 | `load_fall` | `load_addr <= start_addr`; if `strobe` in the same cycle: state 2 (that strobe showed the high byte); else state 1. |
| 4 | `strobe`, `load` = 1, state 0 | `load_addr <= data_in[ADDR_W-1:0]`, `start_addr <=` same, state 1 |
| 5 | `strobe`, `load` = 1, state 1 | `hi_byte <= data_in`, state 2 |
| 6 | `strobe`, `load` = 1, state 2 | (write happens via `imem_we`), `load_addr + 1`, state 1 |
| 7 | `strobe`, `load` = 0, state 1 | state 2 |
| 8 | `strobe`, `load` = 0, state 2 | `load_addr + 1`, state 1 |

**Combinational:** `imem_we = strobe && load && byte_state == 2 && !load_rise && !load_fall && !halt_rise` (no write on a cycle where a higher-priority row ran).

**Reset:** everything 0 (state 0).

**Not the loader's job (top level):** synchronizers and edges, IMEM read-address mux (`halt ? load_addr : pc`), `uo_out` (readback when halted), RESUME / PC restart.

## Serial unit (phase 3, decided 2026-12-02)

- **Scope:** hardware shifting for UART and SPI. Start/stop bits are still sent by the program (`OUT_I` + `DELAY`).
- **Flags in `[1:0]` of `OUT_S`/`IN_S`:**
  - `[0]` bit order: 0 = LSB first (UART), 1 = MSB first (SPI, I2C). Received values are right-aligned.
  - `[1]` clock side-set: 1 = also drive a clock on pin `target_pin + 1` for `OUT_S` and `target_pin − 1` for `IN_S` (both wrap; changed 2026-12-02 so MOSI = p, SCK = p+1, MISO = p+2 share one clock): low for the first half of each bit, high for the second half (SPI mode 0). Needs N ≥ 2.
- **`IN_S` samples mid-bit,** at count `floor(N/2)` of each bit period. This is mid-bit for UART and the rising clock edge for SPI mode 0.
- **I2C stays in firmware for now** (open-drain via `OUT_I` mode 11, `WAIT` on SCL handles clock stretching). At 400 kHz there are 150 clocks per bit, so speed is not a problem.
  - **Later option (if time after the 2027-01-01 checkpoint):** hardware I2C byte transfers. Kept reachable by: free opcodes (originally `01101 01110 01111`; v2 now uses those for `STORE`/`SEND`/`RECV`) (e.g. `I2C_TX`/`I2C_RX` with ACK as the 9th bit), and `pin_driver`'s `alt_oe` already allows open-drain (drive `alt_out = 0`, `alt_oe = !bit`). Firmware I2C is the fallback and stays in the write-up either way.

### `serial_unit.v` spec

- **Ports**
  - In: `clk`, `rst_n`, `halt`, `restart`; `is_rate`, `rate_val[15:0]` = `{rd_data1, rd_data2}`; `is_out_s`, `is_in_s`, `target_pin[2:0]`, `bit_count[2:0]` (000 = 8), `flags[1:0]`; `tx_data[7:0]` = `rd_data3`; `pins[7:0]` = `uio_sync2`.
  - Out: `stall`, `busy`, `rx_data[7:0]`, `alt_sel[7:0]`, `alt_out[7:0]`, `alt_oe[7:0]`.
- **Registers:** `rate_m1[15:0]` (N−1, reset 0 so N = 1), `period_cnt[15:0]`, `bits_left[3:0]`, `tx_sh[7:0]`, `rx_sh[7:0]`, `active`, `done`.
- **Behaviour** (whole block: reset, then `restart` clears `active`/`done`, then only `if (!halt)`):
  - `RATE`: `rate_m1 <= rate_val - 1`. N = 0 gives `FFFF`, i.e. 65,536 clocks, for free.
  - **Arrival cycle** (`OUT_S`/`IN_S`, `!active`, `!done`): `active <= 1`, `period_cnt <= 0`, `bits_left <=` count (0 → 8), load `tx_sh` (for MSB first, pre-shift left by `8 − count` so the first bit is in `[7]`), clear `rx_sh`.
  - **While active**, every clock `period_cnt++`. At `period_cnt == mid` (`mid = floor(N/2)`), sample `pins[target_pin]` into `rx_sh` (LSB first: shift right, new bit into `[7]`; MSB first: shift left, new bit into `[0]`). At `period_cnt == rate_m1`: reset `period_cnt`, shift `tx_sh` toward the output end, `bits_left--`; if it was the last bit, `active <= 0`, `done <= 1`.
  - **Done cycle:** `done <= 0`. The core is released this cycle; for `IN_S` the register write happens now.
  - Total: `count × N + 2` cycles per `OUT_S`/`IN_S` (one setup, one done).
- **Outputs**
  - `stall = (is_out_s || is_in_s) && !done`; `busy = active`.
  - Data bit = `tx_sh[0]` (LSB first) or `tx_sh[7]` (MSB first). Clock bit = `period_cnt >= mid`.
  - `alt_sel`/`alt_oe`: while `active`, the data pin for `OUT_S`, plus pin `target_pin + 1` if the clock flag is set (both `OUT_S` and `IN_S`). Otherwise 0, so the pins fall back to `pin_driver`'s own state.
  - `rx_data`: MSB first → `rx_sh`; LSB first → `rx_sh >> (8 − count)` (right-align).
- **Known limits (from review):** the data pin shows `pin_driver`'s own level for the setup cycle and the done cycle; harmless for UART (<0.5% of a bit at 115200). SPI **receive** needs about N ≥ 6 (≤ 10 MHz) because `uio_sync2` lags the pad by 2 cycles; SPI transmit works down to N = 2.
- **4-wire SPI (decided 2026-12-02, option C):** originally the clock always went on data pin + 1, so `OUT_S` on MOSI and `IN_S` on MISO clocked different pins. Fix: `IN_S` clocks data pin − 1 (`clk_pin = is_in_s ? target_pin − 1 : target_pin + 1`, written by the user). Standard 4-wire SPI now works half duplex (send, then read): `test/assembling/spi_4wire.asm`. Cost: a 3-bit subtract and mux on the pin-override path. **Trade-off:** one shared data pin no longer works, so 3-wire SPI devices need two chip pins (0 sends, 2 receives) wired together to the device's SIO line, released during the reply (`spi_read.asm`). Options not taken: firmware bit-banging (slow), a board resistor trick, a full-duplex instruction (too much logic for the timing margin).
- **Hookup in `project.v`:** `waiting = stall || serial_stall || halt`; `in_data = is_in_s ? rx_data : uio_sync2 & rd_data1`; `wr_en_exec` also needs `&& !serial_stall`; `alt_*` into `pin_driver`; status view bit 5 = `busy`. Decoder: expose `instr[1:0]` as `serial_flags` (same bits as `jump_cond`).

## Pinout (phase 2, agreed 2026-11-29)

(v1 pinout. v2 regroups `ui_in`: see "Halt, loading and debug" under v2.)

| Pins | Running | Halted (loading) |
|---|---|---|
| `ui_in[7]` | HALT/LOAD = 0 | HALT/LOAD = 1 |
| `ui_in[6]` | ignored | STROBE: the host toggles it once per byte |
| `ui_in[5]` | RESUME (see below) | — |
| `ui_in[4]` | debug view select (bit 1 of the view) | **LOAD**: 1 = write, 0 = readback |
| `ui_in[3:0]` | debug view select: `[3]` view bit 0, `[2:0]` register number | unused |
| `uio[7:0]` | the core's 8 GPIO pins (`pin_driver`) | inputs: address byte, then program bytes |
| `uo_out[7:0]` | **debug view** (selected by `ui_in[4:0]`) | readback, one byte per strobe |

- **Why the debug view matters:** gate-level simulation runs on the synthesized netlist, where internal signal names are gone. The pins are the only reliable way to observe the core there. It also helps cocotb tests and demos.
- **Loader address:** set by the first byte after LOAD rises; readback restarts from that address when LOAD falls (see Program loader).
- **PC after HALT falls:** `ui_in[5]` RESUME (**decided 2026-11-29**). 0 = restart at address 0 (default); 1 = continue from where it was halted. That gives pause/resume and single-stepping for debugging.
- **Debug view select (decided 2026-11-30):** `ui_in[4:3]` picks what `uo_out` shows while running:

  | `ui_in[4:3]` | `uo_out` shows |
  |---|---|
  | `00` | `{stalled, PC[6:0]}` |
  | `01` | register R`ui_in[2:0]` |
  | `10` | live pin state (`uio_in`) |
  | `11` | status: halted, DELAY/WAIT stall, serial busy, return-stack depth, ... |

  This uses all spare `ui_in` pins, but it is only a mux, so pins can be reclaimed later (e.g. for pin mapping).

## First hardening run (2026-12-02, commit `e0e5a12`, 20 ns clock)

GDS job passed in 85 min. Precheck was still running; GL test failed (expected, see below); viewer failed because GitHub Pages is not enabled.

| Metric | Value |
|---|---|
| Standard cells (logic, flops, buffers, hold fixes) | 15,791 (98,740 including fill/decap) |
| Flip-flops | 2,230 (2,048 of them are the instruction memory) |
| Hold-fix delay cells | 2,265 (mostly the memory flops' short "keep my value" feedback paths) |
| **Utilisation** | **21.3 %** of the 8x4 core area |
| Power (typical) | 12.4 mW |
| Worst setup slack, slow corner (1.08 V, 125 C) | 1.18 ns overall; **4.03 ns register-to-register** |
| Worst setup slack, typical corner | 6.62 ns |
| Worst hold slack | 0.11 ns (fast corner), no violations |
| Setup / hold / slew / cap violations | 0 / 0 / 0 / 0 |
| Max-fanout warnings | 162 (warnings only; slew and cap are met) |

**Reading the timing.** The worst path starts at the HALT synchroniser flop, goes through the IMEM read-address mux (`halt ? load_addr : pc`), the 128-to-1 memory read mux, the decoder and the debug-view mux, and ends at **`uo_out` (an output port)**. TT's constraints assume 4 ns of external delay on every output, so combinational paths that end at a pin are charged extra.

**What it means for 60 MHz (16.67 ns):**
- Register-to-register paths: about 4.03 - 3.33 = **~0.7 ns slack left**: passes, but tight, at the worst corner.
- Paths into `uo_out`: about 1.18 - 3.33 = **~-2.2 ns: would fail**. Fix: register `uo_out` (one flop stage; the debug view and readback appear one cycle later, which the pin-level tests already tolerate).
- Decision pending: register `uo_out`, then try `CLOCK_PERIOD` 16.67; otherwise stay at 50 MHz.

**GL test failure:** `test/test.py` is the old cocotb test. It relies on `program.hex`, which does not exist in a netlist, so the instruction memory is X and `uio_out` cannot be converted to an integer. To fix: port the pin-level loader test to cocotb.

**Power-up note:** the instruction memory has no reset, so after reset the core executes random memory (and may drive `uio` pins) until the host halts it. Either the host must hold HALT high through reset, or the design should start halted. Decision pending.

Layout render: in the `gds_render` artifact of the GDS run (10 MB PNG, not committed).

## Second hardening run (2026-12-02, 16.7 ns clock = 60 MHz, serial unit included)

GDS passed: DRC 0, LVS match, 0 antenna violations, 0 setup/hold violations, utilisation 22.1 %, 2,293 flops, 16.4 mW.

| Corner | Setup slack (reg-to-reg) | Hold slack |
|---|---|---|
| fast 1.32 V, -40 C | 8.03 ns (10.15) | 0.108 ns |
| typical 1.20 V, 25 C | 5.24 ns (6.77) | 0.287 ns |
| **slow 1.08 V, 125 C** | **0.555 ns (0.907)** | 0.606 ns |

- **WARNING: timing margin is extremely tight.** 0.56 ns is about 3 % of the clock period at the slow corner. Before adding ANY logic (hardware I2C, new opcodes, wider compares, more debug muxing), check what it adds to the critical path, and re-run the GDS flow after every RTL change. Fallback if it breaks: 50 MHz (`CLOCK_PERIOD` 20), which costs UART/SPI rates nothing important (only RATE values change).
- 9 max-slew warnings in the slow corner, all on one net (driver `_13272_/Y`, about 8 loads, 3.04 ns vs 2.51 ns limit). Not a timing failure; TT precheck does not check slew. Possible fix later: lower `MAX_FANOUT` or let resizer buffer it.
- 165 max-fanout warnings, all clock-tree leaf buffers (16-18 flops each vs a soft limit of 8). Expected from CTS; ignore.

## v2: dual core, shared SRAM, pipeline (spec, decided 2026-12-03)

Work happens on a `dual-core` branch. Tag `v1-single-core` first: that is the fallback submission.
Merge only if v2 passes GDS, the gate-level test and the full test suite (checkpoint around 2027-01-01).

### Memory
- **Size and read timing:** 256 x 16, shared by both cores, in an `imem` wrapper with a synchronous read (the address goes in on a clock edge, the data comes out after it).
- **Two build options:**
  - `USE_SRAM = 1`: the IHP macro `RM_IHPSG13_2P_256x16_c2_bm_bist` (dual port, 420 x 137 µm, about 1.8 tiles). The CMOS5L PDK links to the SG13G2 SRAM library, and the macro uses only Metal1-4.
  - `USE_SRAM = 0`: flip-flops with the same cycle behaviour (`ADDR_W` 7 if area or timing needs it).
- **Ports:** one per core. Port A belongs to core 0 and port B to core 1. Each core fetches and `STORE`s through its own port, so one core never takes a cycle from the other.
- **Host loader:** writes through the port of a core that is halted, and only then.
- **Macro tie-offs:** `BIST_EN` = 0 and the other BIST inputs 0, `BM` = all ones. Gate-level simulation uses the PDK behavioural model.
- **Open:** confirm with Tiny Tapeout that CMOS5L user projects may use the SRAM macros (the user is asking on Discord).

### Memory controller (in the `imem` wrapper)
- **Write-protect range per core:** a low and a high 8-bit bound.
  - A `STORE` outside its core's range is dropped and sets that core's sticky **protection fault** bit. It does not stall, so timing stays exact.
  - Only the host sets the ranges, while that core is halted. Programs cannot change them, so a buggy program cannot unlock itself.
  - Host loading ignores the ranges.
- **Read during write** (one core reads address X while the other writes X): **bypass.** An 8-bit address compare feeds the new data straight to the reader, the same result as if the write had come first.
- **Two writes to one address in the same cycle:** only possible if the host made the ranges overlap.
  - The core with **priority** wins, and the other write is dropped.
  - A sticky **collision** bit is set.
  - Priority is a host-set config register (1 bit for 2 cores, 3 bits for 8).
- **No case stalls a core.** Stalling on the other core's memory access would make one program's timing depend on the other.
- **Timing watch:** the bypass mux sits before the instruction register. Check it in the first GDS run.

### Pipeline (fetch, execute; spec 2026-12-03, as built after step 10)

As built, the pipeline is fetch (the SRAM registers the address), an instruction register holding the word and its registered decode flags (step 10), then execute. The instruction register sits where the spec's fetch/execute boundary was, so a program still sees two stages: every cost below is the same as in the 2-stage spec, and a taken jump still loses exactly one fetch.
- **Fetch:** the core always fetches PC + 1.
- **Jump-type instructions** (`JMP`, `CALL`, `RET`, `JMPA`, `JMPB`) **always take 2 cycles, taken or not.** Everything else takes 1 cycle (plus any stall).
  - So timing never depends on data: both sides of a branch cost the same.
  - A loop with an unknown number of turns is still exact per turn. To line up with outside events, use `WAIT` (about 1 cycle late), not a polling loop (up to one loop length late, at least 3 cycles: `IN_P` + jump).
- **`STORE`** takes 3 cycles (changed from 2 in step 9, 2026-12-05): execute, write (the registered write uses the core's own port, whose fetch is lost), refetch `pc_e + 1`.
- **No dynamic branch prediction:** it would make timing depend on history and break cycle-exact programs.
- **No more than 2 program-visible stages:** the pads limit the useful clock to about 60-66 MHz, so a shorter cycle buys nothing.
  - Extra stages would add jump penalties and data hazards for no speed gain.
  - 2 stages already take the memory read out of the execute path, which was the timing problem. Step 10's instruction register (registered decode) is a timing register inside this structure, not a third stage: it adds no jump penalty and no hazard.
- **No data hazards:** registers are read and written in the same (execute) stage.
- **Instruction register (step 10, 2026-12-05):** the memory output is decoded in its own stage: the control flags are registered with a 16-bit instruction register (variant B, chosen by the user), and execute starts from those flops. The fetch address goes straight from the next-address logic into the SRAM (the macro registers it itself), so a jump still reaches its target one cycle later and every cost above is unchanged. See the step 10 section.
- **Stalls** (`DELAY`, `WAIT`, serial, `RECV`, `SEND`) freeze both stages.
- **Example programs:** their timing comments must be re-derived. The UART tests check edges to within 2 %, so they catch mistakes.

### Cores
- **Each core has its own:** registers, PC, return stack, `RATE`, serial unit and status byte.
- **Start addresses:** core 0 starts at address 0 of page 0 and core 1 at address 0 of page 1 (word 256) since step 11 (was 128).
  - A host-set start address for core 1 is future work.
- **Enabled-cores mask** (host config register): a disabled core stays halted. A core with no program would otherwise run garbage.
- **No instruction for one core to halt another** (the only real use would be a watchdog). This is future work, with a free opcode kept for it.

### Halt, loading and debug (host side)
(Updated 2026-12-04, step 6b decisions. Replaces the phase 2 pinout for v2.)

**v2 `ui_in` pinout.** Regrouped so the nibble-loader data bits are `ui[3:0]`, side by side. The control pins sit on top.

| Pin | Running | HALT rises (sampled) | Halted | HALT falls (sampled) |
|---|---|---|---|---|
| `ui[7]` | HALT = 0 | HALT = 1 | HALT = 1 | HALT = 0 |
| `ui[6]` | ignored | **halt mode**: 0 = all cores, 1 = one core | STROBE (both edges count) | ignored |
| `ui[5]` | debug view bit 1 | — | **LOAD**: 1 = write, 0 = readback | — |
| `ui[4]` | debug view bit 0 | — | **CONFIG**: 1 = config registers, 0 = program memory | — |
| `ui[3]` | debug core select | — | one-core mode: nibble bit 3 | **RESUME** |
| `ui[2:0]` | register number for the register view | **core select** (one-core mode) | one-core mode: nibble bits 2:0 | — |

- Changes from v1: LOAD moves `ui[4]` -> `ui[5]`, CONFIG `ui[3]` -> `ui[4]`, RESUME `ui[5]` -> `ui[3]`, debug view select `ui[4:3]` -> `ui[5:4]`. HALT, STROBE and the register number stay. The tests' host helpers move with it.
- `ui[6]` is safe to share: STROBE only counts while halted, and the mode is only sampled on the HALT rising edge. The host sets the mode first, then raises HALT, then starts strobing.
- `ui[3]` is safe to share: RESUME is only read on the HALT falling edge, and the debug core select only matters while running.

**Per-core halt.** When HALT rises, the chip latches the mode (`ui[6]`) and, in one-core mode, the core number (`ui[2:0]`; only bit 0 is used with 2 cores). The latched values hold until HALT falls.
- All-core mode: every core halts, as in v1.
- One-core mode: only the selected core halts; the others keep running, cycle-exact.
- `halted[1:0]`: each core gets its own `halt_c` and `halt_fall_c`. A core that is disabled in the enabled mask stays halted whatever the pins do.

**Loader, two data paths, chosen by the latched mode.** The byte protocol (address byte first, then `[15:8]`, `[7:0]` per word, auto-increment, readback when LOAD falls) is the same in both.
- **All-core mode: 8-bit, on `uio_in[7:0]`,** one byte per strobe. Fast start-up loading. All `uio_oe` = 0, so the host can drive `uio`.
- **One-core mode: 4-bit nibbles, on `ui[3:0]`,** two strobes per byte, **high nibble first**. So 2 strobes for the address and 4 per word. `uio` is not touched, so the running core keeps its pins.
  - Cost: a 4-bit holding register and a nibble-phase bit in the loader, plus a 2-to-1 mux on its data input.
  - The loader writes through the **halted core's** memory port (never the running core's), as `STORE` does.
  - Readback: `uo_out` still shows a full byte per word half. In nibble mode the readback byte advances every 2 strobes, in step with the write side.
  - Chosen over the user's first idea (load R1-R3 over the spare pins, then single-step a fixed `STORE R3, R1, R2` word): that needs a single-step mode in the halted core, the fixed word is random at power-up and can be overwritten, and it costs 6 strobes per word instead of 4.
- **Config writes:** CONFIG (`ui[4]`) = 1 while halted makes the loader write config registers instead of program memory, same protocol. Only allowed in all-core mode (the config affects every core). Registers:
  - `0x00` enabled-cores mask, **reset `01`** (only core 0 runs, so all v1 programs and tests work unchanged and core 1 never runs random memory);
  - `0x01` initial pin owners (the host's write port into the pin controller);
  - later (step 8): write-protect ranges, write priority.

**Pins of a halted core are released.** `uio_oe = pin_oe & ~halted_pins`, where `halted_pins` is the set of pins owned by a halted core. In all-core mode that is every pin (as in v1); in one-core mode only the halted core's pins go high-Z, and the running core's pins keep working. Pin state is kept, so the pins come back as they were on resume.

**Debug view:** while running, `ui[3]` picks the core shown by the debug view, `ui[5:4]` picks the view and `ui[2:0]` the register.
- Scalable alternative for more than 2 cores: a 3-bit host-set register.

**New status bits** in the status view:
- stalled on `RECV`;
- stalled on `SEND`;
- protection fault (sticky);
- write collision (sticky).

### Central pin controller
- **State:** it holds the only pin state (level and direction) and an **owner for each pin** (1 bit for 2 cores, wider for more).
- **Updates:** each core sends pin updates, and each pin applies only its owner's update.
  - This includes the `ZERO`/`Z` modes on unselected pins, so one core's `OUT_P ... Z` cannot release another core's pins.
- **Serial units:** each core keeps its own serial unit, which overrides only that core's pins.
- **Reading:** every core can read every pin (`IN_P`, `WAIT`).
- **Owners** are set by the host config at start-up, and at run time by `PINOWN`.

### Mailboxes
- **One inbox per sender per core:** each core has one inbox from every other core, so there are no collisions and no priority rule.
  - 2 cores: 2 inboxes. 4 cores: 12.
- **Each inbox is a 2-deep queue** (changed 2026-12-04 from a single 9-bit box; see the detailed design below): 8 data bits per slot plus a count. A message of 0 is "count 1, data 0", not "empty".
- **Deadlock** (a core waits on `RECV` for a message that never comes) is a program bug, like `WAIT` on a pin that never changes.
  - The status bit makes it visible, and per-core halt recovers from it.
  - Programs that must not block poll with `MBOX`.

### Mailboxes: detailed design (decided 2026-12-04: Claude's proposal; the user chose a 2-deep queue per direction and the status pages)
**Where they live.** One shared `mailbox.v`, instantiated once in `project.v`, not inside the cores (a box is written by one core and read by another). For 2 cores it holds two boxes: `box[1][0]` (core 0 -> core 1) and `box[0][1]` (core 1 -> core 0). Generalises to `box[to][from]` for `from != to`.

**Each box is a FIFO queue, `MBOX_DEPTH` = 2 (parameter, 1 or 2)** (user's idea, 2026-12-04) (depth 2 confirmed by the user on 2026-12-20, after an earlier mention of depth 3): a sender does not stall just because the receiver is one message late. Order is kept (`RECV` takes the oldest). Two independent boxes were rejected: the receiver could not tell which came first. Storage per box: 2 x 8 data bits plus a 2-bit count (0, 1, 2). `MBOX_DEPTH` = 1 falls back to the single box if area or timing needs it, with no program changes. About 40 flops and 160 cells for 2 cores.

In the rules below, "full" means the count equals `MBOX_DEPTH` and "empty" means the count is 0.

**Timing rules (cycle-exact, no data dependence beyond the stall):**
- `SEND n, Rs` stalls while `box[n][me]` is full (from the *registered* count). On the cycle it completes, `Rs` joins the queue at the next clock edge.
- `RECV Rd, n` stalls while `box[me][n]` is empty. On the cycle it completes, `Rd` is written with the oldest message, which leaves the queue at the next edge.
- Both look only at the registered count, so there is no combinational path from one core's decoder to the other core's stall.
- **Latency:** a `SEND` completing at cycle t lets a waiting `RECV` complete at t+1, exactly. **Throughput** with depth 2: one message per cycle (a `SEND` and a `RECV` on the same queue in the same cycle both complete when it holds 1 message). With depth 1 it would be one per 2 cycles.
- **Same cycle on one queue:** each side checks the registered count. Full: `RECV` completes, `SEND` stalls one cycle. Empty: `SEND` completes, `RECV` stalls one cycle and gets the new message next cycle. In between: both complete, the count stays the same. No message is ever lost or duplicated.
- **Invalid core number** (`n == me` or `n >= NUM_CORES`): `SEND` and `RECV` are NOPs that take 1 cycle and never stall; `RECV` leaves `Rd` unchanged. (Alternative: stall forever, which shows up as a deadlock. NOP chosen because it is easier to see in the PC view and cannot hang a core.) `MBOX` shows 0 for those bits.
- `MBOX Rd, IN`: bit k = at least one message from core k waiting. `MBOX Rd, OUT`: bit k = my queue to core k is full (a `SEND` to k would stall). Bits above `NUM_CORES - 1` and bit `me` are 0. Never stalls.

**Inside the core.**
- New decoder flags `is_send`, `is_recv`, `is_mbox`, plus `mbox_core = instr[10:8]` for `SEND` and `instr[7:5]` for `RECV`, and `mbox_out = instr[0]`.
- New stall `mbox_stall = (is_send && !send_ok) || (is_recv && !recv_ok)`, from the mailbox. It joins `stall` (so `waiting`, `imem_ren` and the PC freeze), and `wr_en_exec` also needs `!mbox_stall` (unlike `WAIT`, a stalled `RECV` has a register write it must not do yet).
- Write data: `RECV` and `MBOX` use source `01` (I/O unit), with `in_data = is_recv ? recv_data : is_mbox ? mbox_bitmap : (IN_P/IN_S as now)`. No new write-source code is needed.
- Core ports: out `send_en` (completes this cycle, i.e. `is_send && send_ok && !halt`), `recv_en`, `mbox_core[2:0]`, `send_data[7:0]` (`rd_data1`, field `[7:5]`); in `send_ok`, `recv_ok`, `recv_data[7:0]`, `mbox_in[7:0]`, `mbox_out[7:0]`.
- A halted core executes nothing, so it never sends or receives. Its boxes keep their contents.

**Clearing.** Reset clears every box. **Restart** of core i (HALT falls with RESUME = 0 while i is selected) clears every box to and from core i, so a reloaded program does not see stale messages. **Resume** keeps them. A core that is waiting on `RECV` when the other core is restarted keeps waiting until the new program sends.

**Status view pages** (decided 2026-12-04). In the status view (`ui[5:4]` = 11) the register number `ui[2:0]` is unused, so it picks a page. No new pins.
- **Page 0** (`ui[2:0]` = 0): the existing byte, with bit 1 = stalled on `RECV`, bit 0 = stalled on `SEND` (the two free bits).
- **Page 1:** bit 7 = protection fault (sticky, step 8), bit 6 = write collision (sticky, step 8), bits 3:2 = how many messages are waiting in my inbox from the other core (0-2), bits 1:0 = how many are in my queue to it (0-2). Others 0.
- Pages 2-7 read 0 (free for later).
- Step 7 builds the paging with page 1's mailbox counts; step 8 fills bits 7:6.
- **Step 8 also adds config registers** for the sticky bits (decided 2026-12-04): the host reads them while halted (all-core mode, like the enabled mask); writing a 1 to a bit clears it. Register numbers are chosen in step 8.

**Host access:** none planned. The host sees the stall bits and can restart a core; reading boxes directly is future work.

**Timing watch:** `send_ok` goes through a mux on `mbox_core` into the stall and then the PC and memory read enable, like the `WAIT` path. Check it in part 4.

### New instructions (proposed encodings)

| Instruction | Opcode | Fields | Does | Stalls |
|---|---|---|---|---|
| `STORE Raddr, Rhi, Rlo` | `01101` | `[10:8]` Raddr, `[7:5]` Rhi, `[4:2]` Rlo | if `Raddr` is in this core's range: instruction memory `[Raddr]` = `{Rhi, Rlo}` | always 3 cycles (own port) |
| `SEND n, Rs` | `01110` | `[10:8]` core n (immediate), `[7:5]` Rs | my inbox at core n = `Rs`, full = 1 | only while my previous message to n is unread |
| `RECV Rd, n` | `01111` | `[10:8]` Rd, `[7:5]` core n (immediate) | `Rd` = message from core n, full = 0 | only while there is no message from n |
| `MBOX Rd, IN/OUT` | `01010` | `[10:8]` Rd, `[0]` 0 = IN, 1 = OUT | IN: bit k = message from core k waiting. OUT: bit k = my message to core k still unread | never |
| `PINOWN Rmask, Rowner` | `00110` | `[7:5]` Rmask, `[4:2]` Rowner | pins in `Rmask` now belong to core `Rowner` | never |

- **Field names:** `Rs` = source register, `Rd` = destination register.
- **Core numbers:** a 3-bit core number allows up to 8 cores in the encoding. The hardware starts with 2 (`NUM_CORES` parameter). An 8-bit `MBOX` bitmap covers all 8.
- **Polling pattern:** `MBOX R7, IN`, then a `JMPA` on bit k, then `RECV` only if bit k is set. This way `RECV` never stalls.
- **`WAIT` on a mailbox:** add it if timing allows after the pipeline is in. Otherwise `MBOX` plus a jump does the same job, but with coarser timing.
- **`PINOWN` is cooperative:** any core may move any pin. Programs are responsible for not stealing pins in the middle of a transfer.
- **Free opcodes left:** `00010 01011 11011 11110 11111`.

### Build order and test plan
Each step ends with the full existing suite passing (cocotb + Verilog benches), plus the new tests listed. Mutation-check every new test.

1. **Tag `v1-single-core` and create the `dual-core` branch.**
2. **`imem` wrapper (flip-flop model, synchronous read) and the 2-stage pipeline, single core.**
   - Re-derive the timing in the example programs.
   - New tests: jump cost is 2 cycles, taken and not taken, for every jump type; halt and resume in the middle of the pipeline; the loader works with a synchronous read.
3. **256 words and an 8-bit loader address.**
   - Test: load and read back all 256 words.
4. **`STORE`, single core.**
   - Test: a program writes a word and then jumps to it; `STORE` takes 2 cycles.
4b. **Registered memory write port** (added 2026-12-04 after the GDS run on `07bc69f`).
   - Why: setup slack at the slow corner fell from +6.47 to +3.47 ns. The critical path runs from the HALT flop through the loader/`STORE` select and the 8-to-256 write decode to the memory write enables, about 3 ns of it in fanout buffers. Steps 5-8 add more logic in front of the same decode.
   - Change: in `imem.v`, register `we`, `waddr` and `wdata` (25 flops) and drive the memory's write port from the registers, so every write (loader and `STORE`) lands one cycle later. `STORE` stays 2 cycles. This also matches the SRAM macro, whose inputs are registered (step 9).
   - Hazard: in the cycle after a `STORE`, the fetch can read the address being written while the memory still holds the old word. Simulation shows it: `test_store_cost` (a `STORE` into the next word) runs the old word. Fix: forward the pending write to the read (`instr <= (we_q && waddr_q == raddr) ? wdata_q : rdata`). This is the same read-during-write bypass the memory controller (step 8) needs anyway.
   - Tests: the existing suite, `test_store_cost` in particular. Then a GDS run to check the slack is back near +6 ns.
5. **Pin controller with owners** (still one core, every pin owned by core 0).
   - Test: the existing protocol tests pass unchanged.
6. **Second core.**
   - Covers: per-core halt, the enabled mask, core 1 at 128, config writes through CONFIG (`ui[4]`), the nibble loader, the regrouped pinout, and debug core select.
   - **6a** (done, `0f0464a`): move the core into `pio_core.v`, instantiated in a `generate` loop, `NUM_CORES = 1`.
   - **6b**, one part per commit, each ending with the full suite passing:
     1. (done, `77434a6`) Dual-port `imem`: two read ports, two registered write ports, cross-port forward, port 0 wins a same-address write. Port 1 tied off. Bench `test/imem2p`.
     2. (done, `72164ea`) Per-core `PINOWN` inputs in `pin_driver`; core 0 wins a pin both name. Bench `test/pindrv`.
     3. (done, `2f18e10`) Per-core halt wiring: `sel_q` (cores this halt applies to, loaded at the sync1 rise), `halt_c`, `halt_fall_c`, per-core `halt_imem_q`. Every core selected for now. Test `test_start_halted`.
     4. (done, `dc2dfc7`) **Config registers** (`config_regs.v`). The loader's word write goes to a config register instead of memory while CONFIG = 1 (`ui[3]` until part 5 moves it to `ui[4]`). Address byte = register number, value = the low byte of the word.
        - `0x00` enabled-cores mask, reset `01`. A disabled core stays halted: `halt_c[i]` also ORs in `~enabled[i]`, and `halt_fall_c[i]` needs `enabled[i]`.
        - `0x01` pin owners: a host write port into `pin_driver` (`host_owner_we`, `host_owner`), which sets all 8 owner bits at once. Lowest priority after the cores' `PINOWN`, but only written while every core is halted, so they never meet.
        - Readback with CONFIG = 1 shows `{8'h00, register}`, so the host can verify config the same way as program memory. Unknown registers read 0.
        - **CONFIG is latched when LOAD rises** and cleared when HALT rises (found in review): the pin is shared with a debug-view bit, and a level-sensitive CONFIG turned plain memory readbacks into config readbacks whenever the host had left that view selected. The host sets CONFIG before raising LOAD; the test helpers do this (`set_load(v, config)`).
        - The pin driver loads the owners one cycle after the config write (`owner_we` is registered), so it takes the new value.
        - Config writes are ignored in one-core halt mode (part 6 adds the mode; until then every halt is all-core).
        - Tests (cocotb): write and read back both registers; a disabled core 0 does not run; owners written by the host take effect (pins given to core 1 ignore core 0's `OUT`); reset values.
     5. (done, `0e34838`) **Regrouped `ui` pinout** (see "Halt, loading and debug"): LOAD `ui[4]` -> `ui[5]`, CONFIG `ui[3]` -> `ui[4]`, RESUME `ui[5]` -> `ui[3]`, debug view `ui[4:3]` -> `ui[5:4]`. RTL change by the user; host helpers in `test.py` and `test/common/host_tasks.vh` updated by Claude in the same commit. Tests: the existing suite, unchanged in meaning.
     6. (done, `0c12f21`) **Second core on.** `NUM_CORES = 2`:
        - core 1 on memory port 1 (fetch and `STORE`), starting at 128;
        - `sel_now` from the halt mode pin (`ui[6]`) and core number (`ui[2:0]`, sampled at the sync1 rise);
        - the loader writes and reads through the halted core's port (port 0 in all-core mode);
        - `uio_oe = pin_oe & ~halted_pins` (`halted_pins` = pins whose owner is halted);
        - debug core select on `ui[3]` while running, status view per core;
        - core 1's pin gates use `halt_c[1]`.
        - Tests: the step 6 list below, plus one-core halt of each core while the other runs, and the selection logic left untested in part 3.
     7. (done, `982a5a0`) **Nibble loader** (one-core mode): 4 bits per strobe on `ui[3:0]`, high nibble first; a 4-bit holding register and a phase bit in the loader, data mux chosen by the latched halt mode. Readback advances every 2 strobes. Tests: load and read back core 1 by nibbles while core 0 keeps a UART running with no glitch, `uio` untouched.
     8. GDS run and timing check on the result (the other session watches these).
     - **As built (parts 5-7, 2026-12-04, written by Claude at the user's request during exams):**
       - Halt mode and core number are sampled with HALT at the sync1 stage (`sel_now`), together with `one_core_q`. Only `ui[0]` is used as the core number with 2 cores.
       - The loader uses one memory port: core 0's in all-core mode, the halted core's in one-core mode (`ld_port`); readback comes from the same port (`instr_ld`). A halted core's port reads the loader address.
       - Nibble mode is a front end in `project.v` (`nib_phase`, `nib_hi`) in front of the unchanged byte loader: every second STROBE toggle gives the loader one byte. HALT or LOAD changing restarts at the high nibble.
       - `uio_oe = pin_oe & ~halted_pins`, `halted_pins` from the new `pin_owner` output of `pin_driver` and `halt_c`. A disabled core counts as halted, so pins given to it are released: `test_pinown` now expects `z` on them.
       - **Host rules found while testing:** set the halt mode on `ui[6]` before raising HALT (STROBE leaves it at either level); `ui[3]` is RESUME at the HALT fall and the debug core select while running, so put it back on the watched core after HALT falls (the helpers do both); CONFIG must be set before LOAD rises.
       - Mutation checks: part 6, 8 of 10 caught (missed: core 1's pin gate, which `pio_core` already applies, so removing it changes nothing; the port 1 read mux, caught by part 7's test); part 7, all 7 caught after adding the one-nibble abort case.
   - Tests:
     - UART on core 0 and SPI on core 1 run at the same time, each still cycle-exact;
     - halt and reload core 1 while core 0 keeps transmitting with no glitch;
     - the `ZERO`/`Z` modes of one core never touch the other core's pins;
     - `PINOWN` hands a pin over.
7. **Mailboxes.** Detailed plan proposed 2026-12-04 (see "Mailboxes: detailed design (proposed)" below). Parts, one per commit:
     1. **ISA and decoder:** `OP_SEND`, `OP_RECV`, `OP_MBOX` in `flexpio_isa.vh`; decoder flags `is_send`, `is_recv`, `is_mbox`, the core-number field, the IN/OUT bit; `RECV` and `MBOX` write with `wr_data_src = 01` (I/O unit). Assembler and its tests. Nothing connected yet, so the full suite passes unchanged.
     2. **`mailbox.v`** on its own (FIFO, `MBOX_DEPTH` = 2), with a Verilog bench `test/mbox`: send then receive, a message of 0, order kept, two sends without a receive do not stall but a third does, same-cycle `SEND` + `RECV` at counts 0, 1 and 2, invalid core numbers, clear on restart, `MBOX_DEPTH` = 1.
     3. **Core and top-level wiring:** the mailbox ports on `pio_core`, the new stalls in `waiting`/`imem_ren`/`wr_en_exec`, `in_data` mux, status bits `[1:0]` and status page 1, the restart clear. cocotb tests from the list below.
     4. GDS run and timing check.
   - **As built (Claude, 2026-12-05, user asked Claude to write step 7 during deadlines):** parts 1-3 in one commit.
     - Decoder: `is_send`/`is_recv`/`is_mbox` join the registered control flags (`ctl_q`, now 26 bits); `mbox_core` = `instr[11] ? [7:5] : [10:8]` (opcode bit 0 tells `RECV` from `SEND`, cheaper than the flags), `mbox_out` = `[0]`. `RECV`/`MBOX` write through source `01`.
     - `mailbox.v`: one queue per ordered core pair (`box[to][from]`, generate loops, flattened state), registered counts only, so neither core's stall sees the other's instruction. Outputs per core: `send_stall`, `recv_stall`, `recv_wr` (0 for an invalid core number: no write, no stall), oldest message, `MBOX` bitmaps, page 1 counts. A restart of core i (`halt_fall_c[i]` with RESUME = 0) clears the queues to and from it.
     - Core: `mbox_stall` joins `waiting`; `wr_en_exec` also needs `!mbox_stall` and, for `RECV`, `recv_wr`.
     - Status view: `ui[2:0]` picks the page (page 0 bits 1:0 = `RECV`/`SEND` stall; page 1 bits 3:2 in-count, 1:0 out-count; bits 7:6 left 0 for step 8; pages 2-7 = 0). The 7-bit PC view's stall bit includes the mailbox stalls.
     - Tests: 28/28 cocotb on both builds (new: `test_mailbox`, `test_mailbox_latency`, `test_mailbox_restart`), bench `test/mbox` at depths 2 and 1, assembler encodings and errors. 15 of 15 mutations caught (two needed new checks: `MBOX OUT` at count 1, and a waiting `RECV` must not write).
     - Full-duplex UART demo (added the same day): `test/assembling/uart_full_duplex.asm`, core 0 receives on pin 1 and `SEND`s, core 1 `RECV`s and transmits on pin 4. `test_uart_full_duplex`: 8 bytes back to back (no idle between frames) at nominal, 2 % fast and 2 % slow; all come out in order, edges within 0.48 % of a bit. The slow bytes ending in a 0 data bit caught the receiver re-arming before the stop bit (`IN_S` ends inside the last data bit when the sender is slow), fixed with a `WAIT` for RX high. `uart_echo.asm` has the same pattern but its 10-bit echo hides it. The transmitter keeps up, so the queue never holds 2 messages here: depth 1 also passes (queue depth is covered by `test_mailbox` and the bench); removing the mailbox stall fails it.
     - Not done: the deadlock-then-per-core-halt test.
     - **GDS (`b92040f`, run 47538698748):** GDS, gate-level test and viewer pass; slow-corner setup **+5.23 ns** (was +5.25 before the mailboxes; typ +9.45), hold worst +0.058 ns, 0 violations, 0 routing DRC, 7,091 cells, 13.3 %, 4.7 mW. Worst path: core 1's instruction register field bits -> stall -> `imem` forward flags, as before; the mailbox adds nothing measurable.
   - Tests:
     - a message of 0 is still a message;
     - two messages queue in order, a third `SEND` stalls;
     - status page 1 shows the queue counts;
     - `SEND` and `RECV` stall only as specified;
     - the `MBOX` bitmaps;
     - a deadlock shows the status bit and is recovered by per-core halt;
     - a full-duplex UART demo: core 0 receives, core 1 transmits, connected by a mailbox.
8. **Memory controller.**
   - Tests: a `STORE` outside the range is dropped and sets the fault bit; read-during-write bypass; same-cycle double write with each priority setting and the collision bit.
   - **As built (Claude, 2026-12-05, after step 11; ranges replaced by page write masks as the user approved):**
     - Config `0x02` page write masks (bit 2i + p: core i may `STORE` into page p; **reset `0F`**, everything allowed as before, so the host opts in to protection), `0x03` priority (bit 0 = 1: port 1 wins a same-address double write; reset 0 = port 0 as before), `0x04` sticky flags ([2i] fault, [2i+1] collision of core i; write 1 to clear, a set in the same cycle wins).
     - `project.v`: `st_ok[i]` = the mask bit for the `STORE`'s page (its top address bit, from the core's data-page flop, so no register-file path); a `STORE` outside it is dropped and sets the fault flag. The loader ignores the masks. Nothing stalls: a dropped `STORE` still takes its 3 cycles.
     - `imem.v` (both builds): `clash` from the registered write signals; `we0_ok`/`we1_ok` drop the loser chosen by `prio1`; held outputs follow the winner on a clash (SRAM: `fsrc` picks `prio1` when both ports hit). `collide` pulses in the landing cycle and sets both cores' collision flags.
     - Status page 1: bit 7 fault, bit 6 collision of the core shown.
     - Tests: `test_mem_protect` (dropped `STORE`, fault bit and config readback, the other page written, clear), `test_mem_collision` (both cores `STORE` page 1 @70 in the same cycle under each priority: winner's word, both collision bits), `test_config` reset values, `tb_imem2p` priority cases on both builds; also `test_mailbox_deadlock` from the step 7 list. 34/34 on both builds; 12 of 12 mutations caught.
9. **Swap in the SRAM macro** (if Tiny Tapeout allows it), gate-level simulation with the PDK model, then GDS and timing.
   - If timing or area fails: fall back to `USE_SRAM = 0` with `ADDR_W` 7, or submit v1.
   - Remove the step 4b write registers in the SRAM build: the macro captures `we`/`addr`/`din` on the clock edge itself, so keeping them would delay writes by 2 cycles.
   - Move the bypass one cycle later: the SRAM's read data appears the cycle after the address, so register the match (`raddr == waddr && we`) and `wdata`, and select them at the macro output.
   - Check the macro's read-during-write behaviour across its two ports (old data or undefined) in its datasheet.
   - **Moved ahead of steps 7-8 (2026-12-05):** the GDS run on `668d099` (flop memory, 256 words, 2 read ports) jammed in detailed routing: 44,225 violations after the first pass (Metal2/Metal3 shorts and spacing), the second pass barely improving. Side branch `dual-core-addr7` (`ADDR_W` 7, flop memory) runs in parallel as a routability fallback.
   - **Macro facts** (datasheet, `sg13cmos5l_sram`, a native CMOS5L library in the IHP PDK): 136.97 x 419.95 µm, Metal1-4 only. One address per port (read OR write per cycle). Output holds while `REN` = 0; same-port read+write = write-through (new data). **No conflict handling between ports** (same-address cross-port read/write is undefined). `A_DLY`/`B_DLY` must be tied to 1. **Clock to data out 5.14 ns at the slow corner** (vs about 0.4 ns from the old instruction flops): the execute stage loses about 4.7 ns of its 16.7 ns. Setup times under 1 ns.
   - **RTL as built (Claude, 2026-12-05):** `imem.v` has `USE_SRAM` (set to 1 in `project.v`; 0 keeps the flop build unchanged).
     - The step 4b write registers are removed in the SRAM build, as planned. A `STORE` writes in its execute cycle, using the port's single address in the cycle whose fetch is thrown away anyway; the refetch in the second cycle reads the new word from the array, so no same-port forward is needed. The loader only writes through a halted core's port.
     - Cross-port: same-address writes, port 0 wins (port 1's `WEN` is blocked); a read of the address the other port writes in the same cycle is forwarded (match registered at the edge, muxed at the macro output, held while `ren` = 0). **The other core sees a `STORE` one cycle earlier** than in the flop build; nothing relies on that same-cycle race.
     - Simulation: the IHP behavioural model is copied into `test/sram_model/` (Apache-2.0) and built with `-DFUNCTIONAL`; the GL test uses the PDK copy. `imem.v` zeroes the model and preloads `program.hex` in simulation only, like `instruction_memory.v`.
     - Tests: 25/25 cocotb and all benches pass on both builds, with identical simulated times. `tb_imem2p` runs both builds (`IVFLAGS=-DIMEM_SRAM`) and adds SRAM-only cases (same-cycle cross-port forward and hold, no forward for another address, own write keeps the output, port 1 blocked on a clash); 9 of 9 mutations caught after adding them.
   - **Flow config (written 2026-12-05, first GDS run pending):** CMOS5L user blocks have a Metal4-only power grid, the same layer as the macro's power pins, so the tile's stripes must land on the macro's power columns. Known-good pattern on CMOS5L: `215philadphia/tickertape-sram-smoke` (successful GDS runs with a 1P 256x32 macro), from `WilliamZhang20/protocol-emulator`: `MACROS` with `pdk_dir::` paths, `PDN_MACRO_CONNECTIONS` (`VDD!` and `VDDARRAY!` to VPWR, `VSS!` to VGND), a Metal4-only `pdn_cfg.tcl`, and a LibreLane plugin step `Project.ExtendPowerStripes` (`librelane_plugin_sram_pdn.py` + `odb_sram_stripes.py` at the repo root) that redraws the stripes onto the macro columns; Magic DRC off (KLayout DRC in precheck), `MAGIC_EXT_ABSTRACT_CELLS`, `MAGIC_MACRO_STD_CELL_SOURCE` = PDK. Use per-corner lib keys (`*_typ_1p20V_25C` etc.): `nom_*`/`min_*`/`max_*` loads the typical lib for every corner. Their stripe script is written for 1P macros (guesses the columns from the Metal4 obstructions, 5.62 µm pitch); **our 2P macro declares every power column as a pin** (24 VDD, 24 VSS, 16 VDDARRAY, VDD/VSS 8.84 µm apart), so the script needs adapting, which should make it simpler.
     - As built: `src/config.json` (`MACROS` at (600.0, 37.8), `MX`, signal pins up; per-corner libs; `PDN_MACRO_CONNECTIONS`; Magic DRC off, KLayout DRC on), `src/pdn_cfg.tcl` and `librelane_plugin_sram_pdn.py` copied unchanged, `src/RM_IHPSG13_2P_256x16_c2_bm_bist.v` black-box stub (in `info.yaml`), and `odb_sram_stripes.py` adapted: columns from the declared PINs only, region break 20 µm, pair gap 10 µm, and step 1b (keep every declared column) off, because with 48 declared columns it would put ~180 µm of full-height Metal4 over the macro.
     - Checked offline with a mock of the OpenROAD database and the real LEF: the 8 + 8 tile stripes crossing the macro land on 8 VPWR and 8 VGND columns of the right polarity (array L 3 pairs, band 2, array R 3), all full height with pins. Not checked locally: the flattened instance name (`u_instr_mem.gen_sram.u_sram`; yosys does not fit in this machine's memory), LVS, DRC, timing. The first GDS run checks these.
     - **GDS runs (2026-12-05):** run 47460317134 failed at config load (a `//lib` comment key inside `MACROS`; LibreLane rejects unknown keys there; moved out). Run 47460625043 on `eb2e806` passed GDS, precheck, gate-level test (25/25 on the netlist) and viewer: 0 routing DRC, 0 KLayout DRC, 0 antenna, 0 hold violations, 5,835 standard cells, 7.1 % standard-cell utilisation (11.5 % with the macro), 3.2 mW. The stripe step placed 10 VPWR + 10 VGND stripes on macro columns (3 / 3 / 4 pairs per region). **Setup at the slow corner: -0.020 ns** (4 paths), all from the SRAM's port B output (5.26 ns after 0.94 ns of clock delay buffers) through core 1's decode and `STORE` address, the port-0-wins compare (`we1_ok`) and `rd1`, into the forward flops' enable. Fix: `rd1`, `addr1` and the forward match use the raw `we1`; only the macro's `B_WEN` keeps the compare (in a clash cycle port 1 is writing, so its read is not needed). Removes about 1.2 ns from those paths; the next worst path had +0.37 ns. `tb_imem2p` gained port-1 own-write and other-address cases; all SRAM-path mutations caught.
     - **Second fix: 3-cycle `STORE` with registered writes on the SRAM too (user approved 2026-12-05, aiming for +1.0 ns, floor +0.65 ns).** The same report's next paths (+0.37 to +0.72 ns) end at `pc_f`: SRAM out -> register read -> `JMPB` comparator -> PC, with about 2 ns of hold-delay cells on it. Cause: the macro's input hold times (address up to 1.38 ns, data 0.98 ns at the slow corner; 0.64/0.39 ns fast) on paths straight from the register file into the macro, so the flow padded the register-file outputs that the jump compare shares. Fix: the step 4b write registers return in the SRAM build, and the macro's write address/data/enable, the clash check, `rd0`/`rd1` and the forward logic all come from those flops. A port's write cycle replaces its fetch, so `STORE` is execute, write (`store_wait` bubble in `program_counter.v`), refetch: always 3 cycles, in both builds, and both builds now see writes at the same time from either port. `test_store_cost` expects 3; `tb_imem2p` SRAM cases rewritten for registered writes (a port cannot read in its own write cycle on the SRAM; the core never needs to); all 11 SRAM-path mutations and removing `store_wait` are caught. This replaces the "remove the 4b registers" plan above: the port conflict that motivated it is solved by the extra cycle instead.
     - **Results:** `16b4776` (raw `we1` only): all green including precheck, slow-corner setup **+0.093 ns**. `d434a08` (3-cycle `STORE`): GDS passes, **+0.54 ns** (hold +0.106 ns; 567 flops, 11.9 %, 3.5 mW). Worst paths now SRAM out -> next-PC logic -> `pc_f`, each with one 0.63 ns hold cell at `pc_f`'s D input. The hold report shows why: `pc_f`'s own short hold-my-value path (`pc_f` -> 2 gates -> `pc_f`) has about +0.03 ns of real hold slack at the fast corner, below the flow's 0.1 ns hold margin, so the flow padded it, over-padding by 0.27 ns.
     - **Third fix (config only, option 1-3 approved by the user):** `PL_RESIZER_HOLD_SLACK_MARGIN` 0.1 -> 0.0 and `GRT_RESIZER_HOLD_SLACK_MARGIN` 0.05 -> 0.0, so the flow pads only real hold violations; sign-off still fails the run if any remain. Expected about +1.1 ns setup.
     - **Result, `63d0912` (run 47472604935): slow-corner setup +1.139 ns** (typ +7.04, fast +10.48), 0 setup and 0 hold violations; hold worst +0.006 ns at the fast corner, which already includes the 0.25 ns clock uncertainty (slow +0.374, typ +0.140). LVS, routing DRC, KLayout DRC and antenna all clean; gate-level test passes; 567 flops, 11.6 % utilisation, 3.4 mW, 1 slew warning. The user's +1.0 ns target is met. Optional later: a small hold margin (0.03-0.05 ns) to trade a little setup for hold cushion; user's call.
10. **Instruction register, fetch address straight into the SRAM (Claude, 2026-12-05; the user asked for it to make room for a 512-word macro).**
   - **Why:** the worst path started at the SRAM output (5.2 ns slow corner) and ran through decode, the jump compare and the next-PC logic. The 2-port 512x16 macro (402.61 x 219.77 µm, in the same PDK library) has 6.25-6.50 ns clock-to-output, which would leave about -0.15 ns. Now the SRAM output only has to reach the instruction register.
   - **Considered and not used:** jumps in a separate decode stage with forwarding from the ALU (the user's first idea). It works, but needs a forward path and costs nothing less; with the address unregistered, jumps can stay in execute, so there is no hazard at all.
   - **How it works** (`program_counter.v`): `fa` is the address the memory output shows, `dv` says it is on the program's path. Normal cycle: instruction register <= memory output, `pc_e <= fa`, read `fa + 1`. A jump class instruction or `STORE` in execute reads its continuation (target, `ret0` or `pc_e + 1`) in the same cycle and drops the prefetched word, so jumps still cost 2 cycles. `STORE`: reads `pc_e + 1`, waits through its write cycle, loads the instruction register a cycle later: still 3 cycles. Restart and resume read their address in the HALT-fall cycle, so the start-up timing is unchanged.
   - **`imem` held output follows the memory:** when a write (either port, port 0 first) lands on the address a port's output is holding, the output takes the new word. A `STORE` reads its next word before its own write lands, so without this a `STORE` into the next word ran the old one (`test_store_cost` catches it). It also means a stalled core's prefetched word is never stale.
   - **`project.v`:** `halt_imem_q` (the read-address mux select) now hands the port back in the HALT-fall cycle on the first start too (`halt_fall_s1`); before, the core did not read in that cycle.
   - **Critical path now:** instruction register -> decode -> register read -> jump compare -> address mux -> SRAM address (setup under 1 ns). It no longer includes the SRAM's clock-to-output. Not yet checked by a GDS run. Watch for hold padding on the SRAM address inputs (hold up to 1.38 ns) landing on this path, as happened in step 9.
   - **Cost:** 16 instruction-register flops plus 1 per core, 2 x 8 held-address flops in `imem`.
   - **Tests:** 25/25 cocotb on both builds (SRAM and flops), all Verilog benches, simulated times identical to before. Removing the own-port held-output update is caught by `test_store_cost`.
   - **Variant B, branch `dual-core-dec2` (Claude, 2026-12-05, user asked for both options to compare in GDS):** decode moves into stage 2. A second decoder instance runs on the memory output, and its 23 control flags (write enable, source select, ALU op, jump/call/ret/store flags, `is_*`) are registered with the instruction register, zeroed in a bubble. The bit-slice fields (register numbers, immediates, targets) still come from the instruction register. Execute then starts from flops for every control signal; stage 2 is SRAM output -> decoder -> flags (about 8 ns with the 512-word macro). Registers are still read only in execute, so still no hazards and the same cycle costs. Cost: 23 more flops per core. Tests: 25/25 on both builds, all benches; freezing the flag register fails 16 tests. Main branch `dual-core` (variant A) keeps decode in execute. **Update (with the two-step forwarding fix):** the field outputs now come straight from the instruction register, not through the bubble gate (the gated flags already make a bubble a NOP, and every field use is guarded by a flag), so `halt_pin` no longer reaches the register-file read addresses; 25/25 on both builds, all benches.
   - **GDS, variant A (`310fcb1`, run 47522249854):** passes GDS and gate-level test; slow-corner setup **+1.906 ns** (typ +7.40, fast +10.56), hold worst +0.005 ns (fast), 0 violations, 617 flops, 12.1 %, 4.4 mW. SRAM output -> instruction register has +8.57 ns (room for the 512-word macro's extra 1.3 ns); paths into the SRAM +3.26 ns. **All top paths: `halt_pin` -> halt gating -> `WAIT` register read -> stall -> `rd1` -> load enable of `imem`'s `fwd1_data`**, carrying 1.2-1.9 ns of hold cells at `fwd1_data`'s D pin, put there for the short `wdata0_q` -> `fwd1_data` path. Hold under 0.05 ns at the fast corner: 149 endpoints, mostly with 4.8-11 ns setup slack (serial, `DELAY`, return stack, pins); the overlap with slow setup is `fwd0_data`, `fwd0_q`/`fwd1_q` and the SRAM inputs (+3.2-3.9 ns).
   - **Fix (Claude, 2026-12-05, user approved, with density 60 and hold margins 0.05):** forwarding in two steps. At the landing edge only 3 flags per port (`fwd_q`, `fsrc_q` which port, `fnew_q`) take the read decision; the output then shows `lw0`/`lw1` (copies of the write data that landed, loaded every cycle), and `fwd_data` copies it at the next edge with a flop (`fnew_q`) as enable. The 16-bit data flops no longer see `rd0`/`rd1`, so hold padding on them stays off the long path. Cost: 32 + 4 flops. `tb_imem2p` gained held-output cases (own write, other port, unrelated writes, held over cycles); 8 of 8 mutations of the new logic caught.
   - **GDS with the fix (density 60, hold margins 0.05), 2026-12-05:** variant A (`046a23e`, run 47526635319): slow-corner setup **+3.50 ns** (typ +8.32, fast +11.10), hold worst +0.066 ns, 653 flops, 12.5 %, 4.0 mW; worst paths `halt_pin` -> stall -> forward flags / SRAM inputs. Variant B (`9e09476`, run 47526825767): **+5.25 ns** (typ +9.37, fast +11.83), hold worst +0.045 ns, 685 flops, 12.7 %, 4.6 mW; worst paths start at the registered decode flags, not `halt_pin`. Both: 0 violations, 0 routing DRC, gate-level test passes; the forward-data flops are off the worst paths. Without the fix (same old config): A +1.906, B +2.846. **The user chose B; merged into `dual-core`.**
   - **512 words is not just a macro swap:** jump and `CALL` targets and `STORE` addresses are 8 bits in the ISA. Options: give each core its own 256-word half (address bit 8 = core number, or set by the loader), or widen addresses in the ISA.
11. **512 words with paging (Claude's draft 2026-12-05, all points approved by the user the same day; the user chose one 512x16 macro over two 256x16).**
   - **Macro:** `RM_IHPSG13_2P_512x16_c2_bm_bist` (402.61 x 219.77 µm, clock to output 6.25-6.50 ns slow corner; same library and pin style as the 256x16). One macro instead of two 256x16: about 88,000 µm² against 115,000 µm², and one power-stripe setup. The memory output only goes to the instruction register since step 10, which had about 8.5 ns to spare (variant A report), so the extra 1.3 ns fits. Two 2-port macros would only help with more than 2 ports, which nothing needs.
   - **Addresses stay 8 bits in the ISA.** Each core gets page bits; the memory address is `{page, 8-bit address}`.
   - **Code page** (per core, `cpage`): the fetch address is `{cpage, pc}`. Sequential fetch wraps 255 -> 0 inside the page (as now). A jump class instruction stays in its page unless a page change is pending.
   - **Pending page** (`cpage_next`): set by `PAGE`; the next **taken** `JMP`, `CALL`, `JMPA` or `JMPB` copies it into `cpage` and lands on `{cpage_next, target}`. A not-taken conditional jump leaves `cpage` alone. Same idea as PIC's PCLATH: the page cannot change the moment `PAGE` runs, or the very next fetch would come from the other half.
   - **Return stack:** each entry gets the page bit, so `RET` returns to the caller's page, and `cpage_next` is set to it too (so a later jump stays there).
   - **Data page** (`dpage`, per core): `STORE` writes `{dpage, Raddr}`, so a core can write into the other half without jumping there.
   - **New instruction `PAGE`**, proposed opcode `01011` (free): `[10]` = which page (0 = code, i.e. `cpage_next`; 1 = data, `dpage`), `[0]` = page value (`[2:0]` reserved for up to 2048 words). 1 cycle, never stalls. Assembler: `PAGE CODE, 1` / `PAGE DATA, 0`.
   - **Start-up and restart:** core 0: `cpage = cpage_next = dpage = 0`, starts at 0. Core 1: all three = 1, **starts at address 0 of page 1 (= 256)** instead of 128. So by default each core has a full 256 words of its own, and existing programs only move from `.org 0x80` to `.org 0` in page 1. Either core can still reach the other half on purpose.
   - **Loader:** the address byte stays 8 bits; the page is **latched from `ui[0]` when LOAD rises** (like CONFIG from `ui[4]`). `ui[0]` is free at that moment in both modes (in nibble mode it only carries data on STROBE edges). Alternative: a config register, but config writes are all-core-mode only, so a one-core reload could not pick the page.
   - **Debug:** the PC view stays 8 bits; status page 1 bit 5 = `cpage`, bit 4 = `dpage`.
   - **Step 8 memory controller:** the write-protect ranges would need 9-bit bounds. Simpler alternative for review: a per-core **page write mask** (2 bits per core: which pages its `STORE` may write), host-set; a `STORE` outside it is dropped and sets the fault bit as planned. Ranges finer than a page could come later.
   - **Cost:** per core 3 page flops + 4 return-stack bits, a 1-bit loader latch, the 9th address bit through `imem` (forward compares and held addresses get one more bit), new sim model files from the PDK, and the macro's flow config (position, stripes: `odb_sram_stripes.py` needs checking against the new LEF's power columns).
   - **Tests to add:** `PAGE` then `JMP` lands in the other page, not-taken `JMPA` keeps the page, `CALL` across pages and `RET` back, `STORE` with `dpage` into the other half, each core starting in its own page, loading and reading back page 1 in both loader modes, wrap 255 -> 0 inside page 1.
   - **Approved:** the `PAGE` encoding, the `ui[0]` loader page bit, core 1 starting at 256, and the per-core page write mask for step 8 (instead of 9-bit ranges).
   - **As built (Claude, 2026-12-05, user asked Claude to build it):**
     - `imem.v` SRAM build uses `RM_IHPSG13_2P_512x16_c2_bm_bist` (`ADDR_W` 9: the write registers, forward compares and held addresses gain a bit); flop build follows `ADDR_W`. `project.v`: `ADDR_W` 8 (ISA) and `MEM_AW` 9 (memory). New black-box stub and PDK sim model; `config.json` macro name and paths (same location and orientation); `odb_sram_stripes.py` `region_break` 20 -> 15 µm because the 512x16 region gaps are 20.9/22.5 µm (same 64 declared power columns at the same x pitch).
     - `program_counter.v`: `fpg` (page of `fa`), `page_e` (page of `pc_e`), `npg` (pending); `fetch_page` output; 9-bit return-stack entries; RET sets `npg`. Resume reads `{fpg, ...}`: whenever `valid_e`, `fpg == page_e` (they load together, and the jumps that change `fpg` clear `valid_e`); two mutations that relied on the difference were equivalent, so the RTL uses `fpg` directly.
     - Decoder: `PAGE` (`01011`), flag `is_page` in `ctl_q` (27 bits), fields `page_data` `[10]`, `page_val` `[0]`. Core: `dpage` register (restart -> start page), `STORE` address `{dpage, Raddr}`.
     - Loader page `ld_page` latched from `ui[0]` at the LOAD rise. Core i starts at address 0 of page i. Status page 1 bit 5 = code page of the PC shown, bit 4 = data page.
     - **Host rule found while testing:** the status view (`ui[5:4]` = 11) leaves `ui[5]` (LOAD while halted) high, so a following LOAD never rises and the page/CONFIG are not latched. The test helper `set_load` now drops `ui[5]` first; `info.md` says so.
     - Tests: core 1 programs moved from `.org 0x80` to page 1 (the UART bridge split into `uart_full_duplex_rx.asm`/`_tx.asm`); new `test_paging` and `test_paging_resume`. 31/31 cocotb on both builds, all benches. Mutations: 13 of 15 caught, 2 equivalent (removed from the RTL as above).
     - **GDS (`7621ca6`, run 47544759397):** GDS, gate-level test and viewer pass; slow-corner setup **+5.19 ns** (typ +9.34), hold +0.069 ns, 0 violations, 0 routing DRC, 0 KLayout DRC, LVS clean, 7,303 cells, 16.1 % (the bigger macro), 5.0 mW. The stripe step put 8 VPWR + 8 VGND stripes on the macro's columns (3 / 2 / 3 pairs). Worst paths unchanged in kind (instruction register field -> stall -> `imem` forward flags).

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
  - 2026-12-07, Claude (user asked to update the docs once the review session's spec change arrived): updated the v3 docs for decisions 15-18 (16-bit registers, `LDI` 16, 11-bit ALU immediates, shifts 0-15, byte `SWAP`, `BREVB`, `RATE Rn`, `LOAD.W`/`STORE.W`, 1-16-bit serial, 16-bit mailbox messages, `PEEK` with 32 register bytes, `CSTORE` with two registers and side-set, the reserved helpers `SERMODE`/`CRC`/`CRCRD` and config ranges, the USB-receive and 10BASE-T stretch goals, the per-step verification gate and coverage report, the deferred order, and the rule that v3 docs stay off `main` until the RTL matches) in `docs/isa.md`, `README.md`, `docs/info.md`, `docs/demo.md`, `info.yaml` and `docs/writeup-draft.md`.
  - 2026-12-07, Claude (user asked to rewrite all docs to follow the v3 spec): on a new `v3` branch (the user chose a branch so `dual-core` keeps the v2 docs as the fallback), rewrote `README.md`, `docs/isa.md`, `docs/info.md`, `docs/demo.md` and the `info.yaml` description and pinout for v3, and updated `docs/writeup-draft.md` (architecture, design decisions, limits, physical design). Each says v3 is the target design and not built yet (the user's choice). Marked `docs/how-it-works-6b.md` as v2 only. RTL, tests and examples unchanged.
  - 2026-12-07, Claude (user asked for the v3 spec after a judge-style review of the project against the competition rules): wrote the "v3: 32-bit ISA, host port, separate data memory" spec draft from the user's decisions (32-bit ISA, immediate branches, ALU immediates, side-set, no debug mode on the pins, 512 words per core with a host port, a separate 1024-word data memory) and Claude's proposals (SPI target host port with commands, pin groups, shared byte-wide data memory with host cycle stealing, host FIFOs, the encoding, the build order and the list of decisions still open). Nothing built.
  - 2026-12-07, Claude (the FlexPIO session passed on the user's decisions from its review of the draft): rewrote the v3 spec with them (base and deferred split with reserved encodings and hooks, one `2P_512x32` per core, `CSTORE`, 16 registers, word-level data-memory conflicts with byte merging, SDO after the rising SCK edge, the side-set owner check, an early `LOAD` timing run, the step 0 cell count, the challenge facts), and proposed the open details: `CSTORE` from a register quad, data-memory write buffers for read-during-write, the config register map, the command-byte status, and the pin-owner options when a core halts. Nothing built.
  - 2026-12-07, Claude (user's answers to Claude's re-judging of the v3 spec): updated the spec for 16-bit registers and their knock-ons (`LDI` 16, 11-bit ALU immediates, `RATE Rn`, word `LOAD`/`STORE`, 1-16-bit serial transfers, `CSTORE` from two registers with side-set back), the helper hooks (`SERMODE`, `CRC`/`CRCRD`, config ranges), the USB-receive and 10BASE-T stretch-goal plan, the per-step verification gate and coverage report, and the accepted review suggestions. Told both PIO core design sessions before and after. Nothing built.
  - 2026-12-07, Claude (the FlexPIO session passed on the user's second round of answers): wrote them into the v3 spec (write buffers with a required formal proof, `WRITE_CFG`/`READ_CFG` in the base, the config map, the command-byte status, `CSTORE` from four free registers with no side-set and a 1-bit core field, the FREE pin owner state with `PINOWN` claim/free and its write-back, all pins free after reset). Proposed: the `CSTORE` and `PINOWN` bit positions, the owner config registers, core 0 winning a same-cycle claim, and the mode and serial-unit fault rules. Nothing built.
  - 2026-12-06, Claude (user asked Claude to do items 3-12 of the second "what else" list): wrote the `WAIT` timeout (`stall_unit.v`, decoder, `pio_core.v`, `serial_unit.v` exposing N - 1) and `LOAD Ra+` RTL, their assembler syntax and tests (4 of 4 RTL mutations caught); the core formal check (`formal/core_fv.sv`, register-file and serial-unit stubs, formal-only outputs in `pio_core.v`; 5 of 7 mutations caught, the other 2 explained) and the formal CI workflow; `test_onewire_no_device` and the no-device stop in `onewire_rom.asm`; `ds18b20_temp.asm` with a DS18B20 model test; `uart_upper_tx.asm` with its test; `selftest.asm`, `check_all`, `tour`, `results` and the DS18B20 helpers in `flexpio_host.py`; updated the write-up draft's facts for v2 (the user's sections left for the user), README, `info.md`, `isa.md`, `demo.md`.
  - 2026-12-06, Claude (user asked Claude to build items 1-9 of the "what else" list): wrote the `LOAD` instruction (decoder, `pio_core.v` load pipeline, `program_counter.v` load cycle) and the unary ALU ops `SHR`/`ROR`/`SWAP` under the `NOT` opcode, the assembler support (`LOAD`, the unary ops, `.word`), `test_load_shift` and `test_load_halt` (halt in every cycle of a load; 3 of 3 mutations caught after the sweep was fixed to halt directly); widened `test_random_programs` to both cores at once with `LOAD`, `STORE`, unary ops and `OUT_P` (pins compared too; 2 of 3 mutations caught, the survivor, the load page taken from the code page, is caught by `test_load_shift`); `test_host_script` (the real `flexpio_host.py` against the simulation through a fake board; 3 of 3 host-script mutations caught); `ws2812.asm`, `onewire_rom.asm`, `nec_ir.asm` with their tests (the NEC test found a real bug in the first draft of the program: it checked for a repeat code too early); the formal checks in `formal/` (mailbox proof, memory bounded check with an SRAM model; 3 of 3 mutations caught in each) and formal-only debug outputs in `mailbox.v`; README, `info.md`, `isa.md`.

## Low-speed USB transmit (stretch goal, built 2026-12-05)

- **What:** a full low-speed (1.5 Mbit/s) USB packet on D+ (pin 0) and D- (pin 1): SYNC, PID `DATA0`, payload `FC FF 48`, CRC16, EOP. Firmware only, on both cores; no RTL change.
- **Split:** core 1 (`usb_ls_packet.asm`) computes the CRC16 first, then queues every byte (SYNC as the byte `0x80`) through the mailbox. Core 0 (`usb_ls_tx.asm`) is a generic line coder: NRZI, bit stuffing, EOP. The packet ends when, at a byte boundary, `MBOX IN` shows nothing more from core 1. Because core 1 queues everything before core 0 reaches the first boundary, and the queue refills 1 cycle after each `RECV`, the end test cannot fire early.
- **Cycle budget:** 40 clocks per bit. Every path between two `OUT_P` is exactly 40 cycles (normal bit, stuffed bit, next byte, EOP), balanced with `DELAY` since jumps always cost 2 cycles. EOP: SE0 for 80 cycles, J for 40, then release.
- **Tricks forced by the ISA:** no shift-right, so the bit under test is picked by a mask that doubles (`ADD`) and reaches 0 after bit 7 (the byte-done test); the ones counter is a register that doubles on each 1, so "six 1s" is `JMPA BIT1 6`; the CRC runs non-reflected (polynomial 0x8005, shifting left) over the bits in send order, and each inverted CRC byte is bit-reversed so it goes out from bit 15 down, which equals the usual reflected CRC-16/USB sent little-endian.
- **Test (`test_usb_ls_tx`):** decodes the pins independently: every line change on the 40-cycle grid from the first K, NRZI, stuffed bits must be 0 (exactly 2 in this packet: one at the end of `FC`, one inside `FF`), EOP = SE0, SE0, J, then release, and the bytes equal SYNC, PID, payload and `crc16_usb(payload)` (the reference is itself checked against the standard check value 0xB4C8). Mutations caught: bit period off by one in the normal and next-byte paths, no stuffing, a short EOP, a wrong polynomial, the CRC not inverted.
- **Limits:** transmit only; the payload is fixed by the program (it could come from the host through a third core or a mailbox protocol). A real bus also needs a device pull-up on D- (1.5 kΩ) and a 3.3 V connection; not tried on hardware.

## Verification and protocol additions (2026-12-05)

- **Constrained-random programs (`test_random_programs`):** each program loads every register with a random value, then runs a weighted random mix of `LDI`, `MOV`, all ALU ops, `DELAY` 1-6, forward `JMPA`/`JMPB` (random register, condition and bit; the skipped block is random ALU ops, so taken and not-taken both matter), `JMP` and `CALL`s to random subroutines. A Python model computes the registers and the exact cycle count between two `OUT_I` edges; the test compares all 7 registers through the debug view. Default 12 programs (about 1,000 words), `RAND_SEED`/`RAND_PROGS` to change; a failure prints the program. Caught: `<` as `<=`, `>=` as `>`, `SUB` operands swapped, `OR` as `XOR`. Not covered at first: pins, stalls, `STORE`, pages, the second core; widened on 2026-12-06 (see below).
- **SPI modes 0-3 (`spi_modes.asm`):** bit-banged clock, so polarity and phase are free. The slave model samples only on the mode's sampling edge and shifts on the other, checks SCK idles at CPOL at both CS edges and MOSI is stable 2 cycles before each sampling edge. One mutation survives and is equivalent: in CPHA 1, setting MOSI before the leading edge instead of after it still meets the trailing-edge sample.
- **PS/2 receive (`ps2_rx.asm`):** `WAIT` on CLK does all timing, so any device clock works; the bit is set without a branch (`SUB R7, R0, bit` gives 0x00/0xFF, then `AND` with the mask). Results go to memory with `STORE` (the core cannot read memory, but the host can), which makes `STORE` a data log.
- **SWD (`swd_read.asm`):** line reset, request 0xA5 (read DPIDR), turnarounds both ways, ACK, 32 data bits, parity. The target model fails the test if the chip drives SWDIO at any time during the target phase.
- **USB packets from the host (`usb_packet.py`):** the payload must be immediates (no load from memory), so the host generates core 1's program and reloads core 1 alone (nibble loader) while core 0, the line coder, waits in `RECV`. The test checks the generator reproduces `usb_ls_packet.asm` word for word, and sends a zero-length DATA1 (CRC 0000), eight 0xFF bytes (12 stuffed bits) and a random payload.

## LOAD, shifts, formal checks and more examples (2026-12-06)

- **`LOAD Rd, Ra, L|H` (opcode `00010`):** reads byte L or H of word `[Ra]` of the data page (the page `STORE` writes). Three cycles, like `STORE`: in its execute cycle the core's read port reads the data word instead of the next instruction; in the second cycle the word is on the memory output and the chosen byte goes into a flop (`ld_q`, so the slow SRAM output only reaches one 8-bit flop through a 2:1 mux) while the port reads `pc_e + 1`; in the third cycle `ld_q` is written to `Rd` (the register file's write port is free: no instruction executes in that bubble) and the instruction register loads `pc_e + 1`. The two finishing steps run even if HALT rises meanwhile, because the data was read before the halt; a HALT before the `LOAD` executes leaves it to run after resume. Reads are never write-protected. The other core's write to the same word in the same cycle is forwarded as for fetches.
- **Unary ALU ops:** `NOT` used none of `[4:0]`, so `[1:0]` now selects `NOT` (00), `SHR` (01), `ROR` (10), `SWAP` (11). Old `NOT` encodings are unchanged.
- **Why now:** without a load, data had to be code (immediates), so a USB payload or a colour table meant generating a program; without a shift right, every bit walk needed a doubling mask. Both cost little area (one 8-bit flop, a 2:1 byte mux, an address mux in front of the fetch address, three ALU cases). Needs a new GDS run to confirm timing; the risk is the fetch-address mux, which is already behind a flop on the data side.
- **ISA sheet:** the opcode table in the "FlexPIO ISA" sheet does not have `LOAD` or the unary sub-ops yet; `flexpio_isa.vh` and `docs/isa.md` do.
- **Examples:** `ws2812.asm` (800 kHz, 75 cycles per bit on every path, colours from a `.word` table via `LOAD`), `onewire_rom.asm` (reset, presence, Read ROM, ROM stored from `0xF0`), `nec_ir.asm` (leader check, repeat codes and noise ignored, address/command checks, result at `0xF0`). The 1-Wire and NEC programs take their delay loop length from an `.equ`, so the tests assemble them for a slower clock (12 MHz and 0.5 MHz) to keep simulation short; the program logic is the same.
- **Formal (`formal/`, SymbiYosys):** the mailbox is proved for all reachable states by k-induction against a reference FIFO (`mailbox.v` gets formal-only outputs of each queue's state under `ifdef FORMAL`, because Yosys cannot read signals inside the design from the harness; they do not exist in synthesis or simulation). The memory wrapper `imem.v` gets a 12-cycle bounded check in both builds against a one-word reference model, with an SRAM model that returns any value when one port reads a word the other writes at the same edge, so the forwarding must cover it. Run with `formal/run.sh`.
- **Not done:** the random test does not use `PAGE DATA` (`test_load_shift` covers loading from the other page); 1-Wire has no "no device" test; the host script is still untested on a real board.

## Timeouts, auto-increment, core formal check, bring-up (2026-12-06, second round)

- **`WAIT Rp, Rm, Rt` (bit `[1]`):** gives up after `Rt` periods of N clocks, N being the core's `RATE` (the serial unit already holds N - 1, so the prescaler compares against it: one 16-bit counter, one 8-bit count, no new config). `Rt` is written back with the periods left: 0 only after a timeout without a match, at least 1 after a match (a match in the cycle the count runs out reports 1). `Rt` = 0 at the start tests the pins once. A timed-out WAIT takes exactly `Rt` * N + 1 cycles. Halt freezes the count, restart clears it. Why the RATE clock: timeouts are naturally "a few bit times" (UART, 1-Wire) and N up to 65536 reaches 278 ms at 60 MHz, enough for NEC IR and DS18B20; the cost is that a program using a timeout and the serial unit shares one N. The register write in the WAIT's last cycle goes through the "I/O" write source, and `wr_en_exec` now also requires `!stall`, so a stalled WAIT never writes.
- **`LOAD Rd, Ra+, L|H` (bit `[1]`):** writes `Ra + 1` to `Ra` in the LOAD's execute cycle, when the register file's write port is otherwise idle (the byte reaches `Rd` 2 cycles later through `ld_s3`). The decoder's `wr_addr` becomes `Ra` for LOAD, so `pio_core` takes `Rd` for the load from `instr_q[10:8]`. `Rd` = `Ra`: the loaded byte wins (it is written last). Resume after a halt never re-executes the LOAD (the PC has moved past it), so the increment happens once; `test_load_halt` checks it in every cycle.
- **Neither is used by the existing examples yet**, whose timing comments were derived without them. Good candidates: the 1-Wire presence wait and the NEC leader with `WAIT` timeouts instead of polling loops, and `ws2812.asm` with `LOAD Ra+`.
- **Formal check of the core (`formal/core.sby`):** the harness drives any instruction stream, pins, mailbox replies and HALT, and keeps its own PC, pending code page and 4-entry return stack. For every instruction that finishes, it must be the one the model expects, its word must come from that address (tracked through the core's read requests, invalidated while the loader has the port), and the next instruction must start after exactly 0, 1 (jump-type) or 2 (`STORE`, `LOAD`) bubbles if HALT stays low; no side effect while halted or outside the finishing cycle. The register file and serial unit are stubs with free outputs (over-approximations, so a pass holds for the real ones). z3 stalled past depth 11; ABC `bmc3` reaches depth 20 in 2.5 minutes. Mutations: resume address, LOAD's refetch, RET's page, execute while halted, sequential fetch all caught; two survivors are equivalent (`pin_update`'s own `!halt`, already implied by the gated flags) or out of scope (loading the instruction register in a STORE's write cycle reads the same word unless the STORE overwrote it, which the memory checks and `test_store` cover). Locally ABC's counterexample replay fails (tool version mismatch, as with `pdr`), but the failure itself is reported; CI uses the OSS CAD Suite.
- **CI:** `.github/workflows/formal.yaml` runs `formal/run.sh` with the OSS CAD Suite on pushes that touch `src/` or `formal/`.
- **Gate level:** the TT `gl_test` job already runs every cocotb test on the netlist (46 of 46 passed on `934e5be`), not just one.
- **Hold margin:** left at 0.05 / 0.05 ns; the +0.03 ns fast-corner path is the `pc_f` path that the step 9-10 notes explain, where more margin costs setup slack.
- **1-Wire:** `onewire_rom.asm` stops after the presence check when nobody answers (`test_onewire_no_device`); `ds18b20_temp.asm` does Skip ROM, Convert T, polls with read slots until the device answers 1, then reads the 9-byte scratchpad, and repeats. `flexpio_host.py` checks the CRC8 and converts to °C.
- **UART:** `uart_upper_tx.asm` replaces the bridge's transmitter: TX on pin 0 (the `uart_echo` wiring), a-z turned into A-Z. Its stop bit is 6-7 cycles long (the case test), which a receiver accepts.
- **Bring-up:** `selftest.asm` (built into `flexpio_host.py` as `SELFTEST`) computes known values in R1-R7 and drives no pins; `check_all()` loads every example with readback, then runs the self-test on both cores. `tour()` walks through every demo. `results()` reads stored results with a one-core halt, which does not drive `uio` (an all-core halt drives `uio` with loader bytes, which could fight a device holding a line low).

## v3: 32-bit ISA, host port, separate data memory (spec, 2026-12-07)

First draft written by Claude on 2026-12-07 from a judge-style review of v2 against the challenge rules. Updated the same day with the user's decisions from a review in the FlexPIO session. All items were confirmed by the user on 2026-12-07. **As built (2026-12-12):** this section is the original spec and is kept as history; the hardware differs in places (2 KB data memory with 512-byte write-protect quarters, read-during-write moved to the writing port instead of write buffers, CRC configured per core by `CRCCFG` instead of config 0x10-0x17, Manchester receive by mid-bit sampling plus `RESYNC`, the serial FIFO flag not built). The as-built references are `docs/isa.md` and `docs/info.md`.

**Why v3.** In v2:
- programs could only use 8 of the 24 pins;
- the host could not move data in or out without halting a core or reloading a program (USB needed a generated program per payload);
- 16-bit words had no room for an immediate branch target;
- placement utilisation was about 16 %, while the rules favour designs that use the 8x4 area.

### Decisions (user, 2026-12-07)
1. **Base first, the rest deferred but encoded now.** v3 is split into a must-have base and deferred features. Every deferred feature gets its opcode, its fields and its hook points in the RTL now, so adding it later only fills it in and nothing is re-encoded. The tables below mark each item **Base** or **Deferred**. The 4-week plan is considered realistic (v2's core was built in about 3-4 days).
2. **SRAM macros are allowed.** The challenge FAQ says IHP SRAM macros may be used, more than one, limited only by area and precheck.
3. **Data memory byte writes:** collision detection and forwarding compare word addresses; two cores writing different bytes of one word in the same cycle are merged into one write; the same byte, core 0 wins (details under Memory).
4. **Host port SDO changes after the rising SCK edge** (details under Host port).
5. **Instruction memory: one `RM_IHPSG13_2P_512x32_c2_bm_bist` per core**, with `CSTORE` so cores can write code for each other and protocols can be hot-swapped. Rejected: one shared `2P_1024x32`; one `1P_512x32` per core.
6. **16 registers per core, R0 reads 0.** Widened to 16 bits by decision 15.
7. **Side-set on a pin the core does not own** is skipped and sets the sticky pin-fault flag.
8. **`LOAD` is expected to take 2 cycles.** It is measured in an early GDS run, before the core is built out.
9. **`OUT_I` with a value per pin** is a v3 highlight for the write-up (the 16-bit ISA had no room for it).
10. **Step 0 includes a cell-count check** of the new logic against the space the floorplan leaves.
11. **Second round (2026-12-07):**
    - the data-memory write buffers for read-during-write, with a formal proof;
    - `WRITE_CFG`/`READ_CFG` in the base;
    - the config register map;
    - the status byte during the command byte.
12. *(Superseded by decision 15: with 16-bit registers `CSTORE` takes two registers.)* **`CSTORE` takes four freely chosen registers** ("option A"). It has no side-set field and a 1-bit core field. The four read ports cost about 300 cells per core; accepted for the programmer's freedom. Rejected: a fixed register quad, and the assembler hiding a quad by inserting `MOV`s.
13. **Pins have a third owner state, FREE.**
    - `PINOWN` can only claim free pins and only release the core's own pins, and it writes back the mask of pins the core holds.
    - The host can set any owner. All pins are free after reset.
    - Nothing moves automatically, so no running core ever loses a pin. This replaces the "claim a halted core's pins" idea.
14. **Last details (2026-12-07):**
    - core 0 wins when both cores claim the same free pin in one cycle;
    - `OUT_P`/`OUT_I` modes apply only to the core's own unselected pins and never fault, and the serial unit faults like side-set;
    - the `PINOWN` encoding as in its table entry.
15. **Registers are 16 bits** (second review, 2026-12-07). Knock-on changes, all written into the tables below:
    - `LDI` takes a 16-bit immediate; ALU immediates are 11 bits, sign-extended; shifts take 0-15.
    - `RATE Rn` takes one register; `DJNZ`, `WAIT` timeouts and mailbox messages are 16 bits.
    - `LOAD`/`STORE` gain a 16-bit word access, and the index register reaches all 1024 bytes.
    - Serial transfers are 1-16 bits; `BRBIT` tests bits 0-15.
    - `CSTORE` takes **two** registers `{Rhi, Rlo}`: no 4th read port (about 300 cells per core saved), and side-set comes back on it.
    - Pins stay in 8-bit groups, using the low byte of a register.
16. **Helpers come after the base runs, as drop-ins.** The CRC unit, line coding (NRZI, bit stuffing, Manchester), seamless serial chaining and more cores are built once the base controller is running again. Their opcodes, config registers and RTL hooks are reserved now, so nothing is re-encoded.
17. **Ethernet and USB receive are planned stretch goals,** to try hard for (see "Stretch goals" below).
18. **Accepted review suggestions** (2026-12-07):
    - `READ_IMEM` and `DBG` come first among the deferred features;
    - tag `v2-dual-core` before the first RTL commit on `v3`;
    - v3 docs must not reach `main` or the submission link before the RTL matches them;
    - the RTL stays parameterised by `NUM_CORES`;
    - verification is treated as crucial: every step has a verification gate (see Verification plan).

### Fallback and branch
- Tag the current state `v2-dual-core` before any v3 work. That is the fallback submission and stays hardened, tested and documented.
- Work on a `v3` branch. Merge only when v3 passes GDS, precheck, the gate-level test and the full test suite.
- **Checkpoint 2027-01-04:** if v3 is not at least running UART, SPI and I2C with host data by then, submit v2 and spend the rest on the write-up.

### Pins
The host interface is a command port on 4 fixed pins. Every other pin belongs to the cores, and no debug mode takes pins away while programs run.

| Pin | v3 use |
|---|---|
| `ui[7]` | host port CS_N |
| `ui[6]` | host port SCK |
| `ui[5]` | host port SDI (host to chip) |
| `uo[7]` | host port SDO (chip to host) while CS_N = 0. While CS_N = 1: 0 in the base; the IRQ output once IRQ exists (deferred) |
| `ui[4:0]` | core inputs |
| `uo[6:0]` | core outputs |
| `uio[7:0]` | core bidirectional pins (as v2) |

**Pin groups as programs see them.** Pins are addressed as three 8-bit groups, chosen by a 2-bit field `G`. Registers are 16 bits: pin instructions use the low byte of a register, and `IN_P` zero-extends.

| `G` | Pins | Direction | Notes |
|---|---|---|---|
| 0 | `uio[7:0]` | per pin, as v2 | level, direction and owner per pin |
| 1 | `uo[7:0]` | output only | bit 7 belongs to the host port and ignores writes. `Z` mode holds the level (`uo` has no high-Z) |
| 2 | `ui[7:0]` | input only | bits 7:5 read the host port pins; writes do nothing |
| 3 | reserved | | reads 0 |

- **Pin numbers** (serial unit, side-set base) are 5 bits: 0-7 = `uio`, 8-15 = `uo`, 16-23 = `ui`.
- **Owners (decision 13):** each pin of groups 0 and 1 (15 pins) is either **FREE** or owned by one core. That is the v2 owner bit plus a free bit per pin.
  - **Reset:** every pin is free.
  - **A free pin:** a `uio` pin is high-Z; a `uo` pin holds its last level.
  - **Reading:** any core can read any pin, owned or not (`IN_P`, `WAIT`, `IN_S`).
  - **Claim:** `PINOWN ... CLAIM` takes a pin only if it is free or already the core's own.
  - **Release:** `PINOWN ... FREE` releases only pins the core owns.
  - **The host** can set any owner, including free, with `WRITE_CFG`, at any time.
  - **Writes to pins the core does not own** are skipped and set the core's sticky pin-fault flag (decision 7). That covers side-set, and the pins in an `OUT_P`/`OUT_I` mask, and it includes free pins.
  - **Modes and the serial unit (decision 14):** an `OUT_P`/`OUT_I` mode (`ZERO`, `Z`) applies only to the core's own unselected pins and never faults; otherwise every `OUT_P ... Z` would fault on the other core's pins. The serial unit follows the same rule as side-set for its data and clock pins (skipped, fault).
  - **Nothing moves automatically.** A halted core keeps its pins until it or the host frees them.
- All inputs keep their 2-flop synchronisers (the 2-cycle lag and the `IN_S` N ≥ 6 rule stay).
- **Halted core:** it runs no instructions, so neither `OUT_*` nor side-set changes anything. It keeps ownership of its pins. While it is halted its group-0 pins are released (high-Z) and its group-1 pins keep their level, as in v2.

### Host port
It replaces HALT, the loader pins and the debug view.

**Physical layer.**
- SPI target, MSB first, one transaction per CS_N low.
- CS_N, SCK and SDI pass through the same kind of 2-flop synchroniser and are edge-detected at the system clock. **SCK ≤ f_clk / 6** (10 MHz at 60 MHz, about 1 MB/s); f_clk / 8 is recommended for bring-up. The user does not want logic clocked by SCK, so this limit stays.
- **SDI:** the chip samples SDI at the synchronised rising SCK edge. SCK and SDI go through matching synchronisers, so the chip sees SDI as it was at the rising edge, give or take one clock (16.7 ns). A host that changes SDI on the falling edge leaves about 50 ns either side at 10 MHz.
- **SDO (decision 4):** the chip changes SDO **after each rising SCK edge**, once it has seen that edge. The host samples SDO on the rising edge. The new bit appears 2-3 clocks plus the pad delay after the edge (about 45-70 ns), so it stays stable for the next rising edge.
  - This works with ordinary mode-0 hosts. Their hold requirement is met because the change comes well after the edge, and at f/6 the bit settles about 30 ns before the next edge.
  - It is not textbook mode 0 (which changes data on the falling edge). Say so in `info.md`.
  - The first bit of the transaction is on SDO when CS_N falls, before the first rising edge.
- **During the command byte** the chip sends a status byte: the halted-cores mask in bits 3:0 and "a sticky flag is set" in bit 7. So every transaction also returns status (decision 11).
- A CS_N rise in the middle of a byte drops that byte.

**The host never stalls a core.** Wherever the host shares something with a core (a memory port, a FIFO), the core wins and the host waits.
- Reads return **wait bytes**: after the command and its arguments, the chip sends `0x00` until the data is ready, then one `0x01` marker, then the data. The host keeps clocking until it sees the marker.
- Writes go through a 4-byte buffer (one instruction word). If a core keeps the port busy long enough for the buffer to overflow, the byte is dropped and the sticky `HOST_OVERRUN` flag is set. That needs a core using the port on almost every cycle.

**Commands.** Arguments are whole bytes, multi-byte values high byte first.

| Byte | Command | Arguments | Data | Status |
|---|---|---|---|---|
| `0x9F` | `ID` | | out: 4 bytes `'F' 'X' 3 rev` | **Base**. Bring-up: the first thing to test on silicon |
| `0x02` | `WRITE_IMEM` | core, address (2 bytes, 9 bits) | in: 4 bytes per word, high byte first, auto-increment | **Base**. Port B of that core's memory; allowed while the core runs |
| `0x03` | `READ_IMEM` | core, address | out: wait bytes, marker, 4 bytes per word | Deferred. Hook: port B read data routed to the host's read mux |
| `0x12` | `WRITE_DMEM` | address (2 bytes, 10 bits) | in: bytes, auto-increment | **Base**. Uses idle cycles of either data-memory port |
| `0x13` | `READ_DMEM` | address | out: wait bytes, marker, bytes | **Base** |
| `0x22` | `WRITE_CFG` | register | in: 1 byte | **Base** (decision 11) |
| `0x23` | `READ_CFG` | register | out: 1 byte | **Base**; also how the base reads the sticky flags |
| `0x30` | `HALT` | core mask | | **Base**. Freezes between instructions, as v2 |
| `0x31` | `RUN` | core mask | | **Base**. Continue from where it halted (v2 RESUME = 1); after reset, starts at address 0 |
| `0x32` | `RESTART` | core mask | | **Base**. Address 0 with the return stack, queues and serial state cleared, then run (v2 RESUME = 0) |
| `0x33` | `STEP` | core | | Deferred. A halted core runs exactly one instruction, with its stalls. Hook: a one-instruction release in the halt logic |
| `0x40` | `PUSH` | core | in: bytes | Deferred (host FIFOs). Into the core's host-to-core FIFO; a byte that finds it full is dropped and sets `HOST_OVERRUN` |
| `0x41` | `POP` | core, max count | out: count, then the bytes | Deferred (host FIFOs). Never waits |
| `0x50` | `PEEK` | core | out: PC (2), R0-R15 (32, high byte first), status (4), pins (3) | **Base**. The v2 debug view as a read. Not atomic while the core runs; `HALT` first for a consistent snapshot |
| `0x60` | `STATUS` | | out: halted mask, IRQ flags, FIFO levels, sticky flags (4 bytes) | Deferred. Reading clears the IRQ flags. The base reads the flags with `READ_CFG` |

- **After reset** every core is halted and the memories hold random data. The host loads with `WRITE_IMEM` and `WRITE_DMEM`, writes config, then sends `RUN`.
- Loading never drives `uio`. This removes the v2 hazard where an all-core halt drove loader bytes against a device on the bus.
- **Load checking in the base:** without `READ_IMEM`, the host checks a load by running the self-test and reading results with `PEEK` or `READ_DMEM`. `READ_IMEM` is the first deferred item to add if time allows.

**Config registers** (decision 11; owner registers updated for decision 13)

| Reg | Contents | Reset | Status |
|---|---|---|---|
| `0x00` | group-0 owners: bit i = core owning `uio[i]` (when not free) | `00` | **Base** |
| `0x01` | group-0 free mask: bit i = 1, `uio[i]` is free | `FF` | **Base** |
| `0x02` | group-1 owners: bit i = core owning `uo[i]`, i = 0-6 | `00` | **Base** |
| `0x03` | group-1 free mask, bits 6:0 | `7F` | **Base** |
| `0x04`, `0x05` | side-set base pin of core 0, core 1 (5-bit pin number) | `00` | **Base** |
| `0x06` | sticky flags, write 1 to clear: per core i, bit 3i data-memory collision, 3i + 1 pin fault, 3i + 2 write-protect fault; bit 7 `HOST_OVERRUN` | `00` | **Base** (the write-protect bits stay 0 until that feature exists) |
| `0x07` | data-memory write-protect: bit 4i + q = core i may write quarter q | `FF` | Deferred. Hook: a per-port write enable gate in the memory controller, tied open in the base |
| `0x08` | `DBG` live view on `uo[6:0]` (0 = off) | `00` | Deferred. Hook: a source select in the `uo` output path, fixed to the cores in the base |
| `0x09` | IRQ enable and FIFO thresholds | `00` | Deferred |

- **Setting an owner from the host:** write the owner register first, then clear the pin's free bit. Setting a free bit releases the pin whatever its owner.
- The v2 enabled-cores mask goes away: every core starts halted, and only `RUN` or `RESTART` starts it.
- The v2 write-priority register goes away: core 0 wins every same-cycle conflict (decision 3).

### Memory
**Instruction memory: 512 x 32 per core.** One `RM_IHPSG13_2P_512x32_c2_bm_bist` (685 x 220 µm) per core, so 2 macros for 2 cores.
- **Port A:** the core's fetch only.
- **Port B:** the host's `WRITE_IMEM` (and `READ_IMEM` later) and every core's `CSTORE` into this memory.
- **Port B sharing:**
  - Cores win and the host waits.
  - If two cores `CSTORE` into the same memory in the same cycle, core 0 wins. The other write is dropped, both cores' collision flags are set, and neither core stalls.
- **Read and write of the same word in one cycle:** the macro does not handle a port A fetch of the word that port B writes in that cycle. The written word is forwarded to the fetch, as in v2. Instruction writes are always whole 32-bit words, so the forward is a full replacement.
- **Hot-swapping:** the host (or the other core) writes a new routine into a part of the memory the core is not executing, then the core jumps to it. For example: the program polls a mailbox or a data-memory flag, and the two 256-word halves act as double buffers.
- **Read timing** stays as in v2: fetch, instruction register with registered decode, execute. **To check in step 0:** the 512x32 macro's slow-corner clock-to-output time (the 512x16 is 5.14 ns; a wider macro is probably a little slower).
- 9-bit addresses: `PAGE` and the pages go away, and every jump reaches the whole 512 words.

**Data memory: 1024 x 8, shared by both cores.** One `RM_IHPSG13_2P_512x16_c2_bm_bist`, used as bytes.
- A write uses the macro's bit mask (`BM`) to write one byte of a 16-bit word. A read picks the byte with address bit 0.
- **Ports:** port A = core 0, port B = core 1, so the cores never wait for each other. The host uses any cycle in which a port is idle.
- **All conflict checks compare word addresses** (`addr[9:1]`), because the macro sees 16-bit words (decision 3).
- **Two writes to one word in one cycle:**
  - different bytes: the controller merges them into one write (both bytes, both masks) on port A and suppresses port B's write, so both land;
  - the same byte: core 0 wins and both cores' collision flags are set.
- **Read of a word that the other port writes in the same cycle (decision 11).**
  - The problem: the macro's output is then undefined for the *whole* word. The written byte can be forwarded, but the other byte of the reader's word has no defined source.
  - The fix: each port's write goes through a small write buffer (2 entries). A buffered write commits in the first cycle in which the other port is not reading the same word.
  - The writer never stalls, because a `STORE` does not wait for its write.
  - The reader gets the old word from the macro plus the buffered byte forwarded on top. Each core's own `LOAD` also forwards from its own buffer, so a `LOAD` right after a `STORE` sees the new byte.
  - Two entries are enough: a `LOAD` occupies a port at most every other cycle, and the host never blocks a write.
  - The merge rule above applies when both buffers commit to the same word in the same cycle.
  - **Formal proof required:** no write is ever lost, and every read returns the right byte, with the merge, the buffers, the host stealing cycles and both cores in any order.
- **Host access** uses the same word-level check: the host waits whenever the other port touches the same word in that cycle, and also while that word has a buffered write pending.
- **Write protection** (per core, per 256-byte quarter) is deferred. Its config register and fault bit are reserved now.
- **Byte-addressed, with byte and 16-bit word access** (decision 15). A word access uses one macro word, so its address must be even (bit 0 is ignored). A word write is a write of both bytes, so the merge and collision rules above apply byte by byte.
- Because the memory is shared, one core can build a buffer and the other can send it (USB packet builder and line coder), and the host can fill or read it while both run.

**This answers the USB case.** The host writes each payload into data memory with `WRITE_DMEM` (or later streams it with `PUSH`), and core 1 reads it with `LOAD`. No program is generated or reloaded per packet. The larger instruction memory still matters: it fits a full USB device (receive, handshakes, enumeration) and lets several protocols stay loaded at once, switched by a jump or swapped in with `CSTORE`.

**Area and floorplan.**
- Die 1724 x 711 µm (1.23 mm²). Two `2P_512x32` (0.151 mm² each) plus one `2P_512x16` (403 x 220 µm, 0.089 mm²) = 0.39 mm², about **32 %** of the die before halos.
- In one row they would be 1773 µm wide, wider than the die. So they go in two rows (for example both 512x32 along the bottom, the 512x16 above one of them), leaving a band about 270 µm tall for logic under the I/O pins on the top edge.
- **Power:** the PDN cuts the stripes around macros. The challenge FAQ's fix is the `ExtendPowerStripes` step from Tiny Tapeout's CMOS5L SRAM example; do not just edit the LEF. v2 uses its own adapted `odb_sram_stripes.py`, so compare the two for three macros. Sign-off checks: LVS clean, and the IR-drop report shows every VPWR/VGND shape connected. Magic DRC errors inside the macros are acceptable (KLayout is the DRC sign-off, as in v2).
- **This is the riskiest part of v3, so it goes first** (step 0).
- **Fallback if the floorplan fails:** a `1P_512x32` (417 x 191 µm) per core halves the instruction-memory area. Its one port would then be shared between fetch and port-B writes, so host and `CSTORE` writes would only land in the core's idle cycles or while it is halted.

### Instruction format
32 bits.
- **Opcode `[31:26]`** (6 bits, 64 opcodes).
- **Side-set `[25:23]`** on every instruction:
  - `[25]` = enable, `[24:23]` = the levels for 2 consecutive pins, starting at the core's side-set base (config `0x04`/`0x05`).
  - It takes effect at the same edge as the instruction's own pin writes; for a stalling instruction, in its first cycle.
  - If side-set and `OUT_P`/`OUT_I` drive the same pin in one instruction, side-set wins.
  - **Ownership (decision 7):** side-set checks the owner of each of its 2 pins in the cycle it runs. A pin the core does not own (including a free pin) is skipped and the core's sticky **pin-fault** flag is set. (The owner can change at run time through `PINOWN`, so a config-time check would not be enough.)
  - Two pins cover the cases that motivated side-set: SPI SCK + CS, I2C SCL + SDA, USB D+ + D-, SWD SWCLK + SWDIO. A third pin would cost operand bits that the immediate branch needs.
- **Operands `[22:0]`.**
  - Register fields are 4 bits (16 registers, R0 reads 0). Common positions: `Rd` `[22:19]`, `Ra` `[18:15]`, `Rb` `[14:11]`.
  - Branches use their own layout: condition `[22:21]`, `Ra` `[20:17]`, operand `[16:9]`, target `[8:0]`.
- **Reserved opcodes** (deferred instructions and the free range) execute as 1-cycle `NOP`s, and the assembler rejects deferred mnemonics until they exist.

### Instructions

**Pins and serial** (`00xxxx`)

| Opcode | Assembly | Fields | Does | Status |
|---|---|---|---|---|
| `000000` | `NOP` | | | **Base** |
| `000001` | `IN_P Rd, G, Rmask` | `Rd`, `Ra` = mask, `G` `[1:0]` | `Rd` = pins of group G & `Rmask` | **Base** |
| `000010` | `IN_P Rd, G, #mask` | `Rd`, mask `[14:7]`, `G` `[1:0]` | Same with an immediate mask | **Base** |
| `000011` | `OUT_P Rval, G, Rmask [, mode]` | `Ra` = value, `Rb` = mask, mode `[3:2]`, `G` `[1:0]` | As v2, per group | **Base** |
| `000100` | `OUT_I G, #val, #mask [, mode]` | value `[22:15]`, mask `[14:7]`, mode `[3:2]`, `G` `[1:0]` | Every masked pin gets **its own** bit of the value (v2 had one level for all) | **Base** |
| `000101` | `PINOWN Rd, G, CLAIM\|FREE, Rmask\|#mask` | `Rd` `[22:19]`, `Ra` = mask `[18:15]`, immediate mask `[14:7]`, immediate `[5]`, `FREE` `[4]`, `G` `[1:0]` | `CLAIM`: pins in the mask that are free or already mine become mine. `FREE`: pins in the mask that are mine become free. Either way, `Rd` = the pins of group G this core holds afterwards | **Base** |
| `000110` | `IN_S Rd, pin, bits [, flags]` | `Rd`, data pin `[18:14]`, clock pin `[13:9]`, bits `[8:5]` (`0000` = 16), flags `[4:0]` | Shift in 1-16 bits at the serial rate | **Base** |
| `000111` | `OUT_S Rs, pin, bits [, flags]` | as `IN_S`, `Rs` in `[22:19]` | Shift out | **Base** |
| `001000` | `RATE Rn` | `Ra` = `Rn` | Bit period N = `Rn` (0 = 65536) | **Base** |
| `001001` | `RATE #n` | `[15:0]` | Immediate bit period (0 = 65536) | **Base** |
| `001010` | `SERMODE #mode` | `[7:0]` | Sets the core's serial mode register: line code, input sampling, CRC feed, chaining (see Helpers) | Deferred (helper 2) |

Serial flags:
- `[0]` MSB first.
- `[1]` drive a clock on the clock pin.
- `[2]` CPOL and `[3]` CPHA, so **SPI modes 0-3 are in hardware**. The clock pin is any pin, not data ± 1.
- `[4]` FIFO (deferred): `OUT_S` takes its byte from the host-to-core FIFO and `IN_S` puts its byte into the core-to-host FIFO, instead of the register. The core stalls on an empty or full FIFO, as with `PULL`/`PUSH`. In the base the assembler rejects it and the hardware ignores it.
- Line coding, the input sampling mode and CRC feeding are not per-instruction flags. They live in the per-core serial mode register set by `SERMODE` (deferred), so the base field layout does not change when they arrive.

**Stalls, memory, messages** (`01xxxx`)

| Opcode | Assembly | Fields | Does | Status |
|---|---|---|---|---|
| `010000` | `WAIT Rpat, G, Rmask [, Rt]` | `Rd` = `Rt`, `Ra`, `Rb`, timeout on `[2]`, `G` `[1:0]` | As v2, per group | **Base** |
| `010001` | `WAIT G, #pat, #mask [, Rt]` | `Rt` `[22:19]`, pattern `[18:11]`, mask `[10:3]`, timeout on `[2]`, `G` `[1:0]` | Immediate pattern and mask: no `LDI`s before a `WAIT` | **Base** |
| `010010` | `DELAY N` | `[15:0]` = N - 1 | 1-65536 cycles | **Base** |
| `010100` | `LOAD[.W] Rd, [base + Ra][+]` | `Rd`, `Ra`, base `[14:5]`, `+` `[4]`, `W` `[3]` | `Rd` = the byte (zero-extended) or, with `.W`, the 16-bit word at (base + `Ra`) mod 1024; `+` adds 1 (byte) or 2 (word) to `Ra` | **Base** |
| `010101` | `STORE[.W] Rs, [base + Ra][+]` | `Rs` in `[22:19]`, as `LOAD` | The byte at (base + `Ra`) = low byte of `Rs`; with `.W`, the word = `Rs` | **Base** |
| `010110` | `SEND n, Rs` | n `[21:19]`, `Ra` = `Rs` | As v2, 16-bit messages | **Base** |
| `010111` | `RECV Rd, n` | `Rd`, n `[17:15]` | As v2 | **Base** |
| `011000` | `MBOX Rd, IN\|OUT` | `Rd`, `[0]` | As v2 | **Base** |
| `011001` | `PUSH Rs` | `Ra` = `Rs` | Low byte of `Rs` to the core-to-host FIFO; stalls while full | Deferred |
| `011010` | `PULL Rd` | `Rd` | Host-to-core FIFO (bytes, zero-extended); stalls while empty | Deferred |
| `011011` | `FSTAT Rd, IN\|OUT` | `Rd`, `[0]` | `IN`: bytes waiting from the host; `OUT`: free slots to the host. Never stalls | Deferred |
| `011100` | `IRQ` | | Sets this core's IRQ flag for the host | Deferred |
| `011101` | `CSTORE core, Raddr, Rhi, Rlo` | `Rhi` `[22:19]`, `Raddr` `[18:15]`, `Rlo` `[14:11]`, core `[10:8]` | Instruction memory of `core`, word `Raddr[8:0]` = `{Rhi, Rlo}` | **Base** |
| `011110` | `CRC Rs, bits` | `Ra` = `Rs`, bits `[3:0]` (`0000` = 16) | Shift 1-16 bits of `Rs` through the core's CRC register | Deferred (helper 1) |
| `011111` | `CRCRD Rd, L\|H` | `Rd`, `[0]` | `Rd` = the low or high 16 bits of the CRC register | Deferred (helper 1) |

- **`LOAD`/`STORE` addresses:** a 10-bit immediate base plus the 16-bit `Ra`, mod 1024. So a table can sit anywhere and be indexed by a register, and a register alone can address all 1024 bytes (base 0).
- **Cost:** `STORE` takes 1 cycle; the data memory has its own ports, so no fetch is lost. `LOAD` is expected to take **2 cycles**: the address goes in during execute, and the data reaches `Rd` in the second cycle.
  - Budget: 5.14 ns clock-to-output (512x16, slow corner), plus the byte mux (or the word path) and the register-file write, inside 16.7 ns. The address add into the macro needs less than 1 ns of setup.
  - If the early GDS run says otherwise, it becomes 3 cycles through a flop, as in v2. Either way the cost is fixed.
- **`PINOWN`** (decision 13):
  - Both cores claiming the same free pin in the same cycle: core 0 gets it, and core 1's `Rd` shows that it did not (decision 14).
  - A claim checks the owners as they were at the start of the cycle. So a pin the other core frees in that same cycle is not yet free; the program retries.
  - Programs test the result with `BR`, for example `BR NE, Rd, #mask, retry`.
  - In group 2 (`ui`, no owners) `PINOWN` does nothing and writes 0. In group 1 bit 7 (the host's pin) always reads as not held.
  - Giving pins to the other core is two steps: one core frees them, the other claims them (or the host sets the owner directly).
- **`CSTORE`** (decisions 5 and 15):
  - **The word** is `{Rhi, Rlo}`: two 16-bit registers, read in one cycle with the address register, through the register file's existing 3 read ports. There is no 4th read port.
  - **Side-set works** on `CSTORE` like on every other instruction.
  - **Address:** `Raddr[8:0]` (9 bits of a 16-bit register; bits 15:9 are ignored).
  - **Core:** 3 bits, as in the other instructions; a core number that does not exist makes it a `NOP`. A core may write its own memory.
  - **Port B sharing:** cores win, the host waits; core 0 wins between cores (above).
  - **Cost:** 1 cycle. Port B is not the fetch port, so it never steals a fetch, even for a core writing its own memory.
  - **Forwarding:** if the word is fetched through port A in the same cycle, the written word is forwarded, as in v2. A `CSTORE` into the word right after itself runs the new word (as v2 `STORE` did).
  - Write protection for instruction memory: none, as v2. Cores are trusted; the host owns the program.

**Data and ALU** (`10xxxx`, all **Base**)

| Opcode | Assembly | Fields | Does |
|---|---|---|---|
| `100000` | `LDI Rd, #imm` | `Rd`, `[15:0]` | 16-bit immediate |
| `100001` | `MOV Rd, Ra` | | |
| `100010` | `op Rd, Ra, Rb` | `Rd`, `Ra`, `Rb`, op `[3:0]` | ALU, register operand |
| `100011` | `op Rd, Ra, #imm` | `Rd`, `Ra`, imm `[14:4]` (11 bits, sign-extended: -1024 to 1023), op `[3:0]` | ALU, immediate operand |

ALU ops `[3:0]`:
- `0` ADD, `1` SUB, `2` AND, `3` OR, `4` XOR.
- `5` SHL, `6` SHR, `7` ROL, `8` ROR. The amount is the low 4 bits of `Rb` or of the immediate (0-15).
- `9` NOT, `A` SWAP (the two bytes).
- `B` BREV: reverse all 16 bits (LSB/MSB-first conversion, CRC-16/USB).
- `C` PAR: `Rd` = parity of `Ra`, 0 or 1 (UART parity, PS/2, SWD).
- `D` BREVB: reverse the bits inside each byte.
- `E`-`F` reserved: no register write.

All arithmetic is 16-bit and wraps. There is no carry flag; 32-bit values (CRC32) go to the CRC helper.

Unary ops ignore the second operand.

**Control** (`11xxxx`; every one takes 2 cycles, taken or not, as v2)

| Opcode | Assembly | Fields | Does | Status |
|---|---|---|---|---|
| `110000` | `JMP t` | `[8:0]` | | **Base** |
| `110001` | `CALL t` | `[8:0]` | Return stack 4 deep, 9-bit entries | **Base** |
| `110010` | `RET` | | | **Base** |
| `110011` | `JMPR Ra, base` | `Ra` `[20:17]`, base `[8:0]` | Jump to base + `Ra` (jump tables, state machines) | Deferred. Hook: the next-PC mux gets a third input, tied off |
| `110100` | `BR cond, Ra, Rb, t` | cond `[22:21]`, `Ra` `[20:17]`, `Rb` `[16:13]`, `[8:0]` | `EQ`, `NE`, `LT`, `GE` (unsigned) | **Base** |
| `110101` | `BR cond, Ra, #imm, t` | cond, `Ra`, imm `[16:9]`, `[8:0]` | Compare with an immediate 0-255 (zero-extended; larger constants with `LDI` and the register form) | **Base** |
| `110110` | `BRBIT Ra, n, 0\|1, t` | value `[21]`, `Ra`, bit `[16:13]` (0-15), `[8:0]` | Jump if bit n of `Ra` is the value | **Base** |
| `110111` | `DJNZ Ra, t` | `Ra`, `[8:0]` | `Ra` -= 1, jump if the result is not 0 (loop counters in one instruction) | **Base** |
| `111000` | `BRQ cond, k, t` | cond `[22:21]`, k `[19:17]`, `[8:0]` | Jump if: host data waiting / room to the host / a message from core k / room to core k | Deferred. Hook: the branch-condition mux has these 4 inputs, tied to 0 until the FIFOs exist (the mailbox ones could be wired at once) |

Free opcodes: 25 of 64 (after reserving `SERMODE`, `CRC` and `CRCRD`), kept for later helpers.

**What gets shorter.**
- A v2 conditional jump is `LDI Rt, label` + `JMPA`/`JMPB` (3 cycles, one register). In v3 it is one `BR` (2 cycles, no register).
- Bit-banged clocks move into side-set, so most `OUT_I` and many balancing `DELAY`s go away.
- `WAIT` needs no `LDI`s, and loop counters are one `DJNZ`.
- Expect the larger examples (I2C 98 words, DS18B20 84, SWD 71) to shrink by roughly a third. Measure it, because the write-up should show it.

### Deferred features and their hooks
Each is encoded above and has its hook in the base RTL, so adding it means filling it in, with no re-encoding. Order once the base runs: `READ_IMEM`, `DBG`, then the helpers for the stretch goals, host FIFOs, `STEP`, and the rest.

| Feature | Reserved now | Hook in the base RTL |
|---|---|---|
| `STEP` | command `0x33` | one-instruction release in the halt logic |
| `IRQ` | opcode `011100`, config `0x09`, `uo[7]` while CS_N = 1 | `uo[7]` mux with a tied-off IRQ input |
| `DBG` | config `0x08` | `uo` source select, fixed to the cores |
| `READ_IMEM` | command `0x03` | port B read data into the host read mux |
| `JMPR` | opcode `110011` | third next-PC mux input, tied off |
| `BRQ` | opcode `111000` | branch-condition inputs, tied to 0 |
| Write-protect quarters | config `0x07`, fault bit in `0x06` | per-port write-enable gate, tied open |
| Host FIFOs | opcodes `011001`-`011011`, serial flag `[4]`, commands `0x40`/`0x41`/`0x60` | FIFO ports on each core, a `fifo_stall` input to the stall logic tied to 0 |
| CRC unit (helper 1) | opcodes `011110`/`011111`, config `0x10`-`0x17` | a result input on the register write mux and a `crc_shift` strobe, tied off |
| Line coding, sampling, chaining (helper 2) | opcode `001010` (`SERMODE`), a serial mode register per core | serial unit `mode` input tied to 0; encoder/decoder stage between the shift register and the pin path; a holding-register slot for chaining |
| More cores (helper 3) | 3-bit core fields everywhere; config `0x0A`-`0x0F` for wider owner fields | `NUM_CORES` parameter through every block |

### Pin owners when a core halts (decided: decision 13)
The user asked whether another core could take over a halted core's pins. Decided: no automatic takeover; halting a core to debug it must not move its pins. A halted core keeps its pins until it frees them or the host changes them, and a running core can only `CLAIM` pins that are free. So no running core ever loses a pin, and the "claim pins of a halted core" rule was dropped.

### Helpers (decision 16: drop-ins once the base runs)
1. **CRC unit per core.**
   - A 32-bit LFSR, width 5-32 from config, with the polynomial, initial value, reflection and final XOR from config `0x10`-`0x17`. That covers CRC5 and CRC16 (USB), CRC8 (1-Wire, DS18B20), CRC16-CCITT and CRC32 (Ethernet).
   - `CRC Rs, bits` shifts 1-16 bits of `Rs` through it; `CRCRD` reads it 16 bits at a time.
   - With `SERMODE` CRC feed on, every bit the serial unit sends or receives also goes through the CRC register, with no extra instructions.
2. **Line coding in the serial unit** (`SERMODE`):
   - **Line code:** none, NRZI, NRZI with bit stuffing and unstuffing (USB: a 0 after six 1s), or Manchester (10BASE-T).
   - **Differential output:** the clock-pin field carries the complement pin when the clock is off (USB D+/D-, Ethernet TD+/TD-).
   - **Input sampling:** normal, or both clock edges (a negative-edge sample flop doubles the receive oversampling to 120 MS/s for Manchester).
   - **SE0 detection** (both USB lines low) ends an `IN_S` with a flag, for the end of packet.
   - **Chaining:** a holding register so back-to-back `OUT_S`/`IN_S` stream with no gap. Without it, the base serial unit's `+2` cycles per transfer break 10 Mbit/s Manchester (one byte = 8 bits x 6 clocks = 48 cycles).
3. **More cores:** the mailbox, pin owners, `CSTORE` and host commands already take a 3-bit core number, and the RTL stays parameterised by `NUM_CORES`. The limit is area: one `2P_512x32` per core (about 12 % of the die).

### Stretch goals: USB receive and 10BASE-T Ethernet (decision 17)
The challenge names low-speed USB and 10 Mbit Ethernet as stretch goals and says more of the line coding, CRC and clock recovery on chip is better. Plan them now so the base and the helpers are built for them. Order: USB receive in firmware first (no new hardware), then Ethernet transmit, then Ethernet receive.

**Low-speed USB device receive (1.5 Mbit/s, 40 clocks per bit).**
- **Phase 1, firmware on the base ISA:**
  - Core 0 waits for the SYNC edge, samples D+/D- every 40 cycles (balanced with `DELAY`), and undoes NRZI and bit stuffing with `BRBIT`/`XOR`. It ends the packet on SE0 and stores bytes in data memory.
  - Core 1 checks the PID and the CRC5/CRC16, and answers.
  - Handshakes (ACK, NAK) and the next DATA packet are prepared in data memory before they are needed, so the reply starts inside the turnaround limit (7.5 bit times, 300 cycles).
- **Phase 2, with helpers 1 and 2:** `IN_S` with NRZI, unstuffing, SE0 detection and CRC feed returns one byte per instruction, and the CRC is checked by reading `CRCRD`.
- **Demo goal:**
  - In simulation: a host model sends SETUP + DATA0 (GET_DESCRIPTOR), and the chip answers ACK, then DATA1 with a descriptor from data memory.
  - Stretch: enumeration on a real PC, with a 1.5 kΩ pull-up on D- and the host fetching descriptors written by `WRITE_DMEM`.
  - USB LS allows ±1.5 % clock error, so the demo board's 60 MHz is fine.

**10BASE-T transmit.**
- Manchester at 10 Mbit/s has a half-bit of 3 clocks at 60 MHz, so it is only possible with helper 2: `SERMODE` Manchester, a bit period of 6 clocks, chaining and the differential output.
- The frame comes from data memory: preamble `55` x 7, SFD `D5`, the frame, and the FCS.
  - Phase 1: the host computes the FCS and writes it with the frame.
  - Phase 2: helper 1 in CRC32 mode computes it on the fly.
- The other core sends normal link pulses (NLP, 100 ns every 16 ± 8 ms) between frames.
- **Limits, to state in the write-up:**
  - Frames must fit in the 1024-byte data memory.
  - The physical layer is two pins through a pulse transformer (a MagJack Pmod).
  - 10BASE-T needs ±100 ppm. The demo board measured +92 ppm, and the challenge FAQ suggests a dedicated oscillator.

**10BASE-T receive (an attempt; say so plainly).**
- It needs an external differential receiver with squelch, giving one digital input.
- Clock recovery is in hardware (helper 2's Manchester decoder): it samples both clock edges (12 samples per bit), finds the mid-bit transition and resynchronises every bit.
- Frames are kept up to the data-memory size. A full 1518-byte frame at 1.25 MB/s is faster than the SPI host port (about 1 MB/s), so long frames are truncated or filtered by address.
- Goal: receive frames in simulation from a model with ±100 ppm clock offset and edge jitter. Hardware only if time allows.

### Verification plan
The v2 approach carries over: pins only, device models, constrained-random tests against a Python model, formal checks, mutation testing, and the same tests on the gate-level netlist.
- **The SPI host driver comes first**, in `test/common` and the cocotb harness: `write_imem`, `write_dmem`, `read_dmem`, `write_cfg`, `read_cfg`, `halt`, `run`, `restart`, `peek`, `id`. Every test goes through it, so the gate-level run still needs no internal names. `PEEK` replaces the debug view in every check.
- **Memories start as X or random** in RTL and gate-level tests, so the halted-after-reset load path is really exercised.
- **Assembler:** ported before the RTL is finished. It accepts the v2 mnemonics wherever the meaning is unchanged, so the 18 examples port mostly mechanically.
- **Verification gate on every step (decision 18):** a step is done only when its new block has directed tests, a place in the random test, its formal properties where the spec asks for them, and a mutation run with the survivors explained. A functional coverage report (instruction x condition x stall, every host command, every memory conflict case) is added in step 5, answering the v2 review's "no coverage report" point.
- **Python model:** also ported before the RTL is finished, so the random test is ready when the core is. The random test covers all 16 registers, the immediate branches, `DJNZ`, side-set, `PINOWN` with its write-back, and `CSTORE` with four random registers.
- **Formal:**
  - the core harness moves to 32-bit fields and 9-bit addresses (the page model goes away);
  - the mailbox proof is unchanged;
  - the data-memory check proves that host cycle stealing never delays a core and never loses a write, extended to byte merging, the write buffers and read-during-write;
  - the instruction-memory check covers `CSTORE` and host writes on port B with forwarding to port A;
  - the FIFO-against-reference-queue proof comes back with the host FIFOs.
- **New tests:**
  - every base host command, including wait bytes while a core keeps the port busy;
  - SDO timing at f/6 against a host model that samples on the rising edge;
  - host writes and `CSTORE` into a running core's memory, including the word being fetched;
  - both data-memory merge cases and the read-during-write case;
  - side-set timing and the pin-fault flag (side-set, `OUT_P`/`OUT_I` mask pins and the serial unit on pins the core does not own, including free pins);
  - `PINOWN` claim and free with the write-back, both cores claiming the same pin in one cycle, freeing and claiming in the same cycle, host owner writes, all pins free after reset;
  - cycle counts of the immediate branches and `DJNZ`.
- **Examples:** port all 18 and re-derive their timing comments (the user expects 2-3 days with help). Add three that only v3 can do:
  - USB packets from the host through data memory, with no reload;
  - a protocol hot-swap with `CSTORE` while the other core keeps running;
  - an I2C target.
- **Stretch-goal models:**
  - a USB low-speed host model (NRZI, stuffing, CRC5/16, turnaround timer, SE0/EOP);
  - a 10BASE-T model (Manchester with ±100 ppm offset and jitter, NLP checker, CRC32, inter-frame gap);
  - a formal check of the CRC unit against a reference LFSR.

### Build order
Each step ends with the suite passing on the RTL. Steps 0, 4 and 7 end with a GDS run.

| # | Step | Target date |
|---|---|---|
| 0 | Tag `v2-dual-core`, branch `v3`. Floorplan run with the 3 macros and the PDN (`ExtendPowerStripes` vs `odb_sram_stripes.py`). Read the 512x32 macro's timing. **Early timing run:** a minimal core plus the data memory, to measure the `LOAD` path. **Cell-count estimate** of the new logic (two 16 x 16-bit register files with 3 read ports, 16-bit ALU and comparator, 32-bit IR and decode, host port, merge logic and write buffers, reserved hooks). Also time the 16-bit compare-and-branch path, which is new against the logic band left by the floorplan | 2026-12-10 |
| 1 | Freeze the encoding in `flexpio_isa.vh` and the ISA sheet; assembler and Python model for v3 | 2026-12-12 |
| 2 | Core: 32-bit decode, 16 x 16-bit registers, new ALU ops, immediate branches, `DJNZ`, side-set with the owner check, `CSTORE` | 2026-12-17 |
| 3 | Memories: 512 x 32 per core with port B, 1024 x 8 data memory with byte and word access, merging and write buffers, `LOAD`/`STORE` | 2026-12-20 |
| 4 | Host port: SPI target, base commands, config registers; remove the v2 loader and pin modes. GDS run | 2026-12-23 |
| 5 | Port the tests, random test and formal checks; mutation runs | 2026-12-29 |
| 6 | Port the examples; the three new v3 demos; start USB receive in firmware (phase 1) | 2027-01-03 |
| 7 | **Checkpoint 2027-01-04** (see Fallback). Then `READ_IMEM`, `DBG`, helper 1 (CRC) and helper 2 (line coding, chaining). Final GDS run | 2027-01-10 |
| 7b | Stretch goals on the final RTL: USB receive with helpers, 10BASE-T transmit, then the receive attempt (in parallel with the write-up) | 2027-01-14 |
| 8 | Write-up, README, `info.md`, `isa.md`, `demo.md`, host script on the board | 2027-01-17 |

### Challenge facts this spec relies on (from the challenge post)
- IHP SRAM macros are allowed, more than one, limited only by area and precheck.
- 8x4 tiles is the maximum, confirmed for the March 2027 shuttle. A tile is about 202 x 155 µm; the post suggests about 1K cells per tile, and judges favour designs that use the area well.
- I/O: about 66 MHz maximum output and about 10 ns round trip through the pads and mux, so 60 MHz is fine.
- Judging has no fixed weighting:
  - flexibility (reprogrammable for protocols it was not designed for) comes first;
  - then the protocols shown, unique architectural features, and how it was built and verified;
  - the write-up is weighted heavily.
  - Hot-swapping, the host data path and the per-pin `OUT_I` all serve "flexibility" and "unique".
- Required: a public repo with RTL, tests, a passing GDS and precheck from the TT flow, architecture and ISA docs, an assembler with examples, and a verification write-up. AI use must be described. Gate-level simulation is recommended. Deadline 2027-01-18, 23:59 AoE.
- The main branch of the TT IHP template now targets CMOS5L.

### Decisions still open (user)
None (all settled on 2026-12-07). New questions go here as they come up during the build.

## Change log

- 2026-11-29: Added `src/flexpio_isa.vh` and refactored the decoder to per-opcode flags. Checked: all 32 opcodes simulated; the 12 unassigned opcodes produce no control signals. `info.yaml` tiles changed 6x4 → 8x4.
- 2026-12-12: Three behaviours found in review fixed in the RTL (user's go-ahead), each with a check that fails on the old RTL:
  - `BRQ ROOM` to a core with no queue (core 2-7, or the core's own number) is never taken, like `MSG`; it was always taken. `core.v` gets `NUM_CORES`; the Python model follows. Check: `test_jmpr_brq`.
  - Sticky flags (config `0x06`): an event registered in the clock of the host's write-1-to-clear still sets its flag; the clear used to overwrite the register and lose it. Check: `formal/host_flags.sby` (from pins the two orders look the same).
  - CRC unit: a serial-fed bit (`SERMODE CRC`) is held one clock and goes in ahead of a `CRC` instruction's shifting, so overlapping the two loses nothing; a fed bit used to be dropped while a `CRC` shifted. `busy` covers the waiting bit. Check: `test_crc_feed_overlap`.
