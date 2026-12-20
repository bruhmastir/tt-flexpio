# FlexPIO write-up (DRAFT)

> Draft written by Claude from the design notes, for the user to rewrite in their own words.
> Sections marked **[you]** need your own experience or opinion; nobody else can write them.
> Updated 2026-12-07 to follow the v3 spec (32-bit ISA, host port, per-core instruction SRAM, shared data memory). **v3 is not built yet**: sections 2 and 3 describe the v3 target, while the verification and physical-design numbers are still v2's (GDS run on `2953161`). Update them after the final v3 run. If v2 is submitted instead (checkpoint 2027-01-04), use the v2 version of this draft on the `dual-core` branch.

## 1. The idea

Most protocol chips hard-wire one protocol. FlexPIO hard-wires **timing and pins** instead, and leaves the protocol to software.
It is a small processor with two cores whose only job is to move pins at exact clock cycles. A short program decides whether the chip is a UART,
an SPI master, an I2C master or target, a USB transmitter, an infrared decoder, or something nobody has thought of yet. The host loads programs and data through an SPI host port after fabrication, while the cores run: a core's protocol can be swapped without stopping the other core, and a payload can be handed to a running program without reloading anything.

The judging puts flexibility first, so the design question was not "how do I build a good UART" but
"what is the smallest set of instructions that makes every protocol easy?"

**[you]** Why you chose this approach, and what you considered first (the earlier Gemini-era design, the ISA rewrite).

## 2. Architecture

- **Two cores, 60 MHz.** Each core has its own 512 x 32 dual-port SRAM for instructions: port A fetches, port B takes writes from the host and from `CSTORE` without ever costing a fetch.
  - 32-bit instructions: 6-bit opcode, 3 side-set bits, 23 operand bits.
  - Per core: 16 x 16-bit registers (`R0` reads 0), a 16-bit ALU (`ADD SUB AND OR XOR`, shifts and rotates by 0-15, `NOT SWAP BREV BREVB PAR`, register or 11-bit immediate operand), `LDI` with a 16-bit constant, 4-deep return stack, serial unit.
- **Cycle-exact timing:**
  - One instruction per clock. Every jump-type instruction takes exactly 2 clocks, **taken or not**, so timing never depends on data. Both sides of a branch cost the same, and a program can count its timing exactly.
  - Branches carry a 9-bit target: `BR` (register or immediate compare), `BRBIT`, `DJNZ`. In v2 a conditional jump needed an `LDI` of the target and a register.
  - `DELAY` (1-65536 cycles) and `WAIT` (stall until the pins match a register or immediate pattern, optionally giving up after a number of bit periods).
  - Pipeline: the SRAM registers the fetch address, an instruction register holds the word and its decoded control flags, then execute. There is no branch prediction, because it would make timing depend on history.
- **Side-set:** every instruction can also set 2 consecutive pins in the same cycle (SPI SCK + CS, I2C SCL + SDA, USB D+/D-, SWD SWCLK + SWDIO).
- **Data memory:** 2 KB (one 1024 x 16 dual-port SRAM) shared by both cores, one port each, so the cores never wait for each other. `LOAD`/`STORE` read and write a byte or a 16-bit word at `base + Ra`, so one register reaches all 2048 bytes. Two writes to one word in a cycle are merged (different bytes) or won by core 0 (same byte); a read of a word the other core is writing in the same cycle is moved to the writing port, so it returns the new word. Each core can be kept from writing any 512-byte quarter. The host uses idle port cycles.
- **Code as data:** `CSTORE` writes two 16-bit registers as an instruction word into either core's memory, so programs can build code and protocols can be hot-swapped.
- **Mailboxes:** a 2-deep queue of 16-bit messages each way between the cores. A `SEND` at cycle t lets a waiting `RECV` finish at t + 1, so two cores stay cycle-exact with each other.
- **Pins:** 20 pins for programs, in three 8-bit groups (`uio` bidirectional, `uo` outputs, `ui` inputs).
  - `OUT_I` gives every selected pin its own immediate bit; the mode decides what the core's other pins do: hold, drive 0, or release. "Release" makes open-drain buses possible without special hardware.
  - Every pin is free after reset or owned by one core. `PINOWN` claims free pins and frees the core's own; nothing moves automatically. Writes to pins a core does not own are skipped and set a sticky fault flag.
- **Serial unit:** the one piece of protocol-flavoured hardware. It shifts 1-16 bits in or out at a programmable rate (`RATE`, 1-65536 clocks per bit), LSB or MSB first, with an optional clock on any pin in SPI modes 0-3.
- **Host port:** an SPI target on 4 pins replaces v2's pin loader and debug view. It loads both memories, writes config, halts, runs and restarts each core, and reads a core's PC and registers (`PEEK`) and the data memory. The host never stalls a core: where it shares a port with a core, the core wins, and reads report with wait bytes when the data is ready.
- **Deferred, but encoded now:** `READ_IMEM`, a `DBG` view, host FIFOs, `STEP`, `IRQ`, `JMPR`, `BRQ` and data-memory write protection each have their opcode or command, config register and RTL hook reserved, so adding one later fills it in without re-encoding.
- **Helpers, also reserved now:** a CRC unit per core (CRC5 to CRC32, optionally fed by every serial bit) and line coding in the serial unit (NRZI, bit stuffing, Manchester, differential output, gapless chaining). They are what make the stretch goals reachable: low-speed USB receive and 10BASE-T Ethernet.
- **Why 16-bit registers:** **[you]** (for example: `RATE`, `DELAY`-style counts, CRC16 and 16-bit transfers each fit one register, `CSTORE` needs two registers instead of four, and one register addresses all of data memory).

### Design decisions worth explaining

| Decision | Why | Cost / trade-off |
|---|---|---|
| Hardware shift, firmware framing | Start/stop bits, chip-select and ACK handling stay in software, so any framing works | A program has a few more instructions |
| Jumps always 2 cycles | Timing never depends on data or history | A not-taken branch costs a wasted cycle |
| Second core instead of full-duplex hardware | Any pair of protocols runs at once (UART RX + TX, USB line coder + packet builder) | Area; a mailbox protocol between programs |
| Memory controller never stalls | One core's timing can't depend on the other's program | Forwarding logic for read-during-write; a dropped write instead of a wait |
| `IN_S` samples mid-bit | Correct for UART and for SPI mode 0 at once | Needs N ≥ 6 for receive (sync lag) |
| I2C, 1-Wire, SWD, PS/2, USB in firmware | Open-drain plus `WAIT` covers them; saves area and timing | Slower than dedicated hardware |
| `IN_S` clocks the pin below the data pin, `OUT_S` the pin above | Gives standard 4-wire SPI (MOSI, SCK, MISO share one clock) | 3-wire SPI needs two pins tied together |
| Start halted after reset | SRAM powers up random | Host must load before running, which it would anyway |
| Host port on 4 fixed pins (v3) | Programs keep the other 20 pins, and the host can load and read while cores run | SCK limited to f_clk / 6, since no logic is clocked by SCK |
| One instruction SRAM per core (v3) | Port B takes host and `CSTORE` writes without costing a fetch | Area: two macros instead of one shared one |
| Pins free after reset, no automatic takeover (v3) | Halting a core to debug it never moves its pins; a running core never loses one | Programs claim pins with `PINOWN` (or the host assigns them) |
| Write buffers in the data memory (v3) | A read during the other core's write to the same word must return defined bytes | Two entries per port and a formal proof |
| Registered outputs and decode | The output-pin and memory-read paths failed at 60 MHz in early runs | One cycle of latency on pins and debug view |

**[you]** A decision you changed your mind on, and why (for example flip-flop memory vs SRAM, the pipeline, or the 16-bit ISA that became 32-bit in v3).

## 3. Protocols shown

> Word counts and programs are v2's. They are re-measured as the examples are ported (build step 6); expect the larger ones to shrink by about a third with immediate branches, side-set and `DJNZ`. Add the three v3-only demos: USB packets from the host through data memory, a hot-swap with `CSTORE`, an I2C target.

| Protocol | Program | Words | Speed | What it shows |
|---|---|---|---|---|
| UART TX | `test_program.asm` | 11 | 115200 baud | Serial unit + firmware start/stop bits, cycle-counted |
| UART echo | `uart_echo.asm` | 15 | 115200 baud | `WAIT` for the start bit, mid-bit sampling, tolerates ±2 % baud error |
| UART bridge | `uart_full_duplex_rx/tx.asm` | 11 + 11 | 115200 baud | Two cores and the mailbox: receive and transmit at once |
| SPI 4-wire | `spi_4wire.asm` | 12 | 7.5 MHz | Hardware clock side-set, MSB first, chip-select in firmware |
| SPI 3-wire | `spi_read.asm` | 16 | 7.5 MHz | Line turnaround: releasing the data pin for the reply |
| SPI modes 0-3 | `spi_modes.asm` | 54 | firmware clock | Any clock polarity and phase, full duplex |
| I2C | `i2c_rw.asm` | 98 | ~375 kHz | Open-drain via release, clock stretching via `WAIT`, ACK/NACK, subroutines |
| PS/2 | `ps2_rx.asm` | 43 | device clock | `WAIT` does all timing; parity and framing checks; results logged with `STORE` |
| SWD | `swd_read.asm` | 71 | firmware clock | Arm debug: turnarounds both ways, ACK, parity |
| Low-speed USB TX | `usb_ls_tx.asm` + `usb_ls_packet.asm` | 43 + 62 | 1.5 Mbit/s | NRZI, bit stuffing, CRC16 split over two cores; 40 cycles on every path |
| WS2812 | `ws2812.asm` | 47 | 800 kHz | 75 cycles on every bit path; colours read from a table with `LOAD` |
| 1-Wire | `onewire_rom.asm` | 75 | standard speed | Reset, presence, Read ROM; open-drain; stops when no device answers |
| DS18B20 | `ds18b20_temp.asm` | 84 | standard speed | A real sensor: conversion polled to the end, scratchpad read, CRC and °C on the host |
| Upper-case echo | `uart_full_duplex_rx.asm` + `uart_upper_tx.asm` | 11 + 18 | 115200 baud | One core receives while the other processes and answers |
| NEC IR | `nec_ir.asm` | 73 | 562.5 µs units | Pulse-width decoding with checks, repeat codes and noise ignored |

None of the protocols after SPI use protocol hardware: they are written entirely in the ISA. That is the strongest evidence for the flexibility claim.

**[you]** Which one surprised you, or was hardest to fit into the cycle budget.

## 4. Verification

### Approach

> v3 keeps this approach and adds a verification gate on every build step (directed tests, a place in the random test, formal properties where the spec asks, a mutation run with survivors explained) and a functional coverage report (instruction x condition x stall, every host command, every memory conflict case). Describe both here once they exist.

- **Pins only.** Every test drives and observes the chip only through its 24 pins, the way the real host does, with no internal signal names. So the same tests run on the RTL and on the gate-level netlist, where internal names no longer exist.
- **The host models the other device.** Tests don't check that "the shift register held the right value". They model a real receiver or sender and check what it sees:
  - a UART receiver that checks every edge to within 2 % of a bit, and a sender running 2 % fast and 2 % slow;
  - SPI slaves for all four modes that sample only on the right edge;
  - an I2C bus with pull-ups and a clock-stretching slave, checking SDA never changes while SCL is high and the fast-mode timing;
  - a USB decoder that undoes NRZI and stuffing on the 40-cycle grid and checks the CRC;
  - an SWD target that fails the test if the chip drives SWDIO during the target's turn;
  - a 1-Wire device with a real ROM code and CRC, an NEC remote, a WS2812 that measures every pulse.
- **Constrained-random programs** on both cores at once: random ALU ops, branches, calls, `LOAD`/`STORE`, shifts and pin writes, compared with a Python model on every register, every pin and the exact cycle count.
- **Formal checks** (SymbiYosys): the mailbox is proved correct for every reachable state against a reference queue; the memory wrapper (forwarding, write priority) is checked for 12 cycles from any state in both builds; the core's control flow is checked for 20 cycles against an independent model with any instruction stream and any HALT timing: every instruction runs exactly once, from the right address, with exactly the documented bubbles after jumps, `STORE` and `LOAD`, and nothing happens while halted. The formal checks run in CI.
- **The real host script** (`flexpio_host.py`, which runs on the demo board) is tested against the simulated chip through a fake board.
- **Every test was checked against broken designs (mutation testing).** A test that passes on a broken chip proves nothing. Each test was run against deliberately broken copies of the RTL or program, and had to fail:

| Test | Broken copies it caught |
|---|---|
| Serial | sampling at count 0, no done cycle, no MSB alignment, halt not freezing, busy bit missing |
| UART TX | bit order swapped, `RATE` off by one (2 % edge error), 7 data bits |
| UART RX | sampling at count 0, start-bit delay too short (only the ±2 % bytes catch these) |
| SPI | no clock during `IN_S`, sampling at count 0, `IN_S` driving the data pin, missing turnaround release |
| I2C | no clock-stretch `WAIT`, driving instead of releasing, RTL mode Z driving high |
| USB | bit period off by one, no stuffing, short EOP, wrong CRC polynomial, CRC not inverted |
| Random programs | `<` as `<=`, `>=` as `>`, `SUB` operands swapped, `OR` as `XOR` |
| Mailbox / memory formal | 3 of 3 planted bugs each |
| USB device (control read) | no token CRC5 check, no data CRC16 check, no DATA0/DATA1 toggle, answering too early (DELAY 10) or too late, ignoring wLength, no address check (7 of 7; one equivalent mutant found and its redundant instruction removed) |
| 10BASE-T transmit | FCS not complemented, FCS halves swapped, CRC bit order, 6-byte preamble, 11 Mbit/s, no chaining (gaps), TP_IDL too short / too long / missing, 5-clock link pulse, last byte dropped (11 of 11) |

### What verification found
- **A test that could not fail.** While halted, the decoder sees the loader's address, not the instruction at the PC. So the first "halt must not repeat side effects" test passed even with the halt gating removed. Mutation testing showed it.
- **A wrong hand-assembled word:** `9720` (XOR) where `9F20` (NOT) was intended. The assembler's self-check exposed it.
- **A bug in an example program:** the NEC decoder checked for a repeat code too early; its test caught it.
- **Design bugs found in review or by tests:**
  - side effects repeating while halted;
  - a multiple-driver bug on the pins;
  - `IN_S` results never being written to the register file;
  - the DELAY count restarting on halt.

  **[you]** List the ones you remember fixing, with what the symptom was.
- **A hang instead of a failure.** An old test once waited forever for edges on the wrong pin. All waits now have limits, so a broken design fails in seconds.

### Gate level
The cocotb tests run on the routed netlist (with the SRAM's behavioural model) in CI after every hardening run. On the tapeout candidate all 44 tests pass at gate level, the same 44 that pass on the RTL (run 48835312982).

## 5. Physical design

| | v3 (`main`, build `257c558`, GDS run 49400241905) | v2 (`2953161`) |
|---|---|---|
| Area | 8x4 tiles, 68.1 % utilisation with the macros, 48.8 % standard cells | 8x4 tiles, 17.3 % |
| Memory | three IHP dual-port SRAM macros: 512 x 32 per core, 1024 x 16 shared data memory (2 KB) | one 512 x 16 |
| Standard cells | 25,688 (2,304 flip-flops) | 8,477 |
| Clock | 60 MHz (16.7 ns) | 60 MHz |
| Worst setup slack (slow corner, 1.08 V, 125 °C) | +1.51 ns | +4.47 ns |
| Worst hold slack (fast corner) | +0.11 ns | +0.06 ns |
| Power (typical) | 10.5 mW | 6.4 mW |
| DRC / LVS / antenna / precheck | clean / match / 0 nets / pass | clean / match / — / pass |
| Open warnings | 20 max slew, 16 max capacitance, 152 max fanout | |

The slacks come from the flow's sign-off timing analysis after routing, which uses the routed netlist and the parasitics extracted from the layout, at three corners. Every check includes the template's 0.25 ns clock uncertainty and a ±5 % derate. `main`'s later commits change only docs and config comments; GDS run 49674804491 on `e9a4315` rebuilt the same layout with the same numbers.

The open warnings are reported, not hidden:
- **Max slew (20):**
  - 18 are on SRAM macro inputs. 12 are on the data memory, whose pins sit on its top edge, far from the cores. The other 6 are on core 1's instruction memory. The worst is 1.84 ns, against the macro library's 0.595 ns limit.
  - 2 are pins on one internal net, at up to 2.89 ns against the cells' 2.51 ns.
  - The timing analysis uses the real slews, and every path meets setup and hold at all three corners.
- **Max capacitance (16):** all on SRAM macro outputs. The library allows only 0.064 pF there, and each output drives several gates. The timing analysis includes the load.
- **Max fanout (152):** all are clock-tree leaf buffers, driving 10-19 flip-flops against a limit of 8. Clock-tree synthesis sizes them for its own skew targets, and hold is met.

### Floorplan
The three macros take about a third of the die, and in one row they would be wider than it. That made the floorplan v3's riskiest part, so it was the first build (step 0). The two instruction memories went along the bottom. The data memory took four placements before routing closed: top centre, top left above core 0's memory, top centre again for the 2 KB version, and finally top right above core 1's memory. Each placement left a narrow gap between macros, which cells could fill but not route out of. A keep-out over that gap fixed it. The power stripes are extended around the macros with the project's own `odb_sram_stripes.py`, adapted from v2.

### Routing
Routing needed four flow settings, each commented and reversible in `src/config.json`:
- **Global-router reserve 0.15 instead of 0.3.** With every v3 feature, global routing overflowed 2,412 times at 0.3, 9 at 0.15 and 0 at 0.10. Most of the overflow was short nets above the data memory being forced across the macro. Detailed routing still uses the real tracks, and DRC is clean. 0.10 was rejected: its detailed routing ran past GitHub's 6-hour job limit.
- **Clock nets on Metal3/Metal4 only.** The main clock route had run along Metal2 through the busiest area, where most of the remaining detailed-routing violations were.
- **A 25 µm halo around the SRAM macros**, which keeps cells away from the macros' pin edges.
- **Stronger antenna repair** (10 iterations, 30 % margin), described below.

Until 2026-12-12 OpenROAD ran on one thread (the thread count was unset). The build now uses 4 threads: each detailed-routing pass is about 30 % faster, and the same design's GDS job went from about 6 h 45 min to 2 h 40 min with identical results.

### Antennas: 5, then 2, then 0
An antenna violation is a long wire, built up during manufacturing, that is connected only to a transistor gate and can collect enough charge to damage it. The SRAM macros' input pins are such gates.
- **5 nets:** the first full v3 builds left five Metal3 nets into instruction-memory pins over the limit (ratios 1.24 to 1.84), even after diode insertion.
- **2 nets:** with 10 antenna-repair iterations and a 30 % margin, two nets were left: `B_DIN[19]` and `B_DIN[29]` of core 0's instruction memory, at 1.82 and 1.72. The keep-out over the gap above that memory had no cell rows, so the repair could only place its diodes far from the pins.
- **0 nets:**
  - The keep-out now starts two cell rows higher (y 257.04), leaving a strip of rows right above the memory.
  - A project flow step (`librelane_plugin_pin_diodes.py`, `odb_pin_diodes.py`, config `PIN_DIODES`) puts one antenna diode on each of those two nets, just above its pin, before antenna repair runs.
  - Both the net names and the keep-out's edge fit this exact layout. After any RTL or floorplan change, the antenna count has to be checked again.

### Hold margin and the SRAM bound
The PDK has the SRAM's fast-corner library only at -55 °C, and the flow uses it for the -40 °C corner. A report-only step in every GDS build (`tools/sta/macro_pins.tcl`) bounds this with the SRAM's typical library, whose hold requirements are larger. Hold into the SRAM pins is +0.258 ns at the fast corner and +0.151 ns in that bound.

Two ways to buy hold margin were tried:
- **Raising the flow-wide hold margin from 0.1 to 0.2:** hold went from +0.07 to +0.13 ns, but setup fell from +1.68 to +0.93 ns, because the repair pads paths that the setup-critical ones share. It was not adopted.
- **Splitting the timing constraints, which was adopted:** place and route reads `src/pnr.sdc`, which scales only the SRAM hold checks by 1.8, so hold repair also covers the typical-library bound. Sign-off reads `src/signoff.sdc`, LibreLane's generic constraints unchanged. One side effect: the SDC a build writes out comes from place and route. STA re-run from it shows slightly smaller, pessimistic hold slack at the SRAM pins than sign-off does.

### Setup slack, from v1 to v3
- **v1** met timing at 50 MHz, but paths ending at output pins would fail at 60 MHz, because Tiny Tapeout assumes 4 ns of external delay. Registering the outputs fixed that.
- **v1** kept its program in flip-flops (2,048 of its 2,293 flops). **v2** moved it to an SRAM macro: four times the memory for less area. The macro's slow read output then landed on the decode path.
- **An instruction register with registered decode flags** took the SRAM output off the execute path. Slack went from -0.02 ns (first SRAM run, `eb2e806`) to +5.25 ns (`9497cf7`), and stayed between +3.9 and +5.3 ns as v2's features were added.
- **v2 hold:** raising the flow's hold margin padded a path that the setup-critical next-PC path also uses, so the margin was tuned by hand.
- **v3** doubled the instruction width, added the host port, the shared data memory, the CRC unit and the line-coding helpers. That brought setup slack to +1.50 ns on the first complete build.
  - A trial RTL change pre-decoded the register-file read addresses and the ALU immediate select from the fetched instruction. That reached +2.35 ns, but only routed with the 0.10 reserve, and its detailed routing then stalled near 100 violations past the 6-hour limit. The tapeout build leaves it out.
  - The final build is at +1.51 ns, short of the project's own +3 ns target. It meets the 60 MHz clock, with 0.25 ns of uncertainty and a 5 % derate already included.

## 6. Limits and future work
- `IN_S` is limited to 10 Mbit/s by the input synchronisers.
- USB: low-speed only (1.5 Mbit/s); full speed (12 Mbit/s) is above the 10 Mbit/s input limit.
- The SRAMs have no reset, so the host must load a program after power-up. This is by design.
- The host port runs at most f_clk / 6 (about 1 MB/s at 60 MHz).
- More cores: the mailbox, pin owners, `CSTORE` and host commands already take a 3-bit core number and the RTL is parameterised by `NUM_CORES`; the limit is area (one 512 x 32 SRAM per core).
- Stretch goals: a low-speed USB device answering a full control transfer (GET_DESCRIPTOR) and 10BASE-T transmit (up to 1514-byte frames from the 2 KB data memory, FCS by the CRC unit, link pulses) are shown in simulation against host and receiver models. Not done: 10BASE-T receive, and USB enumeration on a real PC. 10BASE-T on silicon also needs a ±100 ppm clock, which depends on the board's clock source.
- Not yet tried on hardware: the board bring-up script (`tools/board/bringup.py`) has run only in simulation.
- Same-word read-during-write in the data memory relies on the SRAM returning the newly written word when a port reads and writes together. The IHP behavioural model does this, and every simulation and formal check uses that model, but no datasheet statement was found: it is an assumption about the silicon. If it is wrong, only a core reading the exact word the other core writes in the same cycle is affected.

## 7. Use of AI tools

**[you]** Rewrite this in your own words; the log in `docs/design-notes.md` has every entry.

- **Before 2026-10-31: Gemini,** for concepts and scaffolding.
- **The ISA rewrite and core RTL:** written by me.
- **From 2026-11-29: Claude (Claude Code)** as tutor and reviewer. It:
  - explained concepts as they came up;
  - reviewed my RTL and pointed out bugs, which I fixed;
  - wrote most testbenches, the cocotb tests, the formal checks, the example programs and documentation drafts (including this one);
  - wrote some RTL, listed in the log: early small pieces, and later `LOAD` (with its auto-increment), the shift ops and the `WAIT` timeout.
- **Design decisions:** I made them, and Claude proposed options. Each contribution is dated in the AI-use log.
