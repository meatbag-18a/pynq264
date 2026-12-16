#!/usr/bin/env python3
"""Move cells in a dumped placement (a placement what-if), for refine.sh.

    edit.py <in.place> <in.bels> <edits.tsv> <out.place>

in.place / in.bels: from dump.sh (cell<TAB>tile<TAB>bel index, cell<TAB>X<x>Y<y>/<site>.<bel>).
edits.tsv: one move per line, `cell<TAB>X<x>Y<y>/<site>.<bel>` (e.g. `...$mul$103436<TAB>X68Y88/DSP48_X0Y1.DSP48E1`);
blank lines and # comments are ignored. The target bel's (tile, index) is derived from the placement itself:
tile = y * W + x (W solved from the dump; 187 on the xc7z020) and the bel index of the same <site>.<bel> name
seen elsewhere in the dump (so a bel kind nobody uses yet can't be named). A target held by a cell that is not
moved away in the same file is refused; free sites: look for the bel name absent from in.bels.
-o place-from checks the bel type again and fails loudly on a mismatch.
"""
import collections
import re
import sys

inp, belf, edf, out = sys.argv[1:5]
place = {}
order = []
for l in open(inp):
    n, t, i = l.rstrip('\n').rsplit('\t', 2)
    place[n] = (int(t), int(i)); order.append(n)
bels = {}
for l in open(belf):
    n, b = l.rstrip('\n').rsplit('\t', 1)
    bels[n] = b
BEL = re.compile(r'^X(\d+)Y(\d+)/(.+)$')
wc = collections.Counter()
idx = collections.defaultdict(collections.Counter)
for n, b in bels.items():
    if n not in place:
        continue
    m = BEL.match(b)
    if not m:
        continue
    x, y, sb = int(m.group(1)), int(m.group(2)), m.group(3)
    t, i = place[n]
    if y > 0 and (t - x) % y == 0:
        wc[(t - x) // y] += 1
    idx[sb][i] += 1
W = wc.most_common(1)[0][0]
held = {}
for n, ti in place.items():
    held[ti] = n
moves = []
for l in open(edf):
    l = l.split('#', 1)[0].rstrip()
    if not l.strip():
        continue
    n, b = l.rsplit('\t', 1)
    n = n.strip(); b = b.strip()
    if n not in place:
        sys.exit(f'edit.py: no cell {n!r} in {inp}')
    m = BEL.match(b)
    if not m:
        sys.exit(f'edit.py: bad bel {b!r} (want X<x>Y<y>/<site>.<bel>)')
    x, y, sb = int(m.group(1)), int(m.group(2)), m.group(3)
    if sb not in idx:
        sys.exit(f'edit.py: no cell in the dump sits on a {sb} bel: its index is unknown')
    if len(idx[sb]) > 1:
        print(f'edit.py: warning: {sb} has several indices {dict(idx[sb])}; using the most common', file=sys.stderr)
    moves.append((n, (y * W + x, idx[sb].most_common(1)[0][0]), b))
moving = {n for n, _, _ in moves}
for n, ti, b in moves:
    h = held.get(ti)
    if h is not None and h != n and h not in moving:
        sys.exit(f'edit.py: {b} (tile {ti[0]}, index {ti[1]}) is held by {h}; move that cell too or pick a free bel')
    place[n] = ti
    print(f'{n[:80]}: {bels.get(n, "?")} -> {b} (tile {ti[0]}, index {ti[1]})')
seen = collections.Counter(place.values())
dup = [ti for ti, k in seen.items() if k > 1]
if dup:
    sys.exit(f'edit.py: {len(dup)} bels would hold two cells, e.g. {dup[0]}')
with open(out, 'w') as f:
    for n in order:
        f.write(f'{n}\t{place[n][0]}\t{place[n][1]}\n')
print(f'{len(moves)} moves, W = {W}: {out}')
