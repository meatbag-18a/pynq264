#!/usr/bin/env python3
"""Per-block resources, placement spread and block-to-block connections of a placed design.

blocks.py <placed.pkl from congestion/pnr_index.py> [out.tsv]

Block of a cell (the fork's -o region matching, soft_regions.cc / congestion/hier_labels.py):
its own name, else a net it drives, else the majority of its neighbours over nets of at most
64 pins, to a fixed point. Block key (key()): enc.core.<u_*> at depth 3, enc.core.u_x / u_p one
level further; other enc.core names are 'enc.core' (glue); other prefixes at depth 2.
Prints per block: LUT cells, LUT positions, FF, CARRY4, LUT-RAM, BRAM36-eq, DSP, x/y p10..p90,
centroid; then the block-to-block matrix (signal bits, nets of fanout <= 2000; each net counts once
per (driver block, sink block) pair) and, per block, its heaviest partners.
Writes <placed.pkl>.blk (cell -> block) for the other scripts."""
import pickle, sys, collections, re
d = pickle.load(open(sys.argv[1], 'rb')); cells = d['cells']; bn = d['bitname']

def key(name):
    """Block of a hierarchical name, or None."""
    p = [c for c in name.split('.') if c and not c.startswith('$')]
    p = [re.sub(r'\$.*', '', c) for c in p]
    if len(p) < 2: return None
    if p[0] == 'enc' and p[1] == 'core':
        if len(p) < 4 or not p[2].startswith('u_'): return 'enc.core'
        if p[2] in ('u_x', 'u_p') and len(p) >= 5 and p[3].startswith('u_'):
            return '.'.join(p[:4])
        return '.'.join(p[:3])
    if p[0] in ('b', 'fe', 'ps', 'enc'):
        return '.'.join(p[:2]) if len(p) > 2 else p[0]
    return None

fan = collections.Counter()
for n, (t, bel, conn, dirs) in cells.items():
    for p, bits in conn.items():
        for b in bits:
            if isinstance(b, int): fan[b] += 1
lab = {}; how = collections.Counter()
for n, (t, bel, conn, dirs) in cells.items():
    l = key(n)
    if l: how['name'] += 1
    else:
        for p, bits in conn.items():
            if dirs.get(p) not in ('output', 'o'): continue
            for b in bits:
                if isinstance(b, int) and b in bn:
                    l = key(bn[b])
                    if l: break
            if l: break
        if l: how['driven net'] += 1
    if l: lab[n] = l
bitcells = collections.defaultdict(list)
for n, (t, bel, conn, dirs) in cells.items():
    for p, bits in conn.items():
        for b in bits:
            if isinstance(b, int) and fan[b] <= 64: bitcells[b].append(n)
for it in range(20):
    new = {}
    for n, (t, bel, conn, dirs) in cells.items():
        if n in lab: continue
        c = collections.Counter()
        for p, bits in conn.items():
            for b in bits:
                if isinstance(b, int) and fan[b] <= 64:
                    for m in bitcells[b]:
                        if m in lab: c[lab[m]] += 1
        if c: new[n] = c.most_common(1)[0][0]
    lab.update(new); how['neighbours'] += len(new)
    if not new: break
print(f'{len(cells)} cells; labelled {len(lab)}:', dict(how))
pickle.dump(lab, open(sys.argv[1] + '.blk', 'wb'))

# resources and spread
R = collections.defaultdict(collections.Counter); pos = collections.defaultdict(set); xy = collections.defaultdict(list)
for n, (t, bel, conn, dirs) in cells.items():
    l = lab.get(n, '?'); r = R[l]
    if t == 'SLICE_LUTX':
        r['lut'] += 1
        if bel: pos[l].add((bel[0], bel[1], bel[2].split('.')[0], bel[2].split('.')[1][0]))
        if any(p.startswith(('WA', 'WE')) for p in conn): r['lutram'] += 1
    elif t == 'SLICE_FFX': r['ff'] += 1
    elif t == 'CARRY4': r['carry'] += 1
    elif t.startswith('RAMB36'): r['bram'] += 2
    elif t.startswith('RAMB18'): r['bram'] += 1
    elif t.startswith('DSP48'): r['dsp'] += 1
    elif t == 'SELMUX2_1': r['mux'] += 1
    else: r['other:' + t] += 1
    if bel: xy[l].append((bel[0], bel[1]))
def q(v, f): return v[min(len(v) - 1, int(f * len(v)))]
rows = []
print(f'\n{"block":26s} {"LUTc":>6s} {"LUTpos":>6s} {"FF":>6s} {"CY4":>5s} {"LRAM":>5s} {"BR36":>5s} {"DSP":>4s}  x p10/50/90     y p10/50/90   centroid')
for l in sorted(R, key=lambda l: -len(pos[l])):
    r = R[l]; xs = sorted(a for a, b in xy[l]); ys = sorted(b for a, b in xy[l])
    if not xs: continue
    rows.append((l, r['lut'], len(pos[l]), r['ff'], r['carry'], r['lutram'], r['bram'] / 2, r['dsp'], q(xs, .1), q(xs, .5), q(xs, .9), q(ys, .1), q(ys, .5), q(ys, .9), sum(xs) // len(xs), sum(ys) // len(ys)))
    print(f'{l:26s} {r["lut"]:6d} {len(pos[l]):6d} {r["ff"]:6d} {r["carry"]:5d} {r["lutram"]:5d} {r["bram"]/2:5.1f} {r["dsp"]:4d}  {q(xs,.1):4d}{q(xs,.5):4d}{q(xs,.9):4d}   {q(ys,.1):4d}{q(ys,.5):4d}{q(ys,.9):4d}   ({sum(xs)//len(xs)},{sum(ys)//len(ys)})')

# connections
drv = {}; sinks = collections.defaultdict(list)
for n, (t, bel, conn, dirs) in cells.items():
    for p, bits in conn.items():
        for b in bits:
            if not isinstance(b, int): continue
            if dirs.get(p) in ('output', 'o'): drv[b] = n
            else: sinks[b].append(n)
M = collections.Counter(); big = collections.Counter()
for b, s in sinks.items():
    if b not in drv: continue
    if fan[b] > 2000: big[lab.get(drv[b], '?')] += 1; continue
    a = lab.get(drv[b], '?')
    for z in set(lab.get(c, '?') for c in s):
        if z != a: M[(a, z)] += 1
print('\nnets of fanout > 2000 by driver block (excluded):', dict(big))
U = collections.Counter()
for (a, z), k in M.items(): U[tuple(sorted((a, z)))] += k
print('\nheaviest block pairs (bits, both directions; a->z / z->a):')
for (a, z), k in U.most_common(70):
    print(f'{k:6d}  {a:26s} {z:26s} {M[(a,z)]:6d} {M[(z,a)]:6d}')
if len(sys.argv) > 2:
    with open(sys.argv[2], 'w') as f:
        f.write('block\tlut_cells\tlut_pos\tff\tcarry4\tlutram\tbram36\tdsp\tx10\tx50\tx90\ty10\ty50\ty90\tcx\tcy\n')
        for r in rows: f.write('\t'.join(str(v) for v in r) + '\n')
        f.write('\n#pairs\ta\tz\ta_to_z\tz_to_a\n')
        for (a, z), k in U.most_common(): f.write(f'{k}\t{a}\t{z}\t{M[(a,z)]}\t{M[(z,a)]}\n')
