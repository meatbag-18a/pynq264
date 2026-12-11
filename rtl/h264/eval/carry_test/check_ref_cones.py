#!/usr/bin/env python3
"""check_ref_cones.py top.json: the carry test's reference registers (names r*) must not have a
CARRY4 in their D cone (back to the previous flip-flops). If abc9 merged a reference with the
carry chain it checks, the hardware test would compare that chain with itself. Exits 1 if so."""
import collections
import json
import sys

d = json.load(open(sys.argv[1]))
m = d["modules"]["carry_test_top"]
drv, names = {}, collections.defaultdict(list)
for n, c in m["cells"].items():
    for p, bits in c["connections"].items():
        if c["port_directions"].get(p) == "output":
            for b in bits:
                drv[b] = n
for n, v in m["netnames"].items():
    for b in v["bits"]:
        names[b].append(n)


def has_carry(bit, seen):
    if isinstance(bit, str) or bit in seen:
        return False
    seen.add(bit)
    c = m["cells"].get(drv.get(bit))
    if c is None or c["type"].startswith("FD"):
        return False
    if c["type"] == "CARRY4":
        return True
    return any(has_carry(b, seen) for p, bits in c["connections"].items()
               if c["port_directions"][p] == "input" for b in bits)


bad, ok = collections.Counter(), collections.Counter()
for n, c in m["cells"].items():
    if not c["type"].startswith("FD"):
        continue
    reg = [x for x in names[c["connections"]["Q"][0]] if not x.startswith("$")]
    reg = reg[0].split("[")[0] if reg else ""
    is_reference = reg.startswith("r") and (reg.endswith("_q") or reg.startswith("rcnt"))
    if is_reference:
        (bad if has_carry(c["connections"]["D"][0], set()) else ok)[reg] += 1
print("reference bits independent of the carry chains:", sum(ok.values()), dict(sorted(ok.items())))
if bad:
    print("reference bits computed through a CARRY4:", dict(bad))
    sys.exit(1)
