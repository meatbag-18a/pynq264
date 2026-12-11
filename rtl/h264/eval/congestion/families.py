#!/usr/bin/env python3
"""Group place-metrics' worst paths by start/end register (RTL names).

  families.py <yosys_index.pkl> <place_metrics.txt>...

yosys_index.pkl comes from yosys_index.py on the same top.json. A path's start
and end are named by the visible net on the flip-flop's Q (e.g.
core.u_x.u_ldc.h[13][18]); counts per (start, end register) with worst slack
and mean delay/route/hops/wire.
"""
import sys, pickle, collections, re
I = pickle.load(open(sys.argv[1], 'rb'))
cells, bitname = I['cells'], I['bitname']
def regname(cell):
    c = cells.get(cell)
    if not c:
        return '?' + cell[:50]
    for p in ('Q', 'O', 'CO', 'P', 'DOADO', 'DOBDO'):
        for b in c['conns'].get(p, ()):
            if b in bitname:
                return re.sub(r'(\[\d+\])+$', '', bitname[b][0])
    return '?' + cell[:50]
for f in sys.argv[2:]:
    print('==', f)
    fam = collections.defaultdict(list)
    for l in open(f):
        p = l.rstrip('\n').split('\t')
        if len(p) < 13 or not p[0].isdigit():
            continue
        end = p[12].rsplit('.', 1)[0]
        fam[(regname(p[11]), regname(end))].append([float(p[1]), float(p[2]), float(p[3]), int(p[4]), int(p[5])])
    for k, v in sorted(fam.items(), key=lambda kv: min(x[0] for x in kv[1])):
        n = len(v)
        m = [sum(x[i] for x in v) / n for i in range(1, 5)]
        print(f"{n:4d} worst {min(x[0] for x in v):7.3f} delay {m[0]:6.2f} route {m[1]:6.2f} hops {m[2]:5.1f} wire {m[3]:6.1f}  {k[0]} -> {k[1]}")
