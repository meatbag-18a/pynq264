#!/usr/bin/env python3
"""Evaluate -o region floorplans against a placed design (demand) and prjxray's tile grid (capacity).

plan.py <placed.pkl from congestion/pnr_index.py> <plan name>[,<plan>]|all [labels.tsv from -o region-labels]
plan.py --args <plan name>   (prints the -o region options of the plan, without the default capture regions)
plan.py --args-all <plan>    (the capture regions b. / fe. too: CAP below, or the plan's own b. / fe. entries)

Plans are in PLANS below (each a list of (prefix, rect)); the capture regions b. / fe. are part of
every plan. Labelling emulates the fork (soft_regions.cc): a cell takes the longest prefix matching
its own name, else a net it drives, else the majority of its neighbours over nets of <= 64 pins,
to a fixed point; a hierarchical name that matches no prefix is a label of its own (votes, but is
not constrained). Demand per region: the LUT positions, FF, CARRY4, LUT-RAM, BRAM36-eq and DSP of
its cells in the given placement (LUT positions as occupied there, cp25 at -o lut-density=0.72).
Capacity: CLB tiles (8 LUT positions, 4 of them SLICEM in a CLBLM), carry-chain sites (1 per CLB
tile), RAMB36 sites (1 per BRAM tile), DSP48E1 (2 per DSP tile) whose tile X/Y is inside the
rectangle. Also: an estimate of the combined fill where regions overlap (each region's LUT demand
spread evenly over its own LUT sites, summed per tile), and with a labels file from the fork the
agreement of the fork's labels with this emulation."""
import json, os, pickle, re, sys, collections

CAP = [('b.', (119, 0, 183, 103)), ('fe.', (119, 0, 183, 103))]
PLANS = {}  # filled in by plans.py
import sys as _s; _d = os.path.dirname(os.path.abspath(__file__)) if "__file__" in globals() else "rtl/h264/eval/floorplan"
exec(open(os.path.join(_d, "plans.py")).read())

def grid():
    db = os.environ.get('PRJXRAY_DB_DIR') or 'build/handoff/cp25/tools/db'
    g = json.load(open(db + '/zynq7/xc7z020/tilegrid.json'))
    T = []
    for t in g.values():
        ty = t['type']; x, y = t['grid_x'], t['grid_y']
        if ty in ('CLBLM_L', 'CLBLM_R'): T.append((x, y, 'clb', 1))
        elif ty in ('CLBLL_L', 'CLBLL_R'): T.append((x, y, 'clb', 0))
        elif ty in ('BRAM_L', 'BRAM_R'): T.append((x, y, 'bram', 0))
        elif ty in ('DSP_L', 'DSP_R'): T.append((x, y, 'dsp', 0))
    return T
TILES = grid()

def inside(r, x, y): return r[0] <= x <= r[2] and r[1] <= y <= r[3]
def capacity(r):
    c = collections.Counter()
    for x, y, k, m in TILES:
        if not inside(r, x, y): continue
        if k == 'clb': c['pos'] += 8; c['slicem'] += 4 * m; c['chain'] += 1
        elif k == 'bram': c['bram'] += 1
        else: c['dsp'] += 2
    return c

def load(pkl):
    d = pickle.load(open(pkl, 'rb'))
    cells = d['cells']; bn = d['bitname']
    fan = collections.Counter(); drives = {}
    for n, (t, bel, conn, dirs) in cells.items():
        for p, bits in conn.items():
            for b in bits:
                if isinstance(b, int): fan[b] += 1
    nb = collections.defaultdict(list)
    for n, (t, bel, conn, dirs) in cells.items():
        for p, bits in conn.items():
            for b in bits:
                if isinstance(b, int) and fan[b] <= 64: nb[b].append(n)
    return cells, bn, fan, nb

def label(cells, bn, fan, nb, prefixes):
    pre = sorted(prefixes, key=len, reverse=True)
    def match(name):
        for p in pre:
            if name.startswith(p): return p
        if name and name[0] != '$' and '.' in name:
            return '~' + '.'.join(name.split('.')[:3])  # a label of its own
        return None
    lab = {}
    for n, (t, bel, conn, dirs) in cells.items():
        l = match(n)
        if l is None:
            for p, bits in conn.items():
                if dirs.get(p) not in ('o', 'output'): continue
                for b in bits:
                    if isinstance(b, int) and b in bn:
                        l = match(bn[b])
                        if l: break
                if l: break
        if l: lab[n] = l
    while True:
        new = {}
        for n, (t, bel, conn, dirs) in cells.items():
            if n in lab: continue
            c = collections.Counter()
            for p, bits in conn.items():
                for b in bits:
                    if isinstance(b, int) and fan[b] <= 64:
                        for m in nb[b]:
                            if m in lab: c[lab[m]] += 1
            if c: new[n] = max(sorted(c), key=lambda k: c[k])
        if not new: break
        lab.update(new)
    return lab

def demand(cells, lab):
    D = collections.defaultdict(collections.Counter); pos = collections.defaultdict(set)
    for n, (t, bel, conn, dirs) in cells.items():
        l = lab.get(n)
        if l is None: continue
        d = D[l]
        if t == 'SLICE_LUTX':
            d['lut'] += 1
            if bel: pos[l].add((bel[0], bel[1], bel[2].split('.')[0], bel[2].split('.')[1][0]))
            if 'WE' in conn: d['lutram'] += 1
        elif t == 'SLICE_FFX': d['ff'] += 1
        elif t == 'CARRY4': d['carry'] += 1
        elif t.startswith('RAMB36'): d['bram'] += 1
        elif t.startswith('RAMB18'): d['bram'] += 0.5
        elif t.startswith('DSP48'): d['dsp'] += 1
    for l in pos: D[l]['pos'] = len(pos[l])
    return D

def with_cap(regs):
    # the capture regions b. / fe.: CAP, unless the plan gives its own (D93f shrinks the capture rectangle)
    own = {p for p, r in regs}
    return [c for c in CAP if c[0] not in own] + regs

def evaluate(name, regs, cells, bn, fan, nb, labels_file=None):
    regs = with_cap(regs)
    lab = label(cells, bn, fan, nb, [p for p, r in regs])
    D = demand(cells, lab)
    print(f'\n=== plan {name}')
    print('    ' + ' '.join(f'-o region={p}:{r[0]},{r[1]},{r[2]},{r[3]}' for p, r in regs if (p, r) not in CAP))
    # per region (prefixes sharing a rectangle)
    groups = collections.OrderedDict()
    for p, r in regs:
        if r is not None: groups.setdefault(r, []).append(p)
    print(f'{"region (prefixes)":44s} {"rect":18s} {"LUTpos":>13s} {"fill":>5s} {"LRAM/SLM":>11s} {"CY4/chain":>11s} {"BRAM":>10s} {"DSP":>9s}')
    rows = []
    for r, ps in groups.items():
        c = capacity(r); d = collections.Counter()
        for p in ps: d.update(D[p])
        f = d['pos'] / c['pos'] if c['pos'] else 0
        rows.append((ps, r, d, c, f))
        names = ' '.join(p.replace('enc.core.', '') for p in ps)
        print(f'{names[:44]:44s} {str(r).replace(" ", ""):18s} {d["pos"]:6d}/{c["pos"]:6d} {100*f:4.0f}% {d["lutram"]:5d}/{c["slicem"]:5d} {d["carry"]:5d}/{c["chain"]:5d} {d["bram"]:4.1f}/{c["bram"]:4d} {d["dsp"]:4d}/{c["dsp"]:4d}'
              + ('  BRAM<15%spare' if d['bram'] and d['bram'] * 1.15 > c['bram'] else '')
              + ('  DSP<15%spare' if d['dsp'] and d['dsp'] * 1.15 > c['dsp'] else ''))
    free = collections.Counter()
    for l, d in D.items():
        if l.startswith('~'): free['pos'] += d['pos']; free['bram'] += d['bram']; free['dsp'] += d['dsp']
    big = sorted(((l, d['pos']) for l, d in D.items() if l.startswith('~')), key=lambda kv: -kv[1])[:8]
    print(f'unconstrained: {free["pos"]} LUT positions, {free["bram"]} BRAM, {free["dsp"]} DSP; largest: ' + ', '.join(f'{l[1:]} {k}' for l, k in big))
    # BRAM / DSP where regions overlap: for every set of regions, their demand against the sites of the union of
    # their rectangles (Hall's condition for a legal assignment); the worst set per type.
    import itertools
    sites = [(x, y, k) for x, y, k, m in TILES if k in ('bram', 'dsp')]
    for k in ('bram', 'dsp'):
        worst = None
        idx = [i for i, row in enumerate(rows) if row[2][k]]
        for n in range(1, len(idx) + 1):
            for sub in itertools.combinations(idx, n):
                dem = sum(rows[i][2][k] for i in sub)
                cap = sum(2 if k == 'dsp' else 1 for x, y, kk in sites if kk == k and any(inside(rows[i][1], x, y) for i in sub))
                r = dem / cap if cap else float("inf")
                if worst is None or r > worst[0]: worst = (r, dem, cap, sub)
        if worst:
            print(f'  {k}: tightest set of regions {[str(rows[i][1]).replace(" ", "") for i in worst[3]]}: {worst[1]:.1f} of {worst[2]} sites ({100*(1-worst[0]):.0f}% spare)')
    # combined fill: water-filling. Each region (and the unconstrained cells, over the whole device) pours its LUT
    # demand into its own tiles up to a common level above what the others put there, repeated until it settles; a
    # crude model of the spreader with regions (it ignores connectivity: the most even fill the rectangles allow).
    clb = [(x, y) for x, y, k, m in TILES if k == 'clb']
    who = [(r, d['pos'], [t for t in clb if inside(r, *t)]) for ps, r, d, c, f in rows]
    who.append(((0, 0, 999, 999), free['pos'], clb))
    load = [collections.Counter() for _ in who]
    tot = collections.Counter()
    for it in range(40):
        for i, (r, dem, ts) in enumerate(who):
            oth = {t: tot[t] - load[i][t] for t in ts}
            lo, hi = 0.0, 64.0
            for _ in range(50):
                L = (lo + hi) / 2
                if sum(max(0.0, L - o) for o in oth.values()) < dem: lo = L
                else: hi = L
            new = {t: max(0.0, hi - oth[t]) for t in ts}
            for t in ts: tot[t] = oth[t] + new[t]
            load[i] = collections.Counter(new)
    tot = collections.Counter()
    for L in load: tot.update(L)
    for (ps, r, d, c, f), (rr, dem, ts) in zip(rows, who):
        v = sorted(tot[t] / 8 for t in ts)
        print(f'  combined fill in {str(r).replace(" ", ""):18s}: mean {100*sum(v)/len(v):4.0f}%, max {100*v[-1]:4.0f}%; tiles above 80%: {sum(1 for a in v if a > 0.8)} of {len(v)}')
    v = sorted(tot[t] / 8 for t in clb)
    print(f'  device: {sum(tot.values()):.0f} LUT positions in {8*len(clb)}, mean {100*sum(v)/len(v):.0f}%, max {100*v[-1]:.0f}%, tiles above 80%: {sum(1 for a in v if a > 0.8)}')
    if labels_file:
        fork = {}
        for l in open(labels_file):
            n, p, c = l.rstrip('\n').split('\t'); fork[n] = (p, c == '1')
        agree = collections.Counter(); per = collections.defaultdict(collections.Counter)
        for n in cells:
            if n not in fork: agree['not in labels file'] += 1; continue
            mine = lab.get(n, '-'); mine = '-' if mine.startswith('~') else mine
            agree['same' if mine == fork[n][0] else 'differ'] += 1
            per[fork[n][0]]['cells'] += 1; per[fork[n][0]]['constrained'] += fork[n][1]
            if mine != fork[n][0]: per[fork[n][0]]['differ'] += 1
        print('  fork labels vs emulation:', dict(agree))
        for p in sorted(per): print(f'    {p:24s} cells {per[p]["cells"]:6d} constrained {per[p]["constrained"]:6d} label differs {per[p]["differ"]:5d}')
    return rows

def args(name):
    return ' '.join(f'-o region={p}:{r[0]},{r[1]},{r[2]},{r[3]}' for p, r in PLANS[name])

if __name__ == "__main__" and sys.argv[1] != "--none":
    if sys.argv[1] == '--args':  # plan.py --args <plan>: the core's -o region options (without the capture's)
        print(' '.join(f'-o region={p}:{r[0]},{r[1]},{r[2]},{r[3]}' for p, r in PLANS[sys.argv[2]] if p not in ('b.', 'fe.')))
        sys.exit(0)
    if sys.argv[1] == '--args-all':  # every -o region option, the capture's first
        print(' '.join(f'-o region={p}:{r[0]},{r[1]},{r[2]},{r[3]}' for p, r in with_cap(PLANS[sys.argv[2]]))); sys.exit(0)
    cells, bn, fan, nb = load(sys.argv[1])
    names = list(PLANS) if sys.argv[2] == 'all' else sys.argv[2].split(',')
    for n in names: evaluate(n, PLANS[n], cells, bn, fan, nb, sys.argv[3] if len(sys.argv) > 3 else None)
