#!/usr/bin/env python3
"""After -o carry-trim=on: which dropped carry positions' LUT bels hold other logic.

    rtl/h264/eval/carry/freed_luts.py routed.json   (nextpnr --write after placement)
"""
import collections
import json
import re
import sys

d = json.load(open(sys.argv[1]))
cells = d["modules"][next(iter(d["modules"]))]["cells"]
at = collections.defaultdict(list)
for cn, c in cells.items():
    b = c.get("attributes", {}).get("NEXTPNR_BEL", "")
    m = re.match(r"(.*)[./]([A-H])([56])LUT$", b.strip())
    if m:
        at[(m.group(1), m.group(2))].append((m.group(3), cn))
n = used = 0
for cn, c in cells.items():
    if c["type"] != "CARRY4":
        continue
    b = c.get("attributes", {}).get("NEXTPNR_BEL", "")
    m = re.match(r"(.*)[./]CARRY4$", b.strip())
    if not m:
        continue
    site = m.group(1)
    for z in range(4):
        if c["connections"].get(f"S{z}") or c["connections"].get(f"DI{z}"):
            continue
        n += 1
        occ = at.get((site, "ABCD"[z]), [])
        if occ:
            used += 1
            print(f"{cn} z{z} at {site}: " + ", ".join(f"{h}LUT {x}" for h, x in occ))
print(f"dropped positions: {n}, with other logic in their LUT: {used}")
