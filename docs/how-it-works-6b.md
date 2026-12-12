# How step 6b parts 5-7 work (for the write-up)

> **v2 only.** Everything on this page (the HALT pin, halt modes, nibble loading, the pin loader and the debug-view select) belongs to v2 and is replaced in v3 by the SPI host port (`HALT`/`RUN`/`RESTART` per core mask, `WRITE_IMEM`, `PEEK`; see `design-notes.md`, "v3"). It stays here as the record of how the v2 fallback works.

Written by Claude on 2026-12-04, while you had exams. These parts were built by Claude, so this note explains how they work, why they were built this way, and which signal in `src/project.v` does what. Waveforms are shown in clock cycles. "sync1" and "sync2" are the two synchroniser flops on `ui_in`.

---

## 1. Choosing which cores a halt applies to (part 6)

**Problem.** In v1, HALT stopped the only core. With two cores the host may want to stop both (to load everything at start-up) or just one (to reload it while the other keeps running a protocol).

**Idea.** The host says which before it raises HALT. The chip samples `ui[6]` (mode) and `ui[0]` (core number) at the instant HALT rises, and holds them until the next HALT rise. While halted, `ui[6]` turns into STROBE and `ui[2:0]` into nibble data, but the sampled copies don't change, so sharing the pins is safe.

**Signals:**
- `halt_rise_s1 = ui_in_sync1[7] & ~ui_in_sync2[7]`: HALT has just reached the first synchroniser flop. This is **one cycle earlier** than `halt_rise`, which comes from sync2.
- `sel_now[k] = !mode || (core == k)`: which cores this halt will apply to, worked out from the sync1 pins.
- `sel_q`: the latched copy, loaded on `halt_rise_s1`. `one_core_q` latches the mode the same way.
- `halt_c[k] = (halt_pin & sel_q[k]) | !started | ~enabled[k]`: core k is halted.

**Why sample at sync1 and not sync2?** `halt_c` uses `halt_pin`, which comes from sync2. Sampling one cycle earlier means `sel_q` is already correct on the first cycle `halt_pin` is 1. If it were sampled together with `halt_pin`, the first halted cycle would use the *previous* selection and could stop the wrong core for one cycle.

```
clk            _|‾|_|‾|_|‾|_|‾|_|‾|_
ui[7] (HALT)   ___/‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾   host raises HALT, ui[6]/ui[0] already set
ui_in_sync1[7] _____/‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾
halt_rise_s1   _____/‾‾‾\___________   sel_q, one_core_q load here
ui_in_sync2[7] _________/‾‾‾‾‾‾‾‾‾‾‾   = halt_pin
halt_c[sel]    _________/‾‾‾‾‾‾‾‾‾‾‾   already uses the new sel_q
```

**Host rule that follows:** set `ui[6]` (and `ui[0]`) **before** raising HALT. STROBE shares `ui[6]`, so after a load it may be left at either level, and a forgotten mode bit gives the wrong kind of halt. The test helper `set_halt(1, core=...)` does this.

## 2. Releasing a halted core's pins (part 6)

**Problem.** In v1, a halt released every `uio` pin so the host could drive `uio` for loading. With one core still running, its pins must keep working.

**Idea.** The pin driver already knows each pin's owner (`pin_owner`, 1 bit per pin: 0 = core 0, 1 = core 1). A pin is released if its owner is halted:

```verilog
halted_pins = (~pin_owner & {8{halt_c[0]}}) | (pin_owner & {8{halt_c[1]}});
uio_oe_r   <= pin_oe & ~halted_pins;
```

- **All-core halt:** both `halt_c` are 1, so every pin is released, as in v1.
- **One-core halt:** only that core's pins go to high-Z.
- **The pin state is kept** (`pin_out`/`pin_oe` inside `pin_driver` don't change), so on resume the pins return to their previous levels.
- **A disabled core counts as halted.** Pins handed to core 1 while core 1 is disabled read `z`. That is why `test_pinown` now expects `000000zz`.

## 3. The loader uses one memory port (part 6)

**Problem.** The memory has two ports, one per core. A running core needs its port every cycle for fetching, so the loader must never take it.

**Idea.** The loader always uses exactly one port, chosen by `ld_port`:
- **All-core mode:** port 0 (`ld_port = 01`). Every address is reachable through either port, so port 0 is enough.
- **One-core mode:** the port of the halted core (`ld_port = sel_q`).

```verilog
imem_we1 = halt_c[1] ? (mem_load_we && ld_port[1]) : core_imem_we[1];
instr_ld = ld_port[1] ? instr1 : instr0;          // readback from the same port
```

- When core k is halted, its port's read address comes from the loader (`halt_imem_q[k] ? load_raddr : core_pc_f[k]`).
- `halt_imem_q` is the halt signal one cycle early (from sync1), stored in its own flop. The memory read is synchronous (the address is clocked in), so the address mux has to switch one cycle before `halt_c` does. It has its own flop to keep the fanout of the main halt signal off this timing path. This was already there from step 2; part 6 made it one bit per core.

## 4. Debug view core select (part 6)

While running, `ui[3]` picks which core the debug view shows (`dbg_c = ui_in_sync2[3]`). `ui[3]` is also RESUME, but RESUME is only read on the cycle HALT falls. So the host sets `ui[3]` to RESUME, drops HALT, and one cycle later puts `ui[3]` back to the core it wants to watch. The helper `set_halt(0)` does this.

## 5. Nibble loading (part 7)

**Problem.** In one-core mode the running core owns `uio`, so the host can't send bytes on `uio` as it does in all-core mode. Only `ui[3:0]` are free.

**Idea.** Send each byte as two 4-bit nibbles, high nibble first, one STROBE edge (either direction) per nibble. A small front end turns every pair back into one byte and one strobe, so **the byte loader itself is unchanged**:

```verilog
// nib_phase: 0 = the next nibble is a high one
if (halt_rise || load_rise || load_fall) nib_phase <= 0;      // restart at the high nibble
else if (strobe_edge && halt && one_core_q) begin
	if (!nib_phase) nib_hi <= ui_in_sync2[3:0];               // keep the high nibble
	nib_phase <= !nib_phase;
end
ld_strobe_edge = one_core_q ? (strobe_edge && nib_phase) : strobe_edge;   // every second edge
ld_data        = one_core_q ? {nib_hi, ui_in_sync2[3:0]} : uio_sync2;
```

```
STROBE edges     1        2        3        4
ui[3:0]          A        5        1        2
nib_phase    0 -> 1   1 -> 0   0 -> 1   1 -> 0
loader sees          byte A5           byte 12
```

- On the second edge `ld_data` is `{nib_hi, current nibble}`, the full byte, and `ld_strobe_edge` fires once.
- **Restart rule:** if the host aborts after one nibble, changing LOAD or HALT clears the phase, so the next transfer doesn't start halfway through a byte. (The mutation check only caught a broken restart once a one-nibble abort case was added to the test.)
- **Readback:** the loader advances its readback byte on each `ld_strobe_edge`, which only fires every second edge, so readback moves at the same pace as writing. `uo_out` still shows a whole byte.
- **Cost:** 5 flops and a few muxes. Cheaper than the alternative first proposed (load registers, then single-step a `STORE`), which needed a single-step mode.

## 6. Config writes and one-core mode (part 4, with part 6)

Config registers (`0x00` enabled mask, `0x01` pin owners) affect every core, so `cfg_we` also requires `!one_core_q`: a config write during a one-core halt is ignored. CONFIG (`ui[4]`) is latched when LOAD rises, because `ui[4]` is also a debug-view bit and may have been left high.

## The three host rules in one place

1. Set the halt mode (`ui[6]`) and the core (`ui[0]`) **before** raising HALT.
2. Drive RESUME on `ui[3]` when HALT falls, then put `ui[3]` back on the core you are watching.
3. Set CONFIG (`ui[4]`) **before** raising LOAD.

## Where it is tested

| Test | Checks |
|---|---|
| `test_dual_core` | both cores make square waves at once, each exact to the cycle, on their own pins |
| `test_one_core_halt` | halting one core leaves the other's wave unbroken; resume works; only the halted core's pins go `z` |
| `test_pinown_dual` | a running core hands a pin to the other core |
| `test_nibble_load` | core 1 is reloaded and read back by nibbles while core 0 keeps running with no glitch; a one-nibble abort restarts cleanly |
| `test_config`, `test_start_halted` | config registers, enable mask, start-up hold |
