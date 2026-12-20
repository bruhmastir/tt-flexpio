# FlexPIO write-up

> How this document was written: drafted by Claude (Claude Code) at the user's request, from the project record: `docs/design-notes.md` (the decision lists, the build log and the AI-use record), the review rounds and the git history. Section 7 says who did what. Numbers are from the tapeout build: GDS run 49400241905 on commit `257c558`, which `main` contains.

## 1. The idea

Most protocol chips hard-wire one protocol. FlexPIO hard-wires **timing and pins** instead, and leaves the protocol to software.
It is a small processor with two cores whose only job is to move pins at exact clock cycles. A short program decides whether the chip is a UART,
an SPI master, an I2C master, a USB device, a 10BASE-T transmitter, an infrared decoder, or something nobody has thought of yet. The host loads programs and data through an SPI host port after fabrication, while the cores run: a core's protocol can be swapped without stopping the other core, and a payload can be handed to a running program without reloading anything.

The judging puts flexibility first, so the design question was not "how do we build a good UART" but
"what is the smallest set of instructions that makes every protocol easy?"

**Why this approach.** The alternative was the usual one: a set of hard-wired protocol blocks (UART, SPI, I2C) behind a register interface. That shows the required protocols quickly but makes every further protocol a new block, so it scores poorly on the first judging criterion. We chose the opposite split: one piece of protocol-flavoured hardware, a serial shifter that every byte-oriented protocol needs at speed, and everything else (framing, chip-select, ACKs, open-drain buses, turnarounds) in firmware with exact cycle timing. The record of how we got there:
- An earlier design was worked out with Gemini's help for concepts and scaffolding (before 2026-10-31). It was replaced by a rewrite around a new 16-bit ISA (2026-10-31 to 11-02), designed in a shared instruction sheet; that rewrite became v1, a single core with its program in flip-flops.
- v2 (2026-12-03 to 12-06) added a second core, the mailboxes between the cores, a two-stage pipeline and an SRAM for programs.
- A judge-style review of v2 against the challenge rules (2026-12-07) found that programs could use only 8 of the 24 pins, the host could not move data without halting a core or reloading a program, the 16-bit words had no room for an immediate branch target, and the design used 17.3 % of the area. v3 answers each point: 32-bit instructions, a host port, one instruction SRAM per core and a separate 2 KB data memory. The 18 decisions behind v3 are listed in `docs/design-notes.md`; v2 stays tagged (`v2-dual-core`) as the fallback.

## 2. Architecture

- **Two cores, 60 MHz.** Each core has its own 512 x 32 dual-port SRAM for instructions: port A fetches, port B takes writes from the host and from `CSTORE` without ever costing a fetch.
  - 32-bit instructions: 6-bit opcode, 3 side-set bits, 23 operand bits.
  - Per core: 16 x 16-bit registers (`R0` reads 0), a 16-bit ALU (`ADD SUB AND OR XOR`, shifts and rotates by 0-15, `NOT SWAP BREV BREVB PAR`, register or 11-bit immediate operand), `LDI` with a 16-bit constant, 4-deep return stack, serial unit.
- **Cycle-exact timing:**
  - One instruction per clock. Every jump-type instruction takes exactly 2 clocks, **taken or not**, so timing never depends on data. Both sides of a branch cost the same, and a program can count its timing exactly.
  - Branches carry a 9-bit target: `BR` (register or immediate compare), `BRBIT`, `DJNZ`, `BRQ` (a queue condition), and `JMPR` jumps through a table. In v2 a conditional jump needed an `LDI` of the target and a register.
  - `DELAY` (1-65536 cycles) and `WAIT` (stall until the pins match a register or immediate pattern, optionally giving up after a number of bit periods).
  - Pipeline: the SRAM registers the fetch address, an instruction register holds the word and its decoded control flags, then execute. There is no branch prediction, because it would make timing depend on history.
- **Side-set:** every instruction can also set 2 consecutive pins in the same cycle (SPI SCK + CS, I2C SCL + SDA, USB D+/D-, SWD SWCLK + SWDIO).
- **Data memory:** 2 KB (one 1024 x 16 dual-port SRAM) shared by both cores, one port each, so the cores never wait for each other. `LOAD`/`STORE` read and write a byte or a 16-bit word at `base + Ra`, so one register reaches all 2048 bytes. Two writes to one word in a cycle are merged (different bytes) or won by core 0 (same byte); a read of a word the other core is writing in the same cycle is moved to the writing port, so it returns the new word. Each core can be kept from writing any 512-byte quarter. The host uses idle port cycles.
- **Code as data:** `CSTORE` writes two 16-bit registers as an instruction word into either core's memory, so programs can build code and protocols can be hot-swapped.
- **Mailboxes:** a 2-deep queue of 16-bit messages each way between the cores. A `SEND` at cycle t lets a waiting `RECV` finish at t + 1, so two cores stay cycle-exact with each other.
- **Pins:** 20 pins for programs, in three 8-bit groups (`uio` bidirectional, `uo` outputs, `ui` inputs).
  - `OUT_I` gives every selected pin its own immediate bit; the mode decides what the core's other pins do: hold, drive 0, or release. "Release" makes open-drain buses possible without special hardware.
  - Every pin is free after reset or owned by one core. `PINOWN` claims free pins and frees the core's own; nothing moves automatically. Writes to pins a core does not own are skipped and set a sticky fault flag.
- **Serial unit:** the one piece of protocol-flavoured hardware. It shifts 1-16 bits in or out at a programmable rate (`RATE`, 1-65536 clocks per bit), LSB or MSB first, with an optional clock on any pin in SPI modes 0-3. `SERMODE` adds line coding: NRZI, bit stuffing, Manchester, a differential output pair, SE0 (end-of-packet) detection, gapless chaining of transfers, and `RESYNC`, which restarts the bit period on every edge so a receiver follows the sender's clock.
- **CRC unit, one per core:** any CRC from 5 to 32 bits (`CRCCFG` sets polynomial, width, start value and bit order), shifted by an instruction or fed by every serial bit, skipping stuffed bits.
- **Host port:** an SPI target on 4 pins replaces v2's pin loader and debug view. It loads and reads back both instruction memories (`READ_IMEM`), reads and writes the data memory and the config registers, halts, single-steps (`STEP`), runs and restarts each core, and reads a core's PC and registers (`PEEK`, `DBG`). Each core also has an 8-byte FIFO from the host and one to the host (`PULL`, `PUSH`, `FSTAT`) and an `IRQ` flag. The host never stalls a core: where it shares a port with a core, the core wins, and reads report with wait bytes when the data is ready.
- **Why 16-bit registers:** v1 and v2 had 8-bit registers, matching the 8-pin groups. The v3 review (decision 15, 2026-12-07) widened them, because nearly every v3 feature wanted 16 bits: `RATE` and `DELAY`-style counts up to 65536 fit one register, so do CRC16 and 16-bit serial transfers, mailbox messages and `WAIT` timeouts; one register addresses the whole data memory; and `CSTORE` writes a 32-bit word from two registers, which removed a fourth register-file read port (about 300 cells per core). Pins stay in 8-bit groups and use a register's low byte.

### Design decisions worth explaining

| Decision | Why | Cost / trade-off |
|---|---|---|
| Hardware shift, firmware framing | Start/stop bits, chip-select and ACK handling stay in software, so any framing works | A program has a few more instructions |
| Jumps always 2 cycles | Timing never depends on data or history | A not-taken branch costs a wasted cycle |
| Second core instead of full-duplex hardware | Any pair of protocols runs at once (UART RX + TX, USB line coder + packet builder) | Area; a mailbox protocol between programs |
| Memories never stall a core | One core's timing can't depend on the other's program | A same-word read during the other core's write is moved to the writing port; host writes wait for a free port, and a host write still waiting when the next one completes is dropped and flagged (`HOST_OVERRUN`) |
| `IN_S` samples mid-bit | Correct for UART and for SPI mode 0 at once | Needs N ≥ 6 for receive (sync lag) |
| I2C, 1-Wire, SWD, PS/2, USB in firmware | Open-drain plus `WAIT` covers them; saves area and timing | Slower than dedicated hardware |
| `IN_S` clocks the pin below the data pin, `OUT_S` the pin above | Gives standard 4-wire SPI (MOSI, SCK, MISO share one clock) | 3-wire SPI needs two pins tied together |
| Start halted after reset | SRAM powers up random | Host must load before running, which it would anyway |
| Host port on 4 fixed pins | Programs keep the other 20 pins, and the host can load and read while cores run | SCK limited to f_clk / 6, since no logic is clocked by SCK |
| One instruction SRAM per core | Port B takes host and `CSTORE` writes without costing a fetch | Area: two macros instead of one shared one |
| Pins free after reset, no automatic takeover | Halting a core to debug it never moves its pins; a running core never loses one | Programs claim pins with `PINOWN` (or the host assigns them) |
| Same-word read-during-write done on the writing port ("write-through") | A core reading the word the other core writes in that clock gets the new word, with no extra buffers | Relies on the SRAM returning the written word when one port reads and writes together: IHP's behavioural model does, the datasheet does not say (section 6) |
| Registered outputs and decode | The output-pin and memory-read paths failed at 60 MHz in early runs | One cycle of latency on pins |

**Decisions we changed.** The record shows several decisions reversed once the evidence came in:
- **Program memory in flip-flops, then SRAM.** v1 kept its program in flip-flops: 2,048 of its 2,293 flops. v2 moved to an IHP SRAM macro, four times the memory for less area. The cost showed up in the first SRAM run: the macro's slow read output landed on the decode path and setup failed by 0.02 ns. The fix was another pipeline stage (an instruction register with registered decode flags), which brought setup to +5.25 ns.
- **16-bit instructions, then 32-bit.** The 16-bit ISA had no room for a branch target inside a conditional branch, a value per pin in `OUT_I`, or side-set. Rather than squeeze them in, v3 doubled the word; the instruction SRAMs became 512 x 32.
- **8-bit registers, then 16-bit** (above).
- **1 KB data memory, then 2 KB.** The v3 spec had a 512 x 16 data memory. The memory size became a parameter (2026-12-07), a 2 KB trial was routed next to it, and the 2 KB build became the base on 2026-12-09. A 1514-byte Ethernet frame needs it. It cost a floorplan change: at the top left the bigger macro left a 98 µm window for all left-right traffic and global routing overflowed 4,368 times. After trials at the top centre and the top right, the layout that routed puts the data memory at the bottom left and stacks the two instruction memories on the right.
- **Four-register `CSTORE`, then two.** First `CSTORE` took four freely chosen 8-bit registers (decision 12, accepting a fourth read port); with 16-bit registers it takes two.
- **"Claim a halted core's pins", then a FREE owner state.** Pins now never move on their own (decision 13), so a debugger halting a core cannot change what the pins do.
- **Write buffers, then the writing port.** The v3 spec planned two write buffers per data-memory port, with a formal proof, so a read during the other core's write returns defined bytes. As built, that read is moved onto the writing port instead: no buffers, and the formal check (`formal/dmem.sby`) checks the new behaviour.

## 3. Protocols shown

Word counts are from assembling each program with `test/assembling/assembler.py` (one 32-bit word per instruction). Every program runs in a cocotb test against a model of the other device.

| Protocol | Program | Words | Speed | What it shows |
|---|---|---|---|---|
| UART TX | `test_program.asm` | 10 | 115200 baud | Serial unit + firmware start/stop bits, cycle-counted |
| UART echo | `uart_echo.asm` | 15 | 115200 baud | `WAIT` for the start bit, mid-bit sampling, tolerates ±2 % baud error |
| UART TX of host data | `uart_tx_host.asm` | 16 | 115200 baud | The host writes new messages into the data memory while the core runs |
| UART bridge | `uart_full_duplex_rx/tx.asm` | 7 + 10 | 115200 baud | Two cores and the mailbox: receive and transmit at once |
| Upper-case echo | `uart_full_duplex_rx.asm` + `uart_upper_tx.asm` | 7 + 16 | 115200 baud | One core receives while the other processes and answers |
| SPI 4-wire | `spi_4wire.asm` | 11 | 7.5 MHz | Hardware clock side-set, MSB first, chip-select in firmware |
| SPI 3-wire | `spi_read.asm` | 15 | 7.5 MHz | Line turnaround: releasing the data pin for the reply |
| SPI modes 0-3 | `spi_modes.asm` | 44 | firmware clock | Any clock polarity and phase, full duplex |
| I2C | `i2c_rw.asm` | 93 | ~375 kHz | Open-drain via release, clock stretching via `WAIT`, ACK/NACK, subroutines |
| PS/2 | `ps2_rx.asm` | 35 | device clock | `WAIT` does all timing; parity and framing checks; results logged with `STORE` |
| SWD | `swd_read.asm` | 66 | firmware clock | Arm debug: turnarounds both ways, ACK, parity |
| WS2812 | `ws2812.asm` | 27 | 800 kHz | 75 cycles on every bit path; colours read from a table with `LOAD` |
| 1-Wire | `onewire_rom.asm` | 57 | standard speed | Reset, presence, Read ROM; open-drain; stops when no device answers |
| DS18B20 | `ds18b20_temp.asm` | 65 | standard speed | A real sensor: conversion polled to the end, scratchpad read, CRC and °C on the host |
| NEC IR | `nec_ir.asm` | 49 | 562.5 µs units | Pulse-width decoding with checks, repeat codes and noise ignored |
| Low-speed USB TX, firmware coding | `usb_ls_tx.asm` + `usb_ls_packet.asm` | 40 + 32 | 1.5 Mbit/s | NRZI, bit stuffing and CRC16 in firmware, split over two cores; 40 cycles on every path |
| Low-speed USB TX, helpers | inline in `test_usb_ls_tx_helpers` | | 1.5 Mbit/s | The same packets from one core: the serial unit does NRZI, stuffing, the D+/D- pair and EOP, the CRC unit does CRC16, the payload comes from the host FIFO |
| Low-speed USB receive, helpers | inline in `test_usb_ls_rx_helpers` | | 1.5 Mbit/s | NRZI decode, unstuffing, SE0 end of packet, CRC check; the sender runs 2.5 % slow and `RESYNC` keeps the sample point inside the bit |
| Low-speed USB device | `usb_ls_device.asm` | 146 | 1.5 Mbit/s | A full control read (SETUP + GET_DESCRIPTOR, three IN stages, status stage, then a second request): token CRC5 and data CRC16 checked, DATA0/DATA1 toggles, every answer 2 to 7.5 bit times after the host's packet; bad packets and other addresses get no answer |
| 10BASE-T transmit | `eth_10bt_tx.asm` | 50 | 10 Mbit/s | Manchester with TD- the complement of TD+, frames up to the 1514-byte maximum from the data memory with no gap, FCS (CRC-32) from the CRC unit, TP_IDL and link pulses |
| Protocol hot-swap | inline in `test_cstore_hot_swap` | | | Core 1 rewrites a word of core 0's running program with `CSTORE` |
| Host patch | inline in `test_host_patches_running_core` | | | The host rewrites a running core's program word through port B; the core never misses a fetch |

None of the protocols after SPI use protocol hardware beyond the serial unit and the CRC unit: they are written entirely in the ISA. That is the strongest evidence for the flexibility claim.

**Which were hardest.** The record points at three:
- **Low-speed USB device** is the largest program (146 words). A device must answer within 7.5 bit times of the host's packet, so CRC5 and CRC16 checking, the DATA0/DATA1 toggle and the address check all have to finish inside that window. Its mutation run found an equivalent mutant: an instruction whose removal changed nothing, which turned out to be redundant and was deleted.
- **Firmware USB transmit and WS2812** need equal-length paths: every branch of the bit loop takes exactly 40 cycles (USB) or 75 cycles (WS2812), so a bit's timing never depends on its value. This is what the 2-cycle-always jumps are for.
- **10BASE-T** runs at 6 clocks per bit at 60 MHz, which leaves no time to start each byte in firmware. It needed the serial unit's gapless chaining; the test fails on a single missing clock between bytes.

The UART bridge found a bug in its own program during development: on a slow sender the receiver re-armed on the last data bit; the ±2 % sender in the test caught it.

## 4. Verification

### Approach

Every v3 build step had a verification gate (decision 18): directed tests, a place in the random test, formal properties where the spec asked for them, and a mutation run with every survivor explained. The gates produced two reports, both finished:
- **Functional coverage** (`verif/coverage.md`, generated by `tools/coverage.py` from a monitor bound into the RTL): 140 of 140 points covered by the 63 tests: every instruction on both cores, instructions under each stall and condition, every host command, every memory and port conflict case.
- **Mutation testing** (`verif/mutation.md`, `tools/mutate.py`): 54 deliberate bugs in the v3 additions (CRC unit, line coding, chaining and resync, host FIFOs and IRQ, write protection, and the three review fixes). 50 are caught by a simulation test and one more by a formal check; the three left are explained in the report, and none is a behaviour a program can see.

How the tests work:
- **Pins first.** The tests drive and observe the chip through its 24 pins, the way the real host does. So the same tests run on the RTL and on the gate-level netlist, where internal names no longer exist. One exception: `test/test_verif.py` also watches a few internal RTL signals, to prove that a race it set up (for example the same-clock cross read of one data-memory word) really happened. Those extra checks run on the RTL only; on the gate-level netlist the same tests still run and check the pins.
- **The host models the other device.** Tests don't check that "the shift register held the right value". They model a real receiver or sender and check what it sees:
  - a UART receiver that checks every edge to within 2 % of a bit, and a sender running 2 % fast and 2 % slow;
  - SPI slaves for all four modes that sample only on the right edge;
  - an I2C bus with pull-ups and a clock-stretching slave, checking SDA never changes while SCL is high and the fast-mode timing;
  - a USB host that decodes NRZI and stuffing, checks CRC5/CRC16 and the turnaround time, and sends corrupted packets;
  - a 10BASE-T receiver that checks every bit cell, the preamble, the FCS, TP_IDL and the link pulses;
  - an SWD target that fails the test if the chip drives SWDIO during the target's turn;
  - a 1-Wire device with a real ROM code and CRC, an NEC remote, a WS2812 that measures every pulse.
- **Constrained-random programs** on both cores at once: random ALU ops, branches, calls, `LOAD`/`STORE`, shifts and pin writes, compared with a Python model on every register, every pin and the exact cycle count.
- **Formal checks** (SymbiYosys, run in CI):
  - `mailbox.sby`: the mailbox against a reference queue, proved for every reachable state;
  - `host_flags.sby`: the sticky flags in the host port, proved for every reachable state (an event in the clock the host clears the flags still sets its flag);
  - `dmem.sby`: the shared data memory against a reference byte for any core and host requests, 16 cycles from reset: no write lost, every read returns the right value, the collision flag exactly when both cores write one byte;
  - `imem.sby`: each instruction memory, 12 cycles: every fetch returns the word as written, including a write in the same cycle, and the port B priority;
  - `core.sby`: the core's control flow against an independent model, 18 cycles, for any instruction stream and any HALT and RESTART timing: every instruction runs exactly once, from the right address, with exactly the documented bubbles, and nothing happens while halted.
- **The real host script** (`flexpio_host.py`, written for the demo board) is tested against the simulated chip through a fake board.
- **Every test was checked against broken designs.** A test that passes on a broken chip proves nothing. Beyond the v3 mutation report, each test was run against deliberately broken copies of the RTL or program when it was written, and had to fail:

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
- **A test that could not fail.** While halted, v1's decoder saw the loader's address, not the instruction at the PC. So the first "halt must not repeat side effects" test passed even with the halt gating removed. Mutation testing showed it.
- **A wrong hand-assembled word:** `9720` (XOR) where `9F20` (NOT) was intended. The assembler's self-check exposed it.
- **A bug in an example program:** the NEC decoder checked for a repeat code too early; its test caught it.
- **Design bugs, each with the symptom that exposed it** (from the review and build log):
  - side effects repeating while halted: a non-idempotent `ADD R5, R5, R1` ran again on resume;
  - a multiple-driver bug on the pins, found in review of the top level;
  - `IN_S` results never reaching the register file: the decoder still blocked the register write;
  - `DELAY` restarting after a halt and resume: the delay took longer than written;
  - in the v2 pipeline, found by tracing simulations: taken conditional jumps not counted as jumps, the memory read disabled while halted in a stall, the loader's word executing on the cycle HALT fell, and a resume during a bubble repeating the jump;
  - a bug in the first-start handover of the memory port from the loader to the core, found by tracing when the instruction register was added;
  - three behaviours found in the v3 review and fixed (2026-12-12): `BRQ ROOM` to a core with no queue was always taken; a sticky flag set in the same clock as the host's clear was lost; and a CRC bit fed by the serial unit was dropped while a `CRC` instruction was shifting. Each has a check that fails on the old RTL (`test_jmpr_brq`, `formal/host_flags.sby`, `test_crc_feed_overlap`).
- **A hang instead of a failure.** An old test once waited forever for edges on the wrong pin. All waits now have limits, so a broken design fails in seconds.

### Gate level
The cocotb tests run on the routed netlist (with the SRAM's behavioural model) in CI after every hardening run. On the tapeout build all 63 tests pass at gate level, the same 63 that pass on the RTL (run 49400241905).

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
The three macros take about a third of the die, and in one row they would be wider than it. That made the floorplan v3's riskiest part, so it was the first build (step 0), with an early timing run of the `LOAD` path. The 1 KB version put the two instruction memories along the bottom and the data memory at the top, first in the centre, then at the top left above core 0's memory. The 2 KB data memory needed more: at the top left it left a 98 µm window for all left-right traffic and global routing overflowed 4,368 times; top centre and top right followed, and the layout that routed has the data memory at the bottom left and the two instruction memories stacked on the right (`9c575ad`). Each placement left a narrow gap between macros, which cells could fill but not route out of; a keep-out over the gap between the stacked instruction memories fixed it. The power stripes are extended around the macros by Tiny Tapeout's `ExtendPowerStripes` step (`librelane_plugin_sram_pdn.py`, `odb_stripes.py`, from the ttihp-cmos5l-sram-example), which replaced v2's `odb_sram_stripes.py`.

### Routing
Routing needed four flow settings, each commented and reversible in `src/config.json`:
- **Global-router reserve 0.15 instead of 0.3.** With every v3 feature, global routing overflowed 2,412 times at 0.3, 9 at 0.15 and 0 at 0.10. Most of the overflow was short nets above the data memory being forced across the macro. Detailed routing still uses the real tracks, and DRC is clean. 0.10 was rejected: it routed the timing pre-decode build once in 267 min (run 48835312982), close to GitHub's 6-hour job limit, and later builds at 0.10 ran past it.
- **Clock nets on Metal3/Metal4 only.** The main clock route had run along Metal2 through the busiest area, where most of the remaining detailed-routing violations were.
- **A 25 µm halo around the SRAM macros**, which keeps cells away from the macros' pin edges.
- **Stronger antenna repair** (10 iterations, 30 % margin), described below.

Until 2026-12-12 OpenROAD ran on one thread (the thread count was unset). The build now uses 4 threads: each detailed-routing pass is about 30 % faster, and the same design's GDS job went from 4 h 26 min to 2 h 40 min with identical results.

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
- Stretch goals: a low-speed USB device answering a full control transfer (GET_DESCRIPTOR) and 10BASE-T transmit are shown in simulation against host and receiver models. Not done: 10BASE-T receive, and USB enumeration on a real PC. 10BASE-T on silicon also needs a ±100 ppm clock, which depends on the board's clock source.
- Nothing has run on hardware yet. The board scripts have run only against the simulated chip: the host library `test/host/flexpio_host.py` through a fake board, and the bring-up script `tools/board/bringup.py` in simulation.
- Same-word read-during-write in the data memory relies on the SRAM returning the newly written word when a port reads and writes together. The IHP behavioural model does this, and every simulation and formal check uses that model, but no datasheet statement was found: it is an assumption about the silicon. If it is wrong, only a core reading the exact word the other core writes in the same cycle is affected; firmware that hands buffers over with the mailbox does not depend on it.
- The antenna fix (pin diodes and the keep-out edge) fits this exact layout: any later RTL or floorplan change must re-check the antenna count.

## 7. Use of AI tools

Two AI tools were used. The numbers below come from the git history (a commit counts as AI-assisted when it carries a `Co-Authored-By: Claude` trailer) and from the dated AI-use record in `docs/design-notes.md`.

- **Gemini (before 2026-10-31):** explanations of concepts and scaffolding for an earlier design, which was then replaced.
- **The rewrite (2026-10-31 to 11-02):** the new 16-bit ISA and its RTL, written by the user. The ISA was designed by the user in a shared sheet.
- **Claude (Claude Code), from 2026-11-29:**
  - **v1 and the first half of v2:** the user wrote most of the RTL (top level, stall logic, loader, debug view, serial unit, the v2 pipeline, the dual-port memory and pin controller, the config registers); Claude explained concepts, reviewed every step and found bugs that the user fixed, and wrote some pieces itself (the jump unit, the CALL/RET program counter, decoder outputs, the pin driver, the registered memory write port). Of the 18 commits touching `src/` up to the `v1-single-core` tag, 7 carry a Claude trailer; between v1 and `v2-dual-core`, 22 of 28.
  - **The rest of v2, from 2026-12-04, and all of v3:** Claude wrote the RTL at the user's request (the second core, mailboxes, write priority, the SRAM integration, the instruction register, paging; then every v3 block: the 32-bit core, host port, data memory, CRC unit, line coding, host FIFOs). Every one of the 66 non-merge commits that touch `src/` since the `v2-dual-core` tag carries a Claude trailer. Of the current RTL in `src/` (18 files, without the SRAM models), 97.9 % of the lines were last changed in a Claude-co-authored commit.
  - **Flow and physical design:** written by Claude: the macro placement and power-stripe setup, the routing trials, the timing fixes, the antenna fix and the SDC split.
  - **Tests, formal checks, examples, tools and docs:** written by Claude: the cocotb tests (61 of the 76 commits touching `test/`), the coverage and mutation tools and reports, all five formal checks (14 of 14 commits), the v3 example programs and assembler (18 of 20 commits), `docs/isa.md` (9 of 9), `docs/info.md` (18 of 20), the README (29 of 37) and this write-up.
- **What the user did:** set the goal and the scope, made the architecture decisions (the 18 v3 decisions in `docs/design-notes.md` and the choices in v1 and v2, for example the 2-deep mailbox queues between the cores, decode in its own pipeline stage, the 3-cycle `STORE`, the FREE pin owner state, 16-bit registers and the 2 KB data memory), approved each step before it merged, and decided what reached the tapeout branch. Claude proposed options and wrote them up; the decisions are dated in the record.
- **Reviews:** a separate Claude session acted as a judge, reviewing the design against the challenge rules in several rounds; its findings were worked through and are in the log.
- **This write-up:** drafted by Claude at the user's request, from the record.
