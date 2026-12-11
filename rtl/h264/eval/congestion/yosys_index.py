#!/usr/bin/env python3
"""Index a yosys JSON (top module) by streaming: cells (type, src, connections) and visible net names per bit.  yosys_index.py <top.json> <out.pkl> [top]"""
# Stream-parse the top module of a yosys json: cells (type, src, conns) and visible netnames per bit.
import sys, re, json, pickle
top = sys.argv[3] if len(sys.argv) > 3 else 'h264_core_timing_top'
f = open(sys.argv[1])
mod_re = re.compile(r'^    ("(?:[^"\\]|\\.)*"): \{$')
c6 = re.compile(r'^        ("(?:[^"\\]|\\.)*"): \{$')
kv = re.compile(r'^\s+("(?:[^"\\]|\\.)*"): (.*?),?$')
cells, nets = {}, {}
in_top = False; sect = None; cur = None; sub = None
for line in f:
    m = mod_re.match(line)
    if m:
        in_top = json.loads(m.group(1)) == top; continue
    if not in_top: continue
    if line.startswith('      "cells": {'): sect = 'cells'; continue
    if line.startswith('      "netnames": {'): sect = 'nets'; continue
    if line.startswith('      "') : sect = None; continue
    m = c6.match(line)
    if m and sect:
        cur = json.loads(m.group(1))
        if sect == 'cells': cells[cur] = {'conns': {}}
        else: nets[cur] = {}
        sub = None; continue
    if cur is None: continue
    s = line.strip()
    if s.startswith('"connections": {'): sub = 'conns'; continue
    if s.startswith('"parameters": {'): sub = 'params'; continue
    if s.startswith('"attributes": {'): sub = 'attrs'; continue
    if s.startswith('"port_directions": {'): sub = 'pd'; continue
    m = kv.match(line)
    if not m: continue
    k = json.loads(m.group(1)); v = m.group(2)
    if sect == 'cells':
        c = cells[cur]
        if k == 'type': c['type'] = json.loads(v)
        elif sub == 'attrs' and k == 'src': c['src'] = json.loads(v)
        elif sub == 'conns': c['conns'][k] = json.loads(v)
    else:
        n = nets[cur]
        if k == 'hide_name': n['h'] = int(v)
        elif k == 'bits': n['bits'] = json.loads(v)
        elif sub == 'attrs' and k == 'src': n['src'] = json.loads(v)
bitname = {}
for name, n in nets.items():
    if n.get('h', 1): continue
    for i, b in enumerate(n.get('bits', [])):
        if isinstance(b, int) and b not in bitname:
            bitname[b] = (name, i)
pickle.dump({'cells': cells, 'bitname': bitname}, open(sys.argv[2], 'wb'), protocol=4)
print(len(cells), len(nets), len(bitname))
