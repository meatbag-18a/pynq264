#!/usr/bin/env python3
"""depth.py JSON [regex...]: logic depth (LUT/CARRY4/MUXF/INV cells, like yosys ltp) in front of the
D/CE/R/S pins of flip-flops, grouped by the register name of the Q net (index stripped); with
regexes only matching groups. Also reports per group the deepest start register."""
import json, re, sys
from collections import defaultdict
sys.setrecursionlimit(100000)
j = json.load(open(sys.argv[1]))
m = next(v for v in j["modules"].values() if v.get("attributes", {}).get("top"))
SEQ = ("FD", "RAM", "SRL", "DSP")
names = {}
for n, d in m["netnames"].items():
    if n.startswith("$"): continue
    for b in d["bits"]:
        if isinstance(b, int) and (b not in names or len(n) < len(names[b])): names[b] = n
drv = {}
for cn, c in m["cells"].items():
    for p, bits in c["connections"].items():
        if c["port_directions"].get(p) == "output":
            for b in bits:
                if isinstance(b, int): drv[b] = cn
memo = {}
def depth(b):
    if b in memo: return memo[b]
    cn = drv.get(b)
    if cn is None or m["cells"][cn]["type"].startswith(SEQ):
        memo[b] = (0, names.get(b, "?")); return memo[b]
    memo[b] = (0, "loop")
    c = m["cells"][cn]; best = (0, names.get(b, "?"))
    for p, bits in c["connections"].items():
        if c["port_directions"].get(p) == "input":
            for x in bits:
                if isinstance(x, int):
                    d = depth(x)
                    if d[0] >= best[0]: best = d
    memo[b] = (best[0] + 1, best[1]); return memo[b]
grp = defaultdict(lambda: (0, ""))
for cn, c in m["cells"].items():
    if not c["type"].startswith("FD"): continue
    q = c["connections"]["Q"][0]; g = names.get(q, "$anon")
    for p in ("D", "CE", "R", "S"):
        for x in c["connections"].get(p, []):
            if isinstance(x, int):
                d = depth(x)
                if d[0] > grp[g][0]: grp[g] = d
rx = [re.compile(r) for r in sys.argv[2:]]
out = defaultdict(lambda: (0, ""))
for g, d in grp.items():
    if rx:
        for r in rx:
            if r.search(g) and d[0] > out[r.pattern][0]: out[r.pattern] = d
    else: out[g] = d
for g, d in sorted(out.items(), key=lambda x: -x[1][0])[:40]: print(f"{d[0]:3d}  {g:30s} from {d[1]}")
