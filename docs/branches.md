# Branches (2026-12-12)

What each branch on GitHub is for, and which ones are no longer needed. Nothing has been deleted;
the "not needed" list is for the user to delete when convenient. Tags (`v1-single-core`,
`v2-dual-core`, `v3-cp1-rtl-first-pass`, `v3-cp2-examples`, `v3-cp3-formal`) stay either way.

## Keep

| Branch | Why |
|---|---|
| `main` | The default branch, still at the template's first commit (`fff049f`). The submission is made from it once `v3-main` is signed off. |
| `v3-main` | **The tapeout candidate.** Always moved (fast-forward or merge, never force-pushed) to the latest build that passes GDS, precheck, the gate-level test and the RTL tests. |
| `v3-final-pd` | The current candidate build: every v3 feature plus the timing pre-decode, global-route reserve 0.10, clock nets on Metal3/Metal4, macro halo 25. Run 48835312982 (same design, trial workflow): setup +2.35 ns, hold +0.103 ns, DRC/LVS clean, precheck and gate-level test pass. |
| `v3-final` | The previous candidate (without the pre-decode, reserve 0.15): setup +1.50 ns, hold +0.104 ns, everything passing (run 48835303890). Fallback if a problem turns up in `v3-final-pd`. |
| `v3-polish` | Docs, demos and tests on top of the candidate (no RTL change); merged into the candidate in batches. |
| `v3-feat` | The development branch the v3 features were built on. Its `src/config.json` lacks the routing settings above, so it does not route by itself. |
| `v3-2k` | Older fallback: 2 KB data memory with the first timing fixes only (fewer features). Full GDS pass: setup +1.83 ns, hold +0.045 ns. |
| `v3-opread` | Older fallback with fewer features: `4db3bdc` passed everything (setup +2.35 ns, slew 2, cap 25). |

## Routing trials (2026-12-10 to 2026-12-11): not needed

These were the experiments that got the full v3 build to route; the results are in `docs/design-notes.md` and the chosen settings are in `v3-final-pd`. Trial branches carry a modified `gds.yaml` (a step timeout and an always-upload of the partial run), which must not reach `v3-main`.

| Branch | What it tried | Result |
|---|---|---|
| `v3-feat-full` | full build, default reserve 0.3 | 1,554 routing violations at the 6 h limit |
| `v3-meas-adj20`, `-adj15`, `-adj10` | global-route reserve 0.20 / 0.15 / 0.10, stopped at global routing | 276 / 9 / 0 overflows |
| `v3-meas-adj10-drt`, `-adj15-drt`, `-adj15-drt8` | the same with detailed routing capped | reports for the violations; drt8 left 233 |
| `v3-feat-adj15`, `v3-feat-adj15-t` | reserve 0.15, without and with `v3-feat-t` | 6 / ~550 violations at the time limit |
| `v3-fix-pad`, `-pad20`, `-halo`, `-padhalo` | cell padding and macro halo combinations | timed out with 4-14 violations (cell padding turned out to be ignored by the flow) |
| `v3-fix-clk` | `v3-fix-halo` plus clock nets on Metal3/Metal4 | routed: the base of `v3-final` |
| `v3-fix-clkall` | the same from `v3-fix-padhalo` | identical result to `v3-fix-clk` |
| `v3-fix-clk-rep` | `v3-fix-clk` plus 30 % repair margins | routed, setup +1.33 ns; slew/cap not fixed, rejected |
| `v3-feat-pd` | the timing pre-decode RTL | merged into `v3-final-pd` |
| `v3-fix-clk-pd`, `v3-fix-clk-pd-rep` | pre-decode at reserve 0.15, without and with repair margins | timed out (545 / 248 violations) |
| `v3-fix-clk-pd-a10` | pre-decode at reserve 0.10 | routed: the base of `v3-final-pd` |

## Feature-cost measurements (2026-12-10): not needed

`v3-feat-diag` (stops at global routing) and its variants with features compiled out or other settings, used to find what made v3 hard to route: `v3-meas-chain`, `-linecode`, `-crc`, `-fifo`, `-all`, `-crcfifo`, `-keepcrc`, `-keepfifo`, `-keepcrcfifo`, `-area2`, `-area3`, `-regions`, `-regions-b`, `-regions-c`.

## Older branches: not needed

| Branch | Why |
|---|---|
| `v3-feat-t` | Early version of the Ra/Rb hold fix; superseded by the pre-decode in `v3-feat-pd`. |
| `v3` | 1 KB data-memory build that routed but failed setup; superseded by `v3-2k`. |
| `v3-timing` | First timing fixes; contained in `v3-2k` and `v3-opread`. |
| `v3-opread-ev` | Registered event flags without the wire buffering (failed hold by 2.5 ps); `v3-opread` has the fixed version. |
| `v3-congest`, `v3-dm2k`, `v3-step0` | Early v3 floorplan trials, superseded by `v3` and `v3-2k`. |
| `dual-core` | The v2 development branch; the v2 design is kept by the tag `v2-dual-core`. |
| `dual-core-dec2`, `dual-core-addr7` | v2 variants: one merged into `dual-core`, one never needed. |
| `cmos5l` | v2-era docs branch, contained in `dual-core`. |
