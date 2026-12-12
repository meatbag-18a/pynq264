#!/usr/bin/env python3
"""sinks.py JSON NETNAME[bit]: sink cells of a net, grouped by the named net their output drives (prefix)."""
import json, re, sys
from collections import Counter
j = json.load(open(sys.argv[1]))
m = next(v for v in j["modules"].values() if v.get("attributes", {}).get("top"))
mt = re.match(r"(.*?)(?:\[(\d+)\])?$", sys.argv[2])
bit = m["netnames"][mt.group(1)]["bits"][int(mt.group(2) or 0)]
names = {}
for n, d in m["netnames"].items():
    for i, b in enumerate(d["bits"]):
        if isinstance(b, int) and (b not in names or (names[b].startswith("$") and not n.startswith("$")) or (not n.startswith('$') and len(n) < len(names[b]))):
            names[b] = n
drv = {}
for cn, c in m["cells"].items():
    for p, bits in c["connections"].items():
        if c["port_directions"].get(p) == "output":
            for b in bits: drv[b] = cn
def outname(cn, depth=0):
    c = m["cells"][cn]
    for p, bits in c["connections"].items():
        if c["port_directions"].get(p) == "output":
            for b in bits:
                n = names.get(b, "?")
                if not n.startswith("$"): return n
                # follow to a single sink
                if depth < 3:
                    for cn2, c2 in m["cells"].items():
                        for p2, b2 in c2["connections"].items():
                            if c2["port_directions"].get(p2) == "input" and b in b2:
                                return "->" + outname(cn2, depth + 1)
    return "$"
cnt = Counter()
for cn, c in m["cells"].items():
    for p, bits in c["connections"].items():
        if c["port_directions"].get(p) == "input" and bit in bits:
            cnt[(c["type"], p if c["type"].startswith("FD") else "", outname(cn))] += 1
for k, v in sorted(cnt.items(), key=lambda x: -x[1])[:60]: print(v, k)
