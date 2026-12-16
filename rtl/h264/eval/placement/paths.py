#!/usr/bin/env python3
"""Worst paths of one clock from -o place-metrics, grouped and mapped to RTL.

    paths.py <place_metrics.txt> <pnr.log> <synth top.json> [--clock clk_core] [--labels labels.tsv] [--hops place_hops.txt] [-n 25]

place-metrics lists the N worst paths by slack over all clocks; this keeps the paths whose end point is clocked
by a net whose name contains --clock, converts slack to an Fmax for that path (1000 / (period - slack), the period
from the log's "PASS/FAIL at F MHz" for the clock), and groups paths by (start register's RTL source and Q net)
-> (end cell's RTL source and net). With --labels (check.sh's labels.tsv for the plan) it marks start / end cells
the floorplan left unconstrained ("-"); with --hops it adds each group's longest hop and the cells' coordinates.
Anonymous cells are named through the synthesised netlist (registers, DSPs and LUTs keep their names in packing).
"""
import argparse
import collections
import json
import re
import sys

ap = argparse.ArgumentParser()
ap.add_argument('metrics'); ap.add_argument('log'); ap.add_argument('netlist')
ap.add_argument('--clock', default='clk_core'); ap.add_argument('--labels'); ap.add_argument('--hops')
ap.add_argument('-n', type=int, default=25)
a = ap.parse_args()

# clock targets from the log
period = {}
for line in open(a.log):
    m = re.search(r"Max frequency for clock +'([^']+)': [0-9.]+ MHz \((?:PASS|FAIL) at ([0-9.]+) MHz\)", line)
    if m:
        period[m.group(1)] = 1000.0 / float(m.group(2))
clk = [c for c in period if a.clock in c]
if not clk:
    sys.exit(f'paths.py: no clock matching {a.clock} in {a.log} ({", ".join(period)})')
clk = clk[0]; P = period[clk]

rows = [l.rstrip('\n').split('\t') for l in open(a.metrics) if re.match(r'^\d+\t', l)]
j = json.load(open(a.netlist))
mod = next(v for v in j['modules'].values() if v.get('attributes', {}).get('top'))
cells = mod['cells']
bitname = {}
for n, v in mod['netnames'].items():
    if n.startswith('$'):
        continue
    for i, b in enumerate(v['bits']):
        if isinstance(b, int) and b not in bitname:
            bitname[b] = f'{n}[{i}]' if len(v['bits']) > 1 else n
CLKP = ('C', 'CLK', 'CLKARDCLK', 'CLKBWRCLK', 'WCLK', 'CLKA', 'CLKB')
labels = {}
if a.labels:
    for l in open(a.labels):
        f = l.rstrip('\n').split('\t')
        if len(f) >= 2:
            labels[f[0]] = f[1]


def base(c):
    return re.sub(r'\.[A-Z][A-Z0-9_]*$', '', c)


def info(c):
    """(rtl source, net, clock net) of a cell; net = its Q / O / P / DO output, or the pin's net for an end pin."""
    cc = cells.get(base(c))
    if cc is None:
        return '?', c, None
    src = cc.get('attributes', {}).get('src', '?').split('|')[0]
    src = re.sub(r'.*?/rtl/', '', src)
    net = None
    for p in ('Q', 'O', 'P', 'DO', 'DOADO', 'DOBDO', 'O6'):
        bits = [b for b in cc['connections'].get(p, []) if isinstance(b, int)]
        if bits:
            net = bitname.get(bits[0]); break
    ck = None
    for p in CLKP:
        bits = [b for b in cc['connections'].get(p, []) if isinstance(b, int)]
        if bits:
            ck = bitname.get(bits[0]); break
    return src, re.sub(r'\[\d+\]$', '', net or base(c)), ck


hop_long = collections.defaultdict(lambda: (0, ''))
if a.hops:
    for l in open(a.hops):
        f = l.rstrip('\n').split('\t')
        if len(f) > 10 and f[0].isdigit():
            d = int(f[9]); r = int(f[0])
            if d > hop_long[r][0]:
                hop_long[r] = (d, f'({f[3]},{f[4]})->({f[7]},{f[8]})')

groups = collections.OrderedDict()
kept = 0
for r in rows:
    rank, slack = int(r[0]), float(r[1])
    s_src, s_net, _ = info(r[11])
    e_src, e_net, e_ck = info(r[12])
    if not e_ck or a.clock not in e_ck:
        continue
    kept += 1
    k = (s_src, s_net, e_src, e_net)
    g = groups.setdefault(k, {'rank': rank, 'slack': slack, 'n': 0, 'hops': r[4], 'wire': r[5], 'long': hop_long[rank],
                              'sl': labels.get(base(r[11]), ''), 'el': labels.get(base(r[12]), '')})
    g['n'] += 1

print(f'{clk}: target {1000 / P:.2f} MHz; {kept} of {len(rows)} listed paths end on it; {len(groups)} groups')
print(f'{"rank":>5} {"Fmax":>7} {"paths":>5} {"hops":>4} {"wire":>5}  start (src, Q net) -> end (src, net)')
for (s_src, s_net, e_src, e_net), g in list(groups.items())[:a.n]:
    f = 1000.0 / (P - g['slack'])
    sl = f' [{g["sl"]}]' if a.labels else ''
    el = f' [{g["el"]}]' if a.labels else ''
    lg = f'  longest hop {g["long"][0]} {g["long"][1]}' if a.hops and g['long'][0] else ''
    print(f'{g["rank"]:5d} {f:7.2f} {g["n"]:5d} {g["hops"]:>4} {g["wire"]:>5}  {s_net}{sl} ({s_src}) -> {e_net}{el} ({e_src}){lg}')
