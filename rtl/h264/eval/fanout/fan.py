#!/usr/bin/env python3
"""fan.py JSON [regex]: sinks (cell input pins) per net bit whose name matches regex; without regex the top 30."""
import json, re, sys
from collections import defaultdict
j = json.load(open(sys.argv[1]))
m = next(v for v in j["modules"].values() if v.get("attributes", {}).get("top"))
cnt = defaultdict(int); cells = defaultdict(set)
for cn, c in m["cells"].items():
    for p, bits in c["connections"].items():
        if c["port_directions"].get(p) == "input":
            for b in bits:
                if isinstance(b, int): cnt[b] += 1; cells[b].add(cn)
names = defaultdict(list)
for n, d in m["netnames"].items():
    for i, b in enumerate(d["bits"]):
        if isinstance(b, int): names[b].append(f"{n}[{i}]" if len(d["bits"]) > 1 else n)
if len(sys.argv) > 2:
    rx = re.compile(sys.argv[2]); rows = []
    for b, ns in names.items():
        hit = [n for n in ns if rx.search(n)]
        if hit: rows.append((min(hit, key=len), cnt[b], len(cells[b])))
    for r in sorted(rows): print(f"{r[0]:50s} pins {r[1]:5d} cells {r[2]:5d}")
else:
    for b, c in sorted(cnt.items(), key=lambda x: -x[1])[:40]:
        print(f"{min(names[b], key=len) if names[b] else b:50s} pins {c:5d} cells {len(cells[b]):5d}")
