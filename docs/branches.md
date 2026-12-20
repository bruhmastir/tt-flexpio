# Branches (2026-12-20)

`main` is the tapeout branch and the GitHub default branch. It only ever moves forward (no
force-push), and only to a commit whose GDS, precheck, gate-level test, RTL tests and formal checks
have all passed. Work happens on other branches and reaches `main` once its build passes.

## Current branches

| Branch | What it is |
|---|---|
| `main` | **The tapeout branch.** Now the `257c558` build (GDS run 49400241905: setup +1.51 ns, hold +0.11 ns, 0 antenna nets, 63/63 gate-level tests) plus docs-only commits (the last ones from `v3-docs`); `e9a4315` was rebuilt on `main` with the same result (run 49674804491). |
| `v3-docs` | Docs-only: the write-up rewritten from the record, the AI-use statement from the git history, this file. Approved by the user and merged into `main` (2026-12-20). |
| `v3-docs-timing` | The timing session's write-up section 5 and README bring-up row; merged into `v3-docs`. |
| `v3-pindiode` | The antenna fix (pin diodes, keep-out two rows higher) and the SRAM hold-check scale (`src/pnr.sdc` / `src/signoff.sdc`); contained in `main`. |
| `v3-ant` | Antenna-repair trial (10 iterations, 30 % margin; 5 → 2 nets). Its config keys were taken into `main` by hand, so the branch itself is not contained. |
| `v3-hold` | Hold-margin trial at 0.2 ns (hold +0.13 ns, setup +0.93 ns). Not adopted. |
| `v3-pd-mt` | The timing pre-decode retried on 4 threads; its detailed routing still ran past the 6 h job limit. Not adopted. |
| `v3-next`, `v3-full-pd`, `v3-final-pd` | Earlier candidates, all contained in `main`. |
| `v3-polish`, `v3-verif`, `v3-quirks` | Work branches (docs and demos, verification reports and tests, three RTL fixes), contained in `main`. |
| `v3-feat` | The branch the v3 features were developed on, contained in `main`. |

Tags: `v1-single-core`, `v2-dual-core`, `v3-cp1-rtl-first-pass`, `v3-cp2-examples`, `v3-cp3-formal`,
and `archive/v3-2k`, `archive/v3-opread` (older fallback builds with fewer features that passed the
full build: setup +1.83 ns and +2.35 ns).

## Deleted on 2026-12-12

Branches no longer needed: routing trials (results in `docs/design-notes.md`), feature-cost
measurements, older v2/v3 variants, and branches already contained in `main` or `v3-next`.
Any of them can be restored from its commit: `git push origin <commit>:refs/heads/<name>`.

| Branch | Last commit | What it was |
|---|---|---|
| `cmos5l` | `5992dd8` | v2-era docs branch, contained in dual-core; was the GitHub default branch until 2026-12-12 |
| `dual-core` | `3c961ce` | The v2 development branch; the v2 design is kept by the tag `v2-dual-core`. |
| `dual-core-addr7` | `fdb1f11` | v2 variants: one merged into `dual-core`, one never needed. |
| `dual-core-dec2` | `9e09476` | v2 variants: one merged into `dual-core`, one never needed. |
| `v3` | `9955a48` | 1 KB data-memory build that routed but failed setup; superseded by `v3-2k`. |
| `v3-2k` | `31965c6` | Older fallback: 2 KB data memory with the first timing fixes only (fewer features). Full GDS pass: setup +1.83 ns, hold +0.045 ns. |
| `v3-congest` | `cdc4dc9` | Early v3 floorplan trials, superseded by `v3` and `v3-2k`. |
| `v3-dm2k` | `b5dc80e` | Early v3 floorplan trials, superseded by `v3` and `v3-2k`. |
| `v3-feat-adj15` | `4715b27` | reserve 0.15, without and with `v3-feat-t` (6 / ~550 violations at the time limit) |
| `v3-feat-adj15-t` | `acb0c0f` | reserve 0.15, without and with `v3-feat-t` (6 / ~550 violations at the time limit) |
| `v3-feat-diag` | `aceb528` | feature-cost measurement (stops at global routing) |
| `v3-feat-full` | `3e0e936` | full build, default reserve 0.3 (1,554 routing violations at the 6 h limit) |
| `v3-feat-pd` | `b78cbc8` | the timing pre-decode RTL (merged into `v3-final-pd`) |
| `v3-feat-t` | `675936f` | Early version of the Ra/Rb hold fix; superseded by the pre-decode in `v3-feat-pd`. |
| `v3-final` | `17f7d26` | the candidate before the pre-decode; it is what main started from |
| `v3-fix-clk` | `3252d98` | `v3-fix-halo` plus clock nets on Metal3/Metal4 (routed: the base of `v3-final`) |
| `v3-fix-clk-pd` | `9ab9ebc` | pre-decode at reserve 0.15, without and with repair margins (timed out (545 / 248 violations)) |
| `v3-fix-clk-pd-a10` | `bf0adf1` | pre-decode at reserve 0.10: routed (run 48835312982), the base of v3-final-pd |
| `v3-fix-clk-pd-rep` | `3929fd4` | pre-decode at reserve 0.15, without and with repair margins (timed out (545 / 248 violations)) |
| `v3-fix-clk-rep` | `37228d9` | `v3-fix-clk` plus 30 % repair margins (routed, setup +1.33 ns; slew/cap not fixed, rejected) |
| `v3-fix-clkall` | `e01a2aa` | the same from `v3-fix-padhalo` (identical result to `v3-fix-clk`) |
| `v3-fix-halo` | `0e49a83` | cell padding / macro halo routing trial (timed out) |
| `v3-fix-pad` | `f83bd2d` | cell padding / macro halo routing trial (timed out) |
| `v3-fix-pad20` | `1c31949` | cell padding / macro halo routing trial (timed out) |
| `v3-fix-padhalo` | `f91e23c` | cell padding / macro halo routing trial (timed out) |
| `v3-main` | `17f7d26` | the previous name of the tapeout branch; its last build (v3-final) is the first parent of main |
| `v3-meas-adj10` | `dfc58cb` | global-route reserve trial, stopped at global routing |
| `v3-meas-adj10-drt` | `bd25733` | global-route reserve trial with detailed routing capped |
| `v3-meas-adj15` | `bd8f0cd` | global-route reserve trial, stopped at global routing |
| `v3-meas-adj15-drt` | `96979b0` | global-route reserve trial with detailed routing capped |
| `v3-meas-adj15-drt8` | `8ed462a` | global-route reserve trial with detailed routing capped |
| `v3-meas-adj20` | `88cfae3` | global-route reserve trial, stopped at global routing |
| `v3-meas-all` | `62a6693` | feature-cost measurement (stops at global routing) |
| `v3-meas-area2` | `960e9de` | feature-cost measurement (stops at global routing) |
| `v3-meas-area3` | `0830eed` | feature-cost measurement (stops at global routing) |
| `v3-meas-chain` | `27be789` | feature-cost measurement (stops at global routing) |
| `v3-meas-crc` | `42e2fd8` | feature-cost measurement (stops at global routing) |
| `v3-meas-crcfifo` | `1300b6f` | feature-cost measurement (stops at global routing) |
| `v3-meas-fifo` | `55a1c93` | feature-cost measurement (stops at global routing) |
| `v3-meas-keepcrc` | `8bcf634` | feature-cost measurement (stops at global routing) |
| `v3-meas-keepcrcfifo` | `da70385` | feature-cost measurement (stops at global routing) |
| `v3-meas-keepfifo` | `8a55344` | feature-cost measurement (stops at global routing) |
| `v3-meas-linecode` | `143b45d` | feature-cost measurement (stops at global routing) |
| `v3-meas-regions` | `61fe78c` | feature-cost measurement (stops at global routing) |
| `v3-meas-regions-b` | `ef567b8` | feature-cost measurement (stops at global routing) |
| `v3-meas-regions-c` | `fe29d68` | feature-cost measurement (stops at global routing) |
| `v3-opread` | `c343409` | Older fallback with fewer features: `4db3bdc` passed everything (setup +2.35 ns, slew 2, cap 25). |
| `v3-opread-ev` | `34dc1ed` | Registered event flags without the wire buffering (failed hold by 2.5 ps); `v3-opread` has the fixed version. |
| `v3-quirk-brq` | `a70436f` | BRQ ROOM fix, merged through v3-quirks |
| `v3-quirk-crc` | `db919bb` | CRC feed fix, merged through v3-quirks |
| `v3-quirk-flags` | `9b60717` | sticky-flag clear fix, merged through v3-quirks |
| `v3-step0` | `295a1d5` | Early v3 floorplan trials, superseded by `v3` and `v3-2k`. |
| `v3-timing` | `f9e6c50` | First timing fixes; contained in `v3-2k` and `v3-opread`. |
