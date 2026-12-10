# Branches (2026-12-10)

What each branch on GitHub is for, and which ones are no longer needed. Nothing has been deleted;
the "not needed" list is for the user to delete when convenient. Tags (`v1-single-core`,
`v2-dual-core`, `v3-cp1-rtl-first-pass`, `v3-cp2-examples`, `v3-cp3-formal`) stay either way.

## Keep

| Branch | Tip | Why |
|---|---|---|
| `main` | `fff049f` | The default branch. |
| `v3` | `9955a48` | Fallback: the 1 KB data-memory build that routed (39 global-route overflows, GDS passed; before the timing fixes, so it fails setup at the slow corner). |
| `v3-2k` | `31965c6` | Fallback: 2 KB data memory, stacked-memory floorplan, the first timing fixes, density 55. Full GDS pass: setup +1.83 ns, hold +0.045 ns, DRC/LVS clean. |
| `v3-opread` | `c343409` | Best timing: `4db3bdc` on this branch passed everything (setup +2.35 ns, hold +0.045 ns, slew 2, cap 25). The tip adds registered event flags (setup -0.01 ns on one path, hold +0.016). The base of the next timing work. |
| `v3-feat` | `6a2abb6` | Active: the rest of v3 (READ_IMEM, STEP, DBG, JMPR/BRQ, write protection, host FIFOs + IRQ, CRC unit, serial line coding and chaining). Does not route yet (about 5,200 global-route overflows); being trimmed. |
| `v3-feat-t` | `675936f` | Unmerged timing fix from the timing session (hold the early Ra/Rb flops while the instruction stays), on top of `v3-feat`. Its run timed out on `v3-feat`'s congestion, so it is unverified, not failed; merge once `v3-feat` routes. |

## Temporary (delete once the feature-cost measurements are read)

| Branch | Tip | Why |
|---|---|---|
| `v3-feat-diag` | `d85ee57` | `v3-feat` set to stop at global routing (and density 50), to read the congestion report in 20 minutes instead of a 6 h run. |
| `v3-meas-chain`, `v3-meas-linecode`, `v3-meas-crc`, `v3-meas-fifo`, `v3-meas-all` | | `v3-feat-diag` with one feature compiled out (or all four), to measure each feature's routing cost. |

## Not needed

| Branch | Tip | Why |
|---|---|---|
| `v3-timing` | `f9e6c50` | The first timing fixes. Fully contained in `v3-2k` (which fast-forwarded to this commit) and in `v3-opread`. |
| `v3-opread-ev` | `34dc1ed` | `v3-opread`'s `151849b` plus registered event flags, without the wire buffering. Its run failed hold (-2.5 ps). Contained in `v3-feat`, and `v3-opread`'s tip has the same change with the buffering. |
| `v3-congest` | `cdc4dc9` | One-off 1 KB trial with global-route congestion allowed; run cancelled. Superseded by `v3` (`9955a48` allows congestion and routed). |
| `v3-dm2k` | `b5dc80e` | The first 2 KB trial (data memory top middle); run cancelled, never routed. Superseded by `v3-2k`. |
| `v3-step0` | `295a1d5` | v3 step 0: three-macro floorplan and timing test design; run cancelled. Superseded by `v3`. |
| `dual-core` | `3c961ce` | The v2 development branch (its last commit is the v3 spec doc; the last GDS run on it failed). Contained in `v3`; the v2 design is kept by the tag `v2-dual-core`. |
| `dual-core-dec2` | `9e09476` | v2 decoder variant B (passed); merged into `dual-core`. |
| `dual-core-addr7` | `fdb1f11` | v2 fallback test with 128-word flop memory; its run failed, never merged, and v2 routed without it. |
| `cmos5l` | `5992dd8` | v2-era branch (datasheet and README docs); contained in `dual-core` and everything after it. |
