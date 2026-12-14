#!/usr/bin/env python3
"""wsta.py CELLS_SIM JSON [N] [regex...]: weighted static timing over a yosys synth_xilinx JSON,
using the specify arcs of cells_sim.v (the delays abc9 maps with; no routing). Start: FF Q (clk->Q)
and RAM outputs via their read-address arcs; end: FF D/CE/R/S + setup, RAM write pins + setup.
DSP48E1 (no multiplier): registered P is a start, A/B/C/CE/RST endpoints (CE/RST setup assumed
400 ps); an unregistered P is combinational from A/B/C.
Prints the N worst endpoint groups (register name) with arrival (ps) and the start register;
with regexes, the worst per regex, and the worst path in full."""
import json, re, sys
from collections import defaultdict
sys.setrecursionlimit(200000)
src = open(sys.argv[1]).read()
arcs = defaultdict(dict)       # type -> {(inpin, inbit|None, outpin, outbit|None): ps}
setup = defaultdict(dict)      # type -> {pin: ps}
clkq = {}
for m in re.finditer(r"^module (\w+)\b(.*?)^endmodule", src, re.S | re.M):
    t, body = m.group(1), m.group(2)
    for a in re.finditer(r"\(\s*(\w+)(?:\[(\d+)\])?\s*\*?=>\s*\(?\s*(\w+)(?:\[(\d+)\])?[^)]*\)?\s*\)\s*=\s*([^;]+);", body):
        ip, ib, op, ob, d = a.groups()
        try: v = max(int(x) for x in re.findall(r"\d+", re.sub(r"/\*.*?\*/", "", d))[:1] or [0])
        except ValueError: continue
        v = sum(int(x) for x in re.findall(r"\b\d+\b", re.sub(r"/\*.*?\*/", "", d)))
        k = (ip, None if ib is None else int(ib), op, None if ob is None else int(ob))
        arcs[t][k] = max(arcs[t].get(k, 0), v)
    for s in re.finditer(r"\$setup\(\s*(\w+)(?:\[\d+\])?\s*,[^,]*,\s*(?:/\*.*?\*/)?\s*(\d+)\)", body):
        setup[t][s.group(1)] = max(setup[t].get(s.group(1), 0), int(s.group(2)))
    q = re.search(r"posedge C\s*=>\s*\(Q[^)]*\)\)\s*=\s*(\d+)", body)
    if q: clkq[t] = int(q.group(1))
j = json.load(open(sys.argv[2]))
mod = next(v for v in j["modules"].values() if v.get("attributes", {}).get("top"))
N = int(sys.argv[3]) if len(sys.argv) > 3 else 25
rx = [re.compile(r) for r in sys.argv[4:]]
names = {}
for n, d in mod["netnames"].items():
    for b in d["bits"]:
        if isinstance(b, int) and (b not in names or (names[b].startswith("$") and not n.startswith("$"))
                                   or (n.startswith("$") == names[b].startswith("$") and len(n) < len(names[b]))):
            names[b] = n
drv = {}
for cn, c in mod["cells"].items():
    for p, bits in c["connections"].items():
        if c["port_directions"].get(p) == "output":
            for i, b in enumerate(bits):
                if isinstance(b, int): drv[b] = (cn, p, i)
def arc(t, ip, ib, op, ob):
    a = arcs.get(t, {})
    for k in ((ip, ib, op, ob), (ip, None, op, ob), (ip, ib, op, None), (ip, None, op, None)):
        if k in a: return a[k]
    return None
def pint(c, k, dflt):
    v = c.get("parameters", {}).get(k)
    if v is None: return dflt
    v = str(v)
    try: return int(v, 2) if set(v) <= set("01") else int(v)
    except ValueError: return dflt
# DSP48E1 without the multiplier (USE_MULT NONE; the only kind in this design), from the
# timing functions of cells_sim.v: registered-input setups, PREG clock-to-out, combinational
# A/B/C -> P. CE/RST pins: no figure in the model; 400 ps assumed.
DSP_SETUP_REG = {"A": 254, "B": 324, "C": 168}
DSP_SETUP_PREG = {"A": 1441, "B": 1428, "C": 1244}
DSP_COMB = {"A": 1523, "B": 1509, "C": 1325}
DSP_REGARR = {"A": 1632, "B": 1616, "C": 1687}
DSP_CTRL_SETUP = 400
def dsp_regs(c):
    return {"A": pint(c, "AREG", 1) != 0, "B": pint(c, "BREG", 1) != 0, "C": pint(c, "CREG", 1) != 0,
            "P": pint(c, "PREG", 1) != 0}
memo = {}
def arr(b):
    if b in memo: return memo[b]
    if b not in drv: memo[b] = (0, None, names.get(b, "?")); return memo[b]
    cn, op, ob = drv[b]; c = mod["cells"][cn]; t = c["type"]
    if t.startswith("FD"):
        import os
        ex = os.environ.get("EXCL")
        v0 = -10**6 if ex and re.search(ex, names.get(b, "?")) else clkq.get(t, 303)
        memo[b] = (v0, None, names.get(b, "?")); return memo[b]
    if t == "DSP48E1" and op in ("P", "PCOUT"):
        rg = dsp_regs(c)
        if rg["P"]:
            memo[b] = (329, None, names.get(b, "?") + "(DSP P)"); return memo[b]
        memo[b] = (0, None, "loop"); best = (0, None, "?")
        for ip in ("A", "B", "C"):
            if rg[ip]:
                if DSP_REGARR[ip] > best[0]: best = (DSP_REGARR[ip], None, f"{ip}REG(DSP)")
                continue
            for x in c["connections"].get(ip, []):
                if isinstance(x, int):
                    a = arr(x)
                    if a[0] + DSP_COMB[ip] > best[0]: best = (a[0] + DSP_COMB[ip], x, a[2])
        memo[b] = best; return best
    memo[b] = (0, None, "loop")
    best = (0, None, names.get(b, "?"))
    for ip, bits in c["connections"].items():
        if c["port_directions"].get(ip) != "input": continue
        for ib, x in enumerate(bits):
            if not isinstance(x, int): continue
            d = arc(t, ip, ib, op, ob)
            if d is None: continue
            a = arr(x)
            if a[0] + d > best[0]: best = (a[0] + d, x, a[2])
    memo[b] = best; return best
grp = defaultdict(lambda: (0, None, "", ""))
for cn, c in mod["cells"].items():
    t = c["type"]
    if t == "DSP48E1":
        rg = dsp_regs(c); g = "DSP:" + cn[-40:]
        for p, bits in c["connections"].items():
            if c["port_directions"].get(p) != "input" or p == "CLK": continue
            if p in ("A", "B", "C"):
                if rg[p]: su = DSP_SETUP_REG[p]
                elif rg["P"]: su = DSP_SETUP_PREG[p]
                else: continue            # combinational into P: timed through arr()
            elif p.startswith("CE") or p.startswith("RST"): su = DSP_CTRL_SETUP
            else: continue
            for x in bits:
                if isinstance(x, int):
                    a = arr(x); v = a[0] + su
                    if v > grp[g][0]: grp[g] = (v, x, a[2], p)
        continue
    if not (t.startswith("FD") or t.startswith("RAM")): continue
    if t.startswith("FD"):
        q = c["connections"]["Q"][0]; g = names.get(q, "$anon")
    else:
        g = "RAM:" + cn[-30:]
    for p, bits in c["connections"].items():
        if c["port_directions"].get(p) != "input" or p in ("C", "WCLK"): continue
        su = setup[t].get(p, None)
        if su is None and not t.startswith("FD"): continue
        for x in bits:
            if isinstance(x, int):
                a = arr(x); v = a[0] + (su or 0)
                if v > grp[g][0]: grp[g] = (v, x, a[2], p)
def trace(b):
    out = []
    while b is not None:
        out.append(names.get(b, "?") + f" @{memo[b][0]}" + (f" [{mod['cells'][drv[b][0]]['type']}]" if b in drv else ""))
        b = memo[b][1]
    return out
import os
if os.environ.get('DUMP'):
    json.dump({g: [v[0], v[2], v[3]] for g, v in grp.items()}, open(os.environ['DUMP'], 'w'))
if rx:
    sel = {}
    for g, v in grp.items():
        for r in rx:
            if r.search(g) and v[0] > sel.get(r.pattern, (0,))[0]: sel[r.pattern] = (v[0], v[1], v[2], v[3], g)
    for k, v in sorted(sel.items(), key=lambda x: -x[1][0]):
        print(f"{v[0]:6d} ps  {k:20s} {v[4]}.{v[3]} from {v[2]}")
else:
    items = sorted(grp.items(), key=lambda x: -x[1][0])
    for g, v in items[:N]: print(f"{v[0]:6d} ps  {g:28s}.{v[3]:3s} from {v[2]}")
    g, v = items[0]
    print("worst path:", " <- ".join(trace(v[1])))
