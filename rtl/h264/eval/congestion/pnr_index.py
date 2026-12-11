#!/usr/bin/env python3
"""Index a nextpnr --write JSON (packed/placed/routed) by streaming: cells (type, bel x/y, connections, directions) and visible net names.  pnr_index.py <design.json> <out.pkl>"""
# Stream a nextpnr placed/routed json (top module): cells (type, bel xy, conns+dirs), visible netnames.
import sys, re, json, pickle
c6 = re.compile(r'^        ("(?:[^"\\]|\\.)*"): \{$')
kv = re.compile(r'^\s+("(?:[^"\\]|\\.)*"): (.*?),?$')
bel_re = re.compile(r'X(\d+)Y(\d+)/(.*)')
cells = {}; nets = {}
sect = None; cur = None; sub = None
for line in open(sys.argv[1]):
    if line.startswith('      "cells": {'): sect = 'cells'; continue
    if line.startswith('      "netnames": {'): sect = 'nets'; continue
    if line.startswith('      "'): sect = None; cur = None; continue
    if not sect: continue
    m = c6.match(line)
    if m:
        cur = json.loads(m.group(1)); sub = None
        if sect == 'cells': cells[cur] = [None, None, {}, {}]  # type, (x,y,bel), conns, dirs
        else: nets[cur] = [1, None]
        continue
    if cur is None: continue
    s = line.strip()
    if s.endswith('{'):
        sub = s.split('"')[1]; continue
    m = kv.match(line)
    if not m: continue
    k = json.loads(m.group(1)); v = m.group(2)
    if sect == 'cells':
        c = cells[cur]
        if k == 'type' and sub is None: c[0] = json.loads(v)
        elif sub == 'attributes' and k == 'NEXTPNR_BEL':
            b = json.loads(v); mm = bel_re.match(b); c[1] = (int(mm.group(1)), int(mm.group(2)), mm.group(3))
        elif sub == 'connections': c[2][k] = tuple(json.loads(v))
        elif sub == 'port_directions': c[3][k] = json.loads(v)[0]
    else:
        if k == 'hide_name': nets[cur][0] = int(v)
        elif k == 'bits' and sub is None: nets[cur][1] = json.loads(v)
bitname = {}
for name, (h, bits) in nets.items():
    if h or not bits: continue
    for i, b in enumerate(bits):
        if isinstance(b, int) and b not in bitname: bitname[b] = name
del nets
pickle.dump({'cells': cells, 'bitname': bitname}, open(sys.argv[2], 'wb'), protocol=4)
import resource; print(len(cells), len(bitname), resource.getrusage(resource.RUSAGE_SELF).ru_maxrss//1024, 'MB')
