#!/usr/bin/env python3
"""Logic depth per clock domain of a mapped yosys netlist (write_json after synth_xilinx).

   rtl/enc/syn/depth.py build/top_blk/enc_top.json [TOP]

Timing start points: flip-flop Q, block-RAM / DSP outputs, LUT-RAM / SRL data outputs are
combinational from their address inputs (as in the device), black-box outputs, top inputs.
End points: flip-flop D / CE / R / S, block-RAM / DSP inputs, LUT-RAM / SRL write ports,
black-box inputs, top outputs. An end point's domain is the clock net of its cell (its
`C` / `WCLK` / `CLK*` pin), else "<blackbox>" or "<output>".
Per domain it prints the deepest path counted in LUT levels (LUT and LUT-RAM read = 1,
MUXF7 / MUXF8 = 0, CARRY4 = 0, I/O buffers = 0) and, for the same end point set, in cells as `ltp` counts
them (every LUT / MUXF / CARRY4 = 1), with the start and end of the worst path."""
import json
import sys
from collections import defaultdict

SEQ = ("FD", "RAMB", "DSP48")
data = json.load(open(sys.argv[1]))
mods = data["modules"]
top = sys.argv[2] if len(sys.argv) > 2 else next(n for n, m in mods.items()
                                                  if m.get("attributes", {}).get("top"))
m = mods[top]
names = {}
for n, nd in m["netnames"].items():
    for i, b in enumerate(nd["bits"]):
        if isinstance(b, int) and (b not in names or (n.count("$"), n.count(".")) < (names[b].count("$"), names[b].count("."))):
            names[b] = n if len(nd["bits"]) == 1 else f"{n}[{i}]"


def kind(t):
    if t.startswith("LUT"):
        return "lut"
    if t.startswith(("MUXF", "IBUF", "OBUF", "BUFG", "IOBUF")):
        return "muxf" if t.startswith("MUXF") else "buf"
    if t == "CARRY4":
        return "carry"
    if t.startswith(("RAM32", "RAM64", "RAM128", "RAM256", "SRL")):
        return "lutram"
    if t.startswith(SEQ):
        return "seq"
    return "bb"


driver = {}             # bit -> (cell, kind)
loads = defaultdict(list)
cells = m["cells"]
for cn, c in cells.items():
    for p, bits in c["connections"].items():
        d = c["port_directions"].get(p, "input")
        for b in bits:
            if not isinstance(b, int):
                continue
            if d == "output":
                driver[b] = cn
            else:
                loads[b].append((cn, p))


def clk_of(c):
    for p in ("C", "WCLK", "CLK", "CLKARDCLK", "CLKBWRCLK"):
        if p in c["connections"]:
            b = c["connections"][p][0]
            d = cells.get(driver.get(b, ""))
            while d and kind(d["type"]) == "buf":    # BUFG / IBUF from the I/O mapping: input
                b = next(v[0] for q, v in d["connections"].items() if d["port_directions"][q] == "input")
                d = cells.get(driver.get(b, ""))
            return names.get(b, str(b))
    return None


# combinational inputs of an lutram cell: address pins (read side)
def lutram_comb(p):
    return p.startswith(("ADDR", "A", "DPRA", "RADR")) and not p.startswith("ADDRD")


W = {"lut": (1, 1), "muxf": (0, 1), "buf": (0, 0), "carry": (0, 1), "lutram": (1, 1)}
memo = {}


def depth(cn):
    """(lut levels, cells, start) of the deepest path ending at cell cn's output."""
    if cn in memo:
        return memo[cn]
    memo[cn] = (0, 0, "<loop>")
    c = cells[cn]
    k = kind(c["type"])
    best = (0, 0, f"{cn}")
    for p, bits in c["connections"].items():
        if c["port_directions"].get(p) == "output":
            continue
        if k == "lutram" and not lutram_comb(p):
            continue
        for b in bits:
            if not isinstance(b, int) or b not in driver:
                if isinstance(b, int):
                    best = max(best, (0, 0, "<in> " + names.get(b, str(b))))
                continue
            best = max(best, arrival(driver[b]))
    w = W[k]
    memo[cn] = (best[0] + w[0], best[1] + w[1], best[2])
    return memo[cn]


def arrival(cn):
    k = kind(cells[cn]["type"])
    if k in ("seq", "bb"):
        c = cells[cn]
        o = [v[0] for q, v in c["connections"].items() if c["port_directions"].get(q) == "output" and v]
        return (0, 0, names.get(o[0], cn) if o and k == "seq" else cn)
    return depth(cn)


sys.setrecursionlimit(100000)
res = defaultdict(lambda: [(0, 0, "", ""), (0, 0, "", "")])
for cn, c in cells.items():
    k = kind(c["type"])
    if k in ("lut", "muxf", "carry", "buf"):
        continue
    dom = clk_of(c) if k in ("seq", "lutram") else "<blackbox>"
    for p, bits in c["connections"].items():
        if c["port_directions"].get(p) == "output" or (k == "lutram" and lutram_comb(p)):
            continue
        if p in ("C", "WCLK", "CLK", "CLKARDCLK", "CLKBWRCLK"):
            continue
        for b in bits:
            if isinstance(b, int) and b in driver:
                a = arrival(driver[b])
                r = res[dom]
                if a[0] > r[0][0]:
                    r[0] = (a[0], a[1], a[2], names.get(b, f"{cn}.{p}") + f" ({p})")
                if a[1] > r[1][1]:
                    r[1] = (a[0], a[1], a[2], names.get(b, f"{cn}.{p}") + f" ({p})")
for pn, pd in m["ports"].items():
    if pd["direction"] == "output":
        for b in pd["bits"]:
            if isinstance(b, int) and b in driver:
                a = arrival(driver[b])
                r = res["<output>"]
                if a[0] > r[0][0]:
                    r[0] = (a[0], a[1], a[2], pn)
                if a[1] > r[1][1]:
                    r[1] = (a[0], a[1], a[2], pn)
for dom, (bl, bc) in sorted(res.items()):
    print(f"{dom}: {bl[0]} LUT levels ({bl[1]} cells: {bl[2]} -> {bl[3]}); "
          f"{bc[1]} cells as ltp ({bc[0]} LUT levels: {bc[2]} -> {bc[3]})")
