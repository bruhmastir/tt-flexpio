![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg) ![](../../workflows/fpga/badge.svg)

# FlexPIO: a programmable protocol-emulator core

FlexPIO is a small programmable I/O processor for **Tiny Tapeout on IHP 130 nm CMOS5L**, built for the Jane Street [protocol-emulator ASIC challenge](https://blog.janestreet.com/protocol-emulator-asic-competition/). Instead of hard-wiring one protocol, the chip runs short programs that drive and sample its pins with cycle-exact timing, so the same silicon can speak UART, SPI, I2C, USB or a custom protocol, chosen **after fabrication** by loading a different program.

> **Status (2026-12-15): v3 is built.** The tapeout branch is `main`: every v3 feature below, routed at 60 MHz with setup slack +1.51 ns at the slow corner and hold slack +0.11 ns at the fast corner, DRC and LVS clean, no antenna violations, Tiny Tapeout precheck passed, and the cocotb tests passing on the RTL (63) and on the gate-level netlist (63). The open physical warnings (max slew, max capacitance, max fanout) are listed under [Hardening](#hardening). v2 (tag `v2-dual-core`) is the previous design: two cores sharing a 512 x 16 SRAM, GDS at 60 MHz with +4.5 ns setup slack.

## Why v3

In v2, programs could use only 8 of the 24 pins, the host could not move data in or out without halting a core or reloading a program, 16-bit words had no room for an immediate branch target, and the design used about 16 % of the 8x4 area. v3 fixes all four.

## At a glance

| | |
|---|---|
| Process / size | IHP SG13CMOS5L, 8x4 Tiny Tapeout tiles |
| Cores | 2, each with its own registers, PC, return stack, serial unit and instruction memory; mailboxes between them |
| Clock | 60 MHz (`CLOCK_PERIOD` 16.7 ns) |
| Instructions | 32 bits; one per clock, every jump and branch exactly 2 clocks, taken or not |
| Instruction memory | 512 x 32 per core (one dual-port IHP SRAM macro each); writable by the host and by either core (`CSTORE`) while running |
| Data memory | 2 KB (one 1024 x 16 dual-port IHP SRAM macro) shared by both cores (a port each), byte and 16-bit word access, per-core write protection in 512-byte quarters, read and written by the host while the cores run |
| Registers | 16 x 16-bit per core, `R0` reads 0 |
| Pins | 20 for programs: `uio[7:0]` bidirectional, `uo[6:0]` outputs, `ui[4:0]` inputs. Each pin free or owned by one core |
| Side-set | any instruction can also set 2 pins in the same cycle |
| Serial | hardware shift of 1-16 bits, LSB or MSB first, SPI modes 0-3 on any clock pin, bit period 1-65536 clocks |
| Host port | SPI target on 4 pins: load, run, halt, restart, read registers and data memory, write config, without stalling a core |

## How it works

```
                 ui[7:5] CS_N SCK SDI ──► host port ──► uo[7] SDO
                                            │  load, run/halt, PEEK, config
             ┌──────────────────────────────┼───────────────────────────┐
             ▼                              ▼                           ▼
   ┌───────────────────┐        ┌───────────────────┐        ┌───────────────────┐
   │ instr mem 512x32  │◄─CSTORE┤ instr mem 512x32  │        │ data mem 2 KB     │
   │ (core 0, SRAM)    ├CSTORE─►│ (core 1, SRAM)    │        │ (shared, SRAM)    │
   └─────────┬─────────┘        └─────────┬─────────┘        └──┬─────────────┬──┘
             ▼ fetch                      ▼ fetch          port A│        port B│
   ┌───────────────────┐        ┌───────────────────┐           │             │
   │ core 0            │◄─mbox─►│ core 1            │           │             │
   │ IR + decode, ALU, │        │ IR + decode, ALU, │◄──────────┼─────────────┘
   │ 16 regs, stack,   │────────┼───────────────────┼───────────┘ LOAD/STORE
   │ serial, side-set  │        │ serial, side-set  │
   └─────────┬─────────┘        └─────────┬─────────┘
             └──────────┬─────────────────┘
                        ▼
        pin controller (owners, free pins, faults) ──► uio[7:0], uo[6:0]   ◄── ui[4:0]
```

- **Cycle-exact.** One instruction per clock. Every jump-type instruction takes exactly 2 clocks, taken or not, so timing never depends on data, and a program's timing can be counted off its listing.
- **Branches carry their target.** `BR cond, Ra, Rb|#imm, label` replaces v2's `LDI` + `JMPB` (3 cycles and a register) with one 2-cycle instruction. `DJNZ` makes a loop counter one instruction.
- **Side-set.** Clocks and strobes (SPI SCK + CS, I2C SCL + SDA, USB D+ / D-, SWD SWCLK + SWDIO) move into side-set, so most separate pin writes and balancing delays disappear.
- **Per-pin `OUT_I`.** An immediate value and mask give every selected pin its own level in one instruction.
- **Pin ownership.** Every pin is free after reset. `PINOWN` claims free pins and frees the core's own; nothing moves automatically, so a running core never loses a pin. Writes to pins a core does not own are skipped and flagged.
- **Hot-swapping.** The host or the other core writes a new routine into a part of a running core's instruction memory, then the core jumps to it.
- **Host data path.** The host writes a USB payload, a colour table or a packet straight into data memory while both cores run, and a core reads it with `LOAD`. No program is generated or reloaded per packet.
- **The host never stalls a core.** Wherever the host shares a memory port with a core, the core wins and the host waits; reads tell the host with wait bytes when the data is ready.

## Pinout

| Pin | Use |
|---|---|
| `ui[7]` | host port CS_N |
| `ui[6]` | host port SCK (at most f_clk / 6) |
| `ui[5]` | host port SDI |
| `ui[4:0]` | core inputs |
| `uo[7]` | host port SDO while CS_N = 0 |
| `uo[6:0]` | core outputs |
| `uio[7:0]` | core bidirectional pins |

The host port's commands, config registers and timing are in [`docs/info.md`](docs/info.md).

## Instruction set

The complete reference, with every encoding, cycle count and the assembler syntax, is [`docs/isa.md`](docs/isa.md). Summary (6-bit opcode in `[31:26]`, side-set in `[25:23]`):

| Group | Instructions |
|---|---|
| Pins and serial | `IN_P`, `OUT_P`, `OUT_I` (per-pin values), `PINOWN`, `IN_S`, `OUT_S`, `RATE` |
| Stalls, memory, messages | `WAIT` (register or immediate pattern, optional timeout), `DELAY` (1-65536), `LOAD`/`STORE` (byte or `.W` word), `CSTORE`, `SEND`, `RECV`, `MBOX` |
| Data and ALU | `LDI` (16-bit), `MOV`, `ADD SUB AND OR XOR SHL SHR ROL ROR NOT SWAP BREV BREVB PAR`, each with a register or an 11-bit immediate operand |
| Control | `JMP`, `CALL`, `RET`, `BR EQ/NE/LT/GE` (register or immediate), `BRBIT`, `DJNZ` |
| Host FIFOs and jumps | `PUSH`, `PULL`, `FSTAT`, `IRQ`, `JMPR` (jump tables), `BRQ` (branch on FIFO or mailbox state) |
| Helpers | `SERMODE` (line coding: NRZI, bit stuffing, Manchester transmit, differential output and SE0, gapless chaining, receive resync), `CRC`, `CRCCFG`, `CRCRD` (a CRC unit per core, CRC5 to CRC32) |

Every instruction above is in the hardware; the serial FIFO flag (`OUT_S`/`IN_S` straight to the host FIFOs) is reserved and ignored. The host port adds `READ_IMEM`, single-step (`STEP`), the `DBG` view and the host FIFOs with an IRQ flag ([`docs/info.md`](docs/info.md)).

## Stretch goals

The challenge names low-speed USB and 10 Mbit Ethernet as stretch goals. Both are shown in simulation, each by a cocotb test with a model of the other end (pins only, so the same tests run on the gate-level netlist in CI):
- **Low-speed USB device** (`usb_ls_device.asm`, `test_usb_ls_control_read`): one core answers a full control transfer from a host model: SETUP + DATA0 (GET_DESCRIPTOR) acknowledged, the 18-byte device descriptor from data memory in three IN transactions (DATA1, DATA0, DATA1), and the status stage. The serial unit undoes NRZI and bit stuffing, finds the end of packet and follows the host's clock; the CRC unit checks the token CRC5 and the data CRC16. Every answer starts 3.9-5.1 bit times after the host's end of packet (USB allows 2-7.5). Corrupted packets and tokens for other addresses get no answer. Low-speed USB transmit alone is also shown in firmware without the helpers (`usb_ls_tx.asm`).
- **10BASE-T transmit** (`eth_10bt_tx.asm`, `test_eth_10bt_tx`): frames from data memory, up to the 1514-byte maximum, sent as Manchester at 10 Mbit/s on a differential pair with no gap from preamble to FCS; the CRC unit computes the FCS (CRC-32). Frames end with TP_IDL, and normal link pulses go out between frames.
- **Not done:** 10BASE-T receive, and enumeration on a real PC (no silicon yet).

## Assembler and examples

`test/assembling/assembler.py` turns assembly with labels and `.equ` constants into a `$readmemh` hex file. Each example has a cocotb test that checks it against a model of the device on the other end:

UART TX, echo, upper-case echo and a full-duplex bridge on two cores; SPI read, 4-wire and modes 0-3; I2C master; PS/2 receive; SWD read; WS2812; 1-Wire ROM read and DS18B20; NEC IR; low-speed USB transmit; a self-test.

Examples only v3 can do:
- UART text and USB packets written by the host into data memory while both cores run, with no program reload (`uart_tx_host.asm`, `usb_ls_packet.asm` + `usb_ls_tx.asm`);
- a protocol hot-swap with `CSTORE`, and the host patching a running core's program (`test_cstore_hot_swap`, `test_host_patches_running_core`).

## Verification

The v2 approach carries over to v3:
- **Pins only.** Every test drives and observes the chip only through its pins, the way the real host does, so the same tests run on the RTL and on the gate-level netlist. In v3 all tests go through one SPI host driver (`test/common`), and `PEEK` replaces the v2 debug view.
- **Device models.** Tests model the device on the other end (UART receiver and sender at ±2 % baud, SPI slaves in all four modes, an I2C bus with a clock-stretching slave, a USB decoder, an SWD target, 1-Wire and DS18B20 devices, an NEC remote, a WS2812) and check what it sees.
- **Constrained-random programs** on both cores, compared with a Python model on every register, pin and cycle count; in v3 extended to 16 registers, the immediate branches, `DJNZ`, side-set, `PINOWN` and `CSTORE`.
- **A verification gate on every build step:** directed tests, a place in the random test, formal properties where the spec asks for them, and a mutation run with every survivor explained. The functional coverage report ([`verif/coverage.md`](verif/coverage.md), `tools/coverage.py` with the monitor `tools/cov_mon.sv`) counts every instruction per core, ALU operation, branch condition, serial length, line code, chaining and resync case, CRC path, host-FIFO edge case, write-protect and data-memory conflict case: 140 of 140 points, 63 tests.
- **Formal checks** (SymbiYosys, `formal/`, run in CI): the mailbox, the instruction memories (`CSTORE` and host writes forwarded to the fetch), the data memory (no write ever lost and every read correct, with byte merging, same-word read-during-write and host cycle stealing), the host's sticky flags (a clear never loses an event in the same clock), and the core's control flow.
- **Mutation testing** (`tools/mutate.py`, [`verif/mutation.md`](verif/mutation.md)): the tests run against deliberately broken copies of the design, and each copy must make a test fail; the few that survive are listed with the reason.
- **Memories start as X or random** in RTL and gate-level tests, so the load path after reset is really exercised.

```bash
cd test
make                 # cocotb tests (RTL)
make GATES=yes       # cocotb tests on the gate-level netlist (needs the netlist from the GDS run)
../formal/run.sh     # formal checks
```

## Hardening

The GitHub Actions `gds` workflow builds the chip on every push.

v3 as built on `main` (GDS run 49400241905, commit `257c558`), 60 MHz, slow corner 1.08 V / 125 °C for setup and fast corner for hold:

| | Value |
|---|---|
| Worst setup / hold slack | +1.51 ns / +0.11 ns, no violations at any corner |
| Utilisation | 68.1 % with the three SRAM macros, 48.8 % standard cells |
| Standard cells | 25,688 (2,304 flip-flops) |
| Power | 10.5 mW (typical) |
| DRC / LVS / precheck | clean / match / pass |
| Open warnings | 20 max slew (18 on SRAM inputs, 2 on one internal net), 16 max capacitance (SRAM outputs), 152 max fanout (clock-tree buffers); explained below. Antenna: 0 |

The slacks are from the flow's sign-off STA after routing (OpenROAD `STAPostPNR`: the routed netlist with parasitics extracted from the layout, `.spef`), on three corners. Every check includes the template's 0.25 ns clock uncertainty and a ±5 % timing derate, so the +0.11 ns hold slack is margin on top of those. The PDK has the SRAM's fast library only at -55 °C, used for the -40 °C fast corner; `tools/sta/macro_pins.tcl` (a report-only step of every GDS build) bounds that with the SRAM's typical library, whose hold requirements are larger: hold into the SRAM pins is +0.258 ns at the fast corner and +0.151 ns in that bound. Place and route reads `src/pnr.sdc`, which scales the SRAM hold checks by 1.8 so that hold repair covers that bound too; sign-off reads `src/signoff.sdc`, LibreLane's generic constraints unchanged. The SDC a build writes out (`final/sdc`) comes from place and route, so it carries that 1.8x SRAM hold scale: STA re-run from it shows slightly pessimistic (smaller) hold slack at the SRAM pins than sign-off does.

**Open warnings.** All are reported by the sign-off tools and none is a timing, DRC or LVS failure:
- **Max slew (20):** 18 on SRAM macro inputs (12 on the data memory, whose pins sit on its top edge far from the cores, and 6 on core 1's instruction memory), worst 1.84 ns against the macro library's 0.595 ns limit; and 2 pins on one internal net at up to 2.89 ns against the cells' 2.51 ns. The timing analysis uses the real slews, and every path meets setup and hold at all three corners.
- **Max capacitance (16):** all on SRAM macro outputs. The macro library allows 0.064 pF on its outputs and each output drives several gates; the timing analysis includes the load.
- **Max fanout (152):** all clock-tree buffers, the leaf buffers driving 10-19 flip-flops against a limit of 8. Clock-tree synthesis sizes them for its own skew targets, and hold is met.
- **Antenna: none.** Two Metal3 nets into core 0's instruction-memory pins `B_DIN[19]` and `B_DIN[29]` (port B, its only write port: the host's program loads and `CSTORE`) stayed at 1.82 and 1.72 of the limit after diode insertion and antenna repair (run 49089385232): the keep-out over the gap above that memory had no cell rows, so the repair's diodes sat far away. The keep-out now starts two cell rows higher, and a flow step (`librelane_plugin_pin_diodes.py`, `odb_pin_diodes.py`, config `PIN_DIODES`) puts an antenna diode on each of those nets right above its pin before antenna repair. Both the `PIN_DIODES` net names and the keep-out's new edge (y 257.04) fit this exact layout: after any RTL or floorplan change, check the antenna count again, as the fix may no longer cover the nets that need it.

**Known assumption: two cores on one data-memory word in the same clock.** When one core reads the word the other core writes in the same clock, `dmem.v` does the read on the writing port, with read and write together, and the reader gets the new word ("write-through"). That is what IHP's behavioural model of the SRAM does, and every simulation and formal check uses that model; IHP's datasheet does not say it, so on silicon it is an assumption. Firmware that does not rely on it never reads a word in the clock the other core writes it: hand buffers over with the mailbox (`SEND`/`RECV`) instead of polling a shared word. Two writes to one word in the same clock do not depend on the macro (they are merged into one write). `test_dmem_cross_read` exercises the case on the RTL and on the gate-level netlist.

Routing needed four flow settings, each commented and reversible in `src/config.json`: the global router's reserve lowered from 0.3 to 0.15, clock nets on Metal3/Metal4 only, a 25 µm halo around the SRAM macros, and stronger antenna repair (plus the two pin diodes above). OpenROAD runs on 4 threads. `docs/design-notes.md` has every run.

History up to v2, all at 60 MHz, slack at the slow corner (1.08 V, 125 °C):

| Run | Utilisation | Worst setup slack | Notes |
|---|---|---|---|
| v1, flip-flop memory | 22 % | 0.56 ns | registered outputs needed for 60 MHz |
| v2, two cores, 512 x 16 SRAM, decode stage (`9497cf7`) | 12.7 % | 5.25 ns | the SRAM's 5.3 ns read delay taken off the execute path |
| v2, memory controller (`8fb4762`) | 16.2 % | 4.72 ns | passed GDS, precheck, gate-level tests |
| v2, `WAIT` timeout and `LOAD Ra+` (`2953161`) | 17.3 % | 4.47 ns | latest v2 |

Details of every run are in `docs/design-notes.md`.

## Repository layout

| Path | Contents |
|---|---|
| `src/` | RTL, `flexpio_isa.vh` (opcodes), SRAM behavioural models |
| `test/` | pin-level testbenches, shared host tasks (`test/common/`), cocotb tests (`test.py`) |
| `test/assembling/` | assembler, its self-check, example programs |
| `formal/` | SymbiYosys checks |
| `test/host/flexpio_host.py`, `docs/demo.md` | MicroPython host for the demo board's RP2350, and how to run each demo |
| `tools/board/bringup.py` | First-power-up checks for the demo board (SPI, config, both memories, self-test, FIFOs and IRQ, pin walk, clock sweep). Checked in simulation (`tools/board/run_sim.sh`); it has not run on real hardware |
| `docs/isa.md` | instruction set reference |
| `docs/design-notes.md` | design decisions, the v2 and v3 specs, hardening results, plan, and the record of AI use |
| `info.yaml`, `src/config.json` | Tiny Tapeout project and flow configuration |

## Use of AI tools

Gemini helped with concepts and scaffolding for an earlier design, before the ISA rewrite. The rewrite (the 16-bit ISA and v1's RTL, 2026-10-31 to 11-02) is my own work. From 2026-11-29 Claude (Claude Code) was used, first as a tutor and reviewer and then as the main implementer:
- **v1 and the first half of v2:** I wrote most of the RTL; Claude reviewed it, found bugs that I fixed, and wrote some pieces (listed in the log).
- **The rest of v2 and all of v3:** Claude wrote the RTL at my request. All 66 non-merge commits touching `src/` since the `v2-dual-core` tag carry a Claude co-author trailer, and 97.9 % of the current RTL lines were last changed in such a commit.
- **Flow and physical design, tests, formal checks, example programs, tools and docs** (including this README and the write-up): written by Claude.
- **Decisions:** I set the goals and made the architecture decisions (the 18 v3 decisions and the earlier ones in [`docs/design-notes.md`](docs/design-notes.md)) and approved what reached the tapeout branch; Claude proposed options. A separate Claude session reviewed the design against the challenge rules.

Each contribution is dated in the "AI-use record" in [`docs/design-notes.md`](docs/design-notes.md); [`docs/writeup.md`](docs/writeup.md) section 7 has the full breakdown.
