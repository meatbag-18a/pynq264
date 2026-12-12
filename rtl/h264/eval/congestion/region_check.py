#!/usr/bin/env python3
"""Check nextpnr's -o region matching and result (fork soft_regions.cc, closure plan A2).

region_check.py <placed.pkl from pnr_index.py> <labels from -o region-labels> [x0,y0,x1,y1] [<pkl>.lab from hier_labels.py]

Per prefix of the labels file: cells, LUT positions they occupy in the placement, and
with a rectangle (tile grid, inclusive) how many of the constrained cells lie inside it.
With a .lab file: agreement of the fork's top-level prefix (text before the first '.')
with the reference labelling, over the cells both know."""
import pickle, sys, collections
cells = pickle.load(open(sys.argv[1], 'rb'))['cells']
lab = {}; con = {}
for l in open(sys.argv[2]):
    n, p, c = l.rstrip('\n').split('\t'); lab[n] = p; con[n] = c == '1'
rect = [int(v) for v in sys.argv[3].split(',')] if len(sys.argv) > 3 and sys.argv[3] != '-' else None
ref = pickle.load(open(sys.argv[4], 'rb')) if len(sys.argv) > 4 else None
print(f'{len(lab)} cells in the labels file, {len(cells)} in the placement, {len(set(lab) & set(cells))} in both')
n = collections.Counter(); pos = collections.defaultdict(set); inside = collections.Counter(); outside = collections.Counter()
types_out = collections.Counter()
for name, (t, bel, conn, dirs) in cells.items():
    p = lab.get(name)
    if p is None or p == '-': continue
    n[p] += 1
    if bel is None: continue
    if t == 'SLICE_LUTX': pos[p].add((bel[0], bel[1], bel[2][:-4]))
    if rect and con[name]:
        if rect[0] <= bel[0] <= rect[2] and rect[1] <= bel[1] <= rect[3]: inside[p] += 1
        else: outside[p] += 1; types_out[t] += 1
for p in sorted(n):
    s = f'{p:16s} {n[p]:6d} cells, {len(pos[p]):6d} LUT positions'
    if rect: s += f'; constrained: {inside[p]} inside X{rect[0]}..{rect[2]} Y{rect[1]}..{rect[3]}, {outside[p]} outside'
    print(s)
if types_out: print('constrained cells outside, by type:', dict(types_out))
if ref:
    agree = collections.Counter(); refpos = collections.defaultdict(set); forkpos = collections.defaultdict(set)
    for name, (t, bel, conn, dirs) in cells.items():
        r = ref.get(name, '?').split('.')[0]
        f = lab.get(name, '?'); f = f.split('.')[0] if f not in ('-', '?') else f
        agree[(r, f)] += 1
        if t == 'SLICE_LUTX' and bel is not None:
            refpos[r].add((bel[0], bel[1], bel[2][:-4])); forkpos[f].add((bel[0], bel[1], bel[2][:-4]))
    print('cells by (reference top prefix, fork top prefix; - = no -o region prefix, ? = not labelled / not in file):')
    for k, v in sorted(agree.items(), key=lambda kv: -kv[1]): print(f'  ref {k[0]:3s} fork {k[1]:3s} {v:6d}')
    print('LUT positions by top prefix: reference', {k: len(v) for k, v in refpos.items()}, 'fork', {k: len(v) for k, v in forkpos.items()})
