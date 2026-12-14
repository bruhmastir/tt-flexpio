"""
OpenROAD odb script: an antenna diode right next to chosen macro input pins (FlexPIO v3,
2026-12-14).

Each "--pin inst/pin" (for example u_imem0.u_sram/B_DIN[19]) gets a diode on its net, put on the
nearest cell row to the pin; the detailed placement that follows (librelane_plugin_pin_diodes.py)
makes it legal.

Why: after antenna repair, the Metal3 wires into core 0's instruction-memory write-data pins
B_DIN[19] and B_DIN[29] stayed at 1.82 and 1.72 times the antenna limit (run 49089385232). The
report shows no diode on the gate's Metal3 piece (required ratio 200 there, 94,752 from Metal4
up): the repair's diodes landed far away and joined through Metal4, because the keep-out over
the gap above that memory (FP_OBSTRUCTIONS) leaves no cell rows near those pins. src/config.json
opens a small window in the keep-out above each of the two pins, and this script puts the diode
there.
"""
import click
import odb
from reader import click_odb


def find_inst(block, name):
    inst = block.findInst(name)
    if inst is None:
        for i in block.getInsts():
            if i.getName().replace("\\", "") == name:
                return i
    return inst


@click.command()
@click.option("--pin", "pins", multiple=True, help="inst/pin of a macro input to protect")
@click.option("--cell", required=True, help="diode cell (CELL or CELL/PIN)")
@click_odb
def pin_diodes(reader, pins, cell):
    block = reader.block
    dbu = block.getDbUnitsPerMicron()
    cell_name, _, pin_name = cell.partition("/")
    master = reader.db.findMaster(cell_name)
    if master is None:
        raise SystemExit(f"[pin_diodes] no cell {cell_name}")
    if not pin_name:
        pin_name = [m.getName() for m in master.getMTerms() if m.getSigType() == "SIGNAL"][0]

    for n, spec in enumerate(pins):
        inst_name, pname = spec.rsplit("/", 1)
        inst = find_inst(block, inst_name)
        if inst is None:
            raise SystemExit(f"[pin_diodes] no instance {inst_name}")
        it = inst.findITerm(pname)
        if it is None or it.getNet() is None:
            raise SystemExit(f"[pin_diodes] no connected pin {spec}")
        net = it.getNet()
        found, px, py = it.getAvgXY()
        if not found:
            px, py = inst.getLocation()

        # nearest point on any row (as LibreLane's diodes.py does for macro pins)
        best = None
        for row in block.getRows():
            rb = row.getBBox()
            x = max(min(rb.xMax() - master.getWidth(), px - master.getWidth() // 2), rb.xMin())
            y = rb.yMin()
            d = abs(px - x) + abs(py - y)
            if best is None or d < best[0]:
                best = (d, x, y, row.getOrient(), row)
        d, x, y, orient, row = best
        site_w = row.getSite().getWidth()
        x = row.getBBox().xMin() + ((x - row.getBBox().xMin()) // site_w) * site_w

        name = f"ANTENNA_pin{n}"
        diode = odb.dbInst_create(block, master, name)
        diode.setOrient(orient)
        diode.setLocation(int(x), int(y))
        diode.setPlacementStatus("PLACED")
        diode.findITerm(pin_name).connect(net)
        print(
            f"[pin_diodes] {spec}: net {net.getName()} gets {name} ({cell_name}) at "
            f"({x / dbu:.2f}, {y / dbu:.2f}) µm on row {row.getName()}, {d / dbu:.1f} µm from the pin"
        )


if __name__ == "__main__":
    pin_diodes()
