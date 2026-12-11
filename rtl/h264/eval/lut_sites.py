#!/usr/bin/env python3
"""LUT accounting of a nextpnr-xilinx (himbaechel) packed design.

    rtl/h264/eval/lut_sites.py build/h264/pnr_core/packed.json

The input is the JSON that `nextpnr-himbaechel ... --pack-only --write` writes
(`STAGE=pack` in pnr.sh). nextpnr's "SLICE_LUTX: n/53200" line divides LUT
*cells* by 6LUT *bels*: cells bound for the 5LUT half of a site (every carry
DI feed-through, the second RAMD32 of each pair) count in n, but 5LUT bels are
hidden from the denominator. This script prints:
  - the LUT1 cells by cause (carry S/DI feed-through, inverter, other) and by
    the cell type that drives them;
  - an upper bound on occupied LUT sites (6LUT positions): one per used CARRY4
    position (its S LUT on the 6LUT, its DI LUT on the 5LUT), one per logic
    LUT outside the carry chains (no 5LUT sharing assumed), one per RAMD32
    pair, RAMD64E and SRL.
Needs ~1.3 GB of memory for the h264_core design.
"""
import collections
import json
import re
import sys


def main(path):
    d = json.load(open(path))
    cells = d["modules"][next(iter(d["modules"]))]["cells"]

    def orig(c):
        return c["attributes"].get("X_ORIG_TYPE", c["type"]).strip()

    drv, sink = {}, collections.defaultdict(list)
    for cn, c in cells.items():
        for p, bits in c["connections"].items():
            for b in bits:
                if isinstance(b, str):
                    continue
                if c["port_directions"].get(p) == "output":
                    drv[b] = cn
                else:
                    sink[b].append((cn, p))

    # LUT cells that feed a CARRY4 S or DI pin (they sit in the carry's site)
    in_carry, positions = {}, set()
    for cn, c in cells.items():
        if c["type"] != "SLICE_LUTX":
            continue
        for p, bits in c["connections"].items():
            if c["port_directions"][p] != "output":
                continue
            for b in bits:
                for sc, sp in sink.get(b, []):
                    m = re.match(r"(S|DI)(\d)$", sp)
                    if m and cells[sc]["type"] == "CARRY4":
                        in_carry[cn] = m.group(1)
                        positions.add((sc, m.group(2)))

    luts = [cn for cn, c in cells.items() if c["type"] == "SLICE_LUTX"]
    print(f"SLICE_LUTX cells (nextpnr's utilisation numerator): {len(luts)}")
    print("  by original type:", dict(collections.Counter(orig(cells[cn]) for cn in luts).most_common()))

    cause, by_drv = collections.Counter(), collections.Counter()
    for cn in luts:
        c = cells[cn]
        if orig(c) != "LUT1":
            continue
        m = re.search(r"\$LUT\$.*\$(S|DI|I0|I1)(\[\d+\])?$", cn)
        if "$feed$zero" in cn:
            k = "carry zero feed"
        elif m:
            k = f"feed-through -> {m.group(1)}"
        else:
            init = c["parameters"].get("INIT", "?").lstrip("0") or "0"
            k = {"1": "inverter (LUT1 INIT=01)", "10": "buffer (LUT1 INIT=10)"}.get(init, f"LUT1 INIT={init}")
        cause[k] += 1
        ins = [bits for p, bits in c["connections"].items() if c["port_directions"][p] == "input"]
        b = ins[0][0] if ins and ins[0] else None
        src = drv.get(b) if not isinstance(b, str) else None
        st = "none" if src is None else ("FF" if cells[src]["type"] == "SLICE_FFX" else orig(cells[src]))
        by_drv[(k, st)] += 1
    print(f"LUT1 cells: {sum(cause.values())}")
    for k, v in cause.most_common():
        print(f"  {v:6d}  {k}")
    print("  by driver of the LUT1 input:")
    for (k, st), v in by_drv.most_common():
        if v >= 20:
            print(f"  {v:6d}  {k:28s} <- {st}")

    carry_cells = collections.Counter((orig(cells[cn]), s) for cn, s in in_carry.items())
    outside = collections.Counter(orig(cells[cn]) for cn in luts if cn not in in_carry)
    logic = sum(v for k, v in outside.items() if k.startswith("LUT"))
    dram = (outside["RAMD32"] + 1) // 2 + outside["RAMD64E"]
    srl = outside["SRL16E"]
    print(f"cells in carry sites: {sum(carry_cells.values())} in {len(positions)} positions:",
          dict(sorted(carry_cells.items())))
    total = len(positions) + logic + dram + srl
    print(f"LUT sites, upper bound: {total} = {len(positions)} carry positions + {logic} logic LUTs"
          f" + {dram} LUT-RAM sites + {srl} SRL   ({100 * total / 53200:.1f} % of 53,200)")


if __name__ == "__main__":
    main(sys.argv[1])
