#!/usr/bin/env python3
"""Summarise router2 heatmaps (--router2-heatmap <prefix>) for one iteration.

  heatmap.py <prefix> <iter>

Overuse by wire type, an 8x8-tile overuse map (x right, y down), and the nets
with the most overuse.
"""
import csv, collections, sys
pre, it = sys.argv[1], sys.argv[2]
rows = list(csv.reader(open(f'{pre}_congestion_by_wiretype_{it}.csv')))
out = []
for r in rows[1:]:
    v = [int(x) for x in r[1:] if x != '']
    out.append((sum((i - 1) * c for i, c in enumerate(v) if i > 1), sum(c for i, c in enumerate(v) if i >= 1), sum(v), r[0]))
out.sort(reverse=True)
T = sum(o[0] for o in out) or 1
print('wire type, overuse, share, used, total')
for o in out[:16]:
    print(f'  {o[3]:24s} {o[0]:7d} {o[0]/T:6.1%} {o[1]:8d} {o[2]:8d}')
grid = [[int(v) for v in r if v != ''] for r in csv.reader(open(f'{pre}_congestion_by_coordinate_{it}.csv'))]
B = 8
b = collections.Counter()
for x, r in enumerate(grid):
    for y, v in enumerate(r):
        b[(x // B, y // B)] += v
m = max(b.values()) or 1
mx = max(k[0] for k in b); my = max(k[1] for k in b)
print(f'overuse per {B}x{B} bin, 0-9 of the hottest ({m}); blank = none')
for by in range(my + 1):
    print(f'{by*B:4d} ' + ''.join(' ' if not b.get((bx, by)) else str(min(9, int(10 * b[(bx, by)] / m))) for bx in range(mx + 1)))
nets = sorted(((int(r[1]), r[0]) for r in csv.reader(open(f'{pre}_congestion_by_net_{it}.csv')) if len(r) > 1), reverse=True)
print('nets with the most overuse:')
for v, n in nets[:25]:
    print(f'  {v:6d} {n}')
