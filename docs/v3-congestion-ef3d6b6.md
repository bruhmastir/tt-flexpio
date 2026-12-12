# Where v3 overflows global routing (run ef3d6b6, 1 KB floorplan)

Source: OpenROAD's congestion report (`congestion.rpt`, now written by `Project.GlobalRoutingReport`)
matched against the placed design. Script: `tools/congestion.py`. Every overflowing net with its cells,
positions and RTL block: `docs/v3-congestion-nets.csv` (1,174 nets).

Total overflow 3,525 (Metal3 2,808, Metal2 681, Metal4 36).

## 1. Most overflow is spill-over onto the memories

| Where | Overflow |
|---|---|
| Inside the data memory's outline (no tracks there) | 1,252 |
| Inside `imem0`'s outline | 1,172 |
| Logic area | 1,051 |
| Inside `imem1`'s outline | 50 |

About 70% sits on grid cells with **zero** capacity inside the data memory and `imem0`. The nets
there connect cells that are both in the middle logic band: the band's Metal3 is full, so the
router pushes them across the memories. The real shortage is horizontal tracks in the logic band.

## 2. Which blocks (cells labelled by the nearest named RTL net)

| Block | Overflow share | Cells | Placed at x (10% / 50% / 90%) |
|---|---|---|---|
| core 0 (glue, decoder, ALU, PC, ...) | 891 | 2,503 | 113 / 368 / 730 |
| core 1 (same, incl. its register file) | 714 | 1,695 | 928 / 1,276 / 1,498 |
| mailbox | 437 | 515 | 415 / 633 / 1,239 |
| `imem0` wrapper (write mux, forwarding) | 396 | 444 | 117 / 549 / 1,055 |
| data memory wrapper | 194 | 395 | 779 / 890 / 1,079 |
| host port | 180 | 1,093 | 306 / 571 / 839 |
| CSTORE bus (`cs_core`) | 144 | 441 | 218 / 1,153 / 1,300 |
| core 0 register file | 115 | 1,626 | 737 / 849 / 967 (y 45-287) |

- **Blocks that join the two cores carry far more than their size:** the mailbox (0.85 overflow
  per cell), `imem0`'s wrapper (0.89), the data memory wrapper (0.49) and CSTORE. Core 0 sits
  left, core 1 right, so every bus between them crosses the band horizontally.
- **Core 0's register file was placed in the gap between the two instruction memories**
  (x 737-967, bottom), away from core 0's datapath (x 113-730). Its read and write buses run
  hundreds of µm sideways.
- **`imem0`'s write data comes from the right:** e.g. `u_imem0.b_din[8]` runs from x 1,156 to
  x 367 (CSTORE from either core and the host load land on one mux).
- The serial units and stall units barely contribute.
