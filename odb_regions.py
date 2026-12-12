"""
OpenROAD odb script: placement regions for blocks of the design (FlexPIO v3, 2026-12-10).

The synthesised netlist is flat (cells are called _12345_), so a cell's RTL block is found the way
tools/congestion.py does it: from the nearest net that still carries an RTL name (a multi-source
breadth-first search over the netlist, skipping nets with more than 40 pins such as clock and
reset). Each region is "name:x0,y0,x1,y1:regex" (µm); every cell whose block name matches the
regex is added to that region, which global and detailed placement then keep it inside.

Why: the v3 feature set overflowed global routing on Metal3 (the only horizontal layer) because
each core's logic spread over the whole die; a core kept next to its own memories needs far fewer
long horizontal wires.
"""
import collections
import re

import click
import odb
from reader import click_odb


def block_of(name):
    n = name.replace("\\", "")
    if re.match(r"^(_\d+_|net\d+|clknet.*|ANTENNA.*|.*fanout\d+|.*wire\d+|load_slew\d+|rebuffer\d+)$", n):
        return None
    m = re.match(r"(g_core\[\d\]\.u_core(\.u_\w+)?|u_\w+|[A-Za-z_]+)", n)
    return m.group(1) if m else None


def make_region(block, name):
    if hasattr(odb.dbRegion, "create"):
        return odb.dbRegion.create(block, name)
    return odb.dbRegion_create(block, name)


def make_box(region, x0, y0, x1, y1):
    if hasattr(odb.dbBox, "create"):
        return odb.dbBox.create(region, x0, y0, x1, y1)
    return odb.dbBox_create(region, x0, y0, x1, y1)


@click.command()
@click.option("--region", "regions", multiple=True, help="name:x0,y0,x1,y1:regex (µm)")
@click_odb
def regions(reader, regions):
    block = reader.block
    dbu = block.getDbUnitsPerMicron()

    # nets -> instances, instances -> nets
    net_insts = {}
    inst_nets = collections.defaultdict(list)
    for net in block.getNets():
        if net.getSigType() in ("POWER", "GROUND"):
            continue
        insts = [it.getInst() for it in net.getITerms()]
        net_insts[net.getName()] = insts
        for i in insts:
            inst_nets[i.getName()].append(net.getName())

    label = {}
    frontier = []
    for name, insts in net_insts.items():
        b = block_of(name)
        if b:
            for i in insts:
                if i.getName() not in label and not i.isBlock():
                    label[i.getName()] = b
                    frontier.append(i.getName())
    while frontier:
        nxt = []
        for c in frontier:
            for n in inst_nets[c]:
                insts = net_insts[n]
                if len(insts) > 40:
                    continue
                for i in insts:
                    if i.getName() not in label and not i.isBlock():
                        label[i.getName()] = label[c]
                        nxt.append(i.getName())
        frontier = nxt
    print(f"[regions] labelled {len(label)} instances")

    for spec in regions:
        name, box, pattern = spec.split(":", 2)
        x0, y0, x1, y1 = [int(round(float(v) * dbu)) for v in box.split(",")]
        region = make_region(block, name)
        make_box(region, x0, y0, x1, y1)
        # global placement (gpl) only places groups that belong to a power domain, each inside its
        # region; detailed placement keeps group members in their region
        group = odb.dbGroup.create(region, name) if hasattr(odb.dbGroup, "create") else odb.dbGroup_create(region, name)
        pd = odb.dbPowerDomain.create(block, name) if hasattr(odb.dbPowerDomain, "create") else odb.dbPowerDomain_create(block, name)
        pd.setGroup(group)
        rx = re.compile(pattern)
        n = 0
        for inst in block.getInsts():
            b = label.get(inst.getName())
            # only movable standard cells: macros (the SRAMs, labelled through their nets) and
            # anything pre-placed (tap cells, FIRM / FIXED) stay out of the groups
            movable = inst.getPlacementStatus() not in ("FIRM", "LOCKED", "FIXED", "COVER")
            if b is not None and rx.match(b) and movable and not inst.getMaster().isBlock():
                group.addInst(inst)
                n += 1
        print(f"[regions] {name}: {n} instances in ({box}) for /{pattern}/")


if __name__ == "__main__":
    regions()
