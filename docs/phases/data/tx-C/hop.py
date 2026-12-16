#!/usr/bin/env python3
"""hop.py <placed/routed.json>: the TX last hop in a nextpnr JSON. For every OSERDESE2 D1..D8/RST
pin, the driving cell and both bels, and the Manhattan distance in nextpnr's grid. Streams the file
(no full json.load: the mode A JSON is 130 MB)."""
import re
import sys

path = sys.argv[1]
cell_re = re.compile(r'^        "(.*)": \{$')
cells = {}          # name -> {type, bel, conns: {port: [bits]}}
cur = None
section = None
in_conn = False
with open(path) as f:
    for line in f:
        if line.startswith('      "cells": {'):
            section = 'cells'
            continue
        if line.startswith('      "netnames"'):
            section = None
            continue
        if section != 'cells':
            continue
        m = cell_re.match(line.rstrip('\n'))
        if m:
            cur = cells.setdefault(m.group(1), {'conns': {}})
            in_conn = False
            continue
        if cur is None:
            continue
        s = line.strip()
        if s.startswith('"type":') and 'type' not in cur:
            cur['type'] = s.split(':', 1)[1].strip().strip(',').strip('"')
        elif s.startswith('"NEXTPNR_BEL":'):
            cur['bel'] = s.split(':', 1)[1].strip().strip(',').strip('"')
        elif s.startswith('"connections"'):
            in_conn = True
        elif in_conn:
            mm = re.match(r'"([^"]+)": \[(.*)\]', s)
            if mm:
                cur['conns'][mm.group(1)] = [b.strip() for b in mm.group(2).split(',') if b.strip()]
            elif s.startswith('}'):
                in_conn = False

drivers = {}
for n, c in cells.items():
    for p, bits in c['conns'].items():
        if p in ('Q', 'O', 'O6', 'O5', 'OQ') or p.startswith('Q'):
            for b in bits:
                drivers.setdefault(b, (n, p))


def xy(bel):
    m = re.match(r'X(\d+)Y(\d+)/', bel or '')
    return (int(m.group(1)), int(m.group(2))) if m else None


rows = []
for n, c in sorted(cells.items()):
    if c.get('type') not in ('OSERDESE2_OSERDESE2', 'OSERDESE2'):
        continue
    for p in ['D%d' % i for i in range(1, 9)] + ['RST']:
        for b in c['conns'].get(p, []):
            if not b.isdigit():
                continue
            d = drivers.get(b)
            if d is None:
                continue
            dc = cells[d[0]]
            a, z = xy(dc.get('bel')), xy(c.get('bel'))
            dist = abs(a[0] - z[0]) + abs(a[1] - z[1]) if a and z else -1
            rows.append((dist, n, p, d[0], dc.get('type'), dc.get('bel'), c.get('bel')))
for r in sorted(rows, key=lambda r: (r[1], r[2])):
    print('%4d  %-14s %-4s <- %-8s %-34s %s' % (r[0], r[1], r[2], r[4], r[5], r[3]))
ds = [r[0] for r in rows if r[0] >= 0]
if ds:
    print('pins %d, distance min %d median %d max %d' % (len(ds), min(ds), sorted(ds)[len(ds) // 2], max(ds)))
