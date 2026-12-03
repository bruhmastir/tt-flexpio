# FlexPIO write-up (DRAFT)

> Draft written by Claude from the design notes, for the user to rewrite in their own words.
> Sections marked **[you]** need your own experience or opinion; nobody else can write them.
> Numbers are from the second GDS run (2026-12-02); update them after the final run.

## 1. The idea

Most protocol chips hard-wire one protocol. FlexPIO hard-wires **timing and pins** instead, and leaves the protocol to software.
It is a small processor whose only job is to move pins at exact clock cycles. A 128-word program decides whether the chip is a UART,
an SPI master, an I2C master, or something nobody has thought of yet, and the host can swap programs after fabrication in a few milliseconds.

The judging puts flexibility first, so the design question was not "how do I build a good UART" but
"what is the smallest set of instructions that makes every protocol easy?"

**[you]** Why you chose this approach, and what you considered first (the earlier Gemini-era design, the ISA rewrite).

## 2. Architecture

- **Single-cycle core**, 60 MHz: one instruction per clock unless it stalls.
  - 16-bit instructions, 5-bit opcode.
  - 8 x 8-bit registers, ALU, 4-deep return stack.
- **Cycle-exact timing:** `DELAY` (1-2048 cycles) and `WAIT` (stall until the pins match a pattern). A program can therefore count its timing exactly, and the example comments do.
- **Pin driver:** each pin has its own level and direction.
  - The mode field of `OUT_P`/`OUT_I` decides what the unselected pins do: hold, drive 0, or release.
  - "Release" is what makes open-drain buses possible without special hardware.
- **Serial unit:** the one piece of protocol-flavoured hardware. It shifts 1-8 bits in or out at a programmable rate (`RATE`, 1-65536 clocks per bit).
  - Options: LSB or MSB first, and an optional SPI mode-0 clock.
  - It exists because bit-banging every bit costs about 10 instructions, which limits software protocols to a few Mbit/s. The serial unit runs up to 30 Mbit/s for transmit and 10 Mbit/s for receive.
- **Loader and debug view:** the host loads programs through the pins and reads them back. While a program runs, `uo_out` shows the PC, any register, the pins or a status byte. This made the chip testable through its pins alone (section 4).

### Design decisions worth explaining

| Decision | Why | Cost / trade-off |
|---|---|---|
| Hardware shift, firmware framing | Start/stop bits, chip-select and ACK handling stay in software, so any framing works | A program has a few more instructions |
| `IN_S` samples mid-bit | Correct for UART and for SPI mode 0 at once | Needs N ≥ 6 for receive (sync lag) |
| I2C in firmware, not hardware | Open-drain plus `WAIT` covers it at 400 kHz with plenty of margin; saves area and timing | Slower than hardware I2C; a hardware option is kept open (free opcodes, `alt_oe`) |
| `IN_S` clocks the pin below the data pin, `OUT_S` the pin above | Gives standard 4-wire SPI (MOSI, SCK, MISO share one clock) for a 3-bit subtract | 3-wire SPI now needs two pins tied together |
| Start halted after reset | Instruction memory has no reset (area), so it powers up random | Host must load before running, which it would anyway |
| Registered outputs | The output-pin paths failed at 60 MHz in the first GDS run | One cycle of latency on pins and debug view |

**[you]** A decision you changed your mind on, and why (for example the "toggle" mode, or the return-stack depth).

## 3. Protocols shown

| Protocol | Program | Words | Speed | What it shows |
|---|---|---|---|---|
| UART TX | `test_program.asm` | 11 | 115200 baud | Serial unit + firmware start/stop bits, cycle-counted |
| UART echo | `uart_echo.asm` | 15 | 115200 baud | `WAIT` for the start bit, mid-bit sampling, tolerates ±2 % baud error |
| SPI 4-wire | `spi_4wire.asm` | 12 | 7.5 MHz | Hardware clock side-set, MSB first, chip-select in firmware |
| SPI 3-wire | `spi_read.asm` | 16 | 7.5 MHz | Line turnaround: releasing the data pin for the reply |
| I2C | `i2c_rw.asm` | 98 | ~375 kHz | Pure firmware: open-drain via release, clock stretching via `WAIT`, ACK/NACK, subroutines |

The I2C master uses no I2C hardware at all. That is the strongest evidence for the flexibility claim: a protocol the
hardware was not designed for, written entirely in the ISA.

**[you]** Stretch protocols, if you get to them (1-Wire, WS2812, PS/2, JTAG), even if only in simulation.

## 4. Verification

### Approach
- **Pins only.** Every test drives and observes the chip only through its 24 pins, the way the real host does, with no internal signal names. So the same tests run on the RTL and on the gate-level netlist, where internal names no longer exist.
- **The host models the other device.** Tests don't check that "the shift register held the right value". They model a real receiver or sender and check what it sees:
  - a UART receiver that decodes the line and checks every edge to within 2 % of a bit;
  - a UART sender running 2 % fast and 2 % slow;
  - SPI slaves that read the command and send replies;
  - an I2C bus with pull-ups, and a slave that stretches the clock. It checks open-drain behaviour, that SDA never changes while SCL is high, and the fast-mode minimum SCL low and high times.
- **Every test was checked against broken designs (mutation testing).** A test that passes on a broken chip proves nothing. Each test was run against deliberately broken copies of the RTL or program, and had to fail:

| Test | Broken copies it caught |
|---|---|
| Serial | sampling at count 0, no done cycle, no MSB alignment, halt not freezing, busy bit missing |
| UART TX | bit order swapped, `RATE` off by one (2 % edge error), 7 data bits |
| UART RX | sampling at count 0, start-bit delay too short (only the ±2 % bytes catch these) |
| SPI | no clock during `IN_S`, sampling at count 0, `IN_S` driving the data pin, missing turnaround release, old clock-pin rule |
| I2C | no clock-stretch `WAIT`, driving instead of releasing, RTL mode Z driving high |

### What verification found
- **A test that could not fail.** While halted, the decoder sees `mem[load_addr]`, not the instruction at the PC. So the first "halt must not repeat side effects" test passed even with the halt gating removed. It was fixed by pointing the loader at the instruction under test, and mutation testing is what showed it.
- **A wrong hand-assembled word:** `9720` (XOR) where `9F20` (NOT) was intended. The assembler's self-check, which compares assembler output with the hand-written tests, exposed it.
- **Design bugs found in review or by tests:**
  - side effects repeating while halted;
  - a multiple-driver bug on the pins;
  - `IN_S` results never being written to the register file;
  - the DELAY count restarting on halt.

  (List the ones you remember fixing, with what the symptom was.)
- **A hang instead of a failure.** After the clock-pin change, an old test waited forever for edges on the wrong pin. All waits now have limits, so a broken design fails in seconds.

### Gate level
**[to fill in after the final run]** Gate-level results of the cocotb suite on the netlist.

## 5. Physical design

| | Value |
|---|---|
| Area | 8x4 tiles, 22 % utilisation |
| Flip-flops | 2,293 (2,048 are the instruction memory) |
| Clock | 60 MHz (16.7 ns) |
| Worst setup slack | 0.56 ns at the slow corner (1.08 V, 125 °C) |
| Power | 16.4 mW (typical) |
| DRC / LVS | clean / match |

The timing story is worth telling.
- The first run met timing at 50 MHz but showed that paths ending at output pins would fail at 60 MHz (TT assumes 4 ns of external delay). Registering the outputs fixed that.
- The serial unit brought the slack down to 0.56 ns, about 3 % of the period.
- Further fixes followed: registered GPIO outputs, and a dedicated HALT fetch flop to cut fanout on the memory read mux. **[you]** Final numbers and what each fix bought.

Most of the area is the 128 x 16 instruction memory built from flip-flops, so a larger program memory is the obvious
next step on a process with SRAM macros.

## 6. Limits and future work
- **One thing at a time:** UART echo cannot listen while it transmits, and SPI is half duplex. A second core, or a full-duplex shift instruction, would fix this. v2 adds this: a second core, mailboxes, and `STORE` so one core can load code for the other.
- **Hardware I2C byte transfers** (free opcodes plus the existing open-drain override), if timing allows.
- `IN_S` is limited to 10 Mbit/s by the input synchronisers.
- The instruction memory has no reset, so the host must load a program after power-up. This is by design.

## 7. Use of AI tools

**[you]** Rewrite this in your own words; the log in `docs/design-notes.md` has every entry.

- **Before 2026-10-31: Gemini,** for concepts and scaffolding.
- **The ISA rewrite and core RTL:** written by me.
- **From 2026-11-29: Claude (Claude Code)** as tutor and reviewer. It:
  - explained concepts as they came up;
  - reviewed my RTL and pointed out bugs, which I fixed;
  - wrote most testbenches and the cocotb tests, the example programs and documentation drafts (including this one);
  - wrote a few small RTL pieces early on, which are listed in the log.
- **Design decisions:** I made them, and Claude proposed options. Each contribution is dated in the AI-use log.
