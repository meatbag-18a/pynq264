#!/usr/bin/env python3
"""Per region (prefixes sharing a rectangle): the fork's own matching from a nextpnr log (-o region, soft_regions.cc).

fork_regions.py <pnr.log> : constrained cells by type, the LUT positions the SLICE_LUTX cells need (lower bound: two
cells per position where they may share; upper: one each) against the rectangle's, BRAM36-eq and DSP against the
rectangle's sites (prjxray tile grid via plan.py)."""
import re, sys, os, collections
sys.argv, log = sys.argv[:1] + ['--none'], sys.argv[1]
src = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'plan.py')).read().split("def args(name)")[0]
exec(src)
R = collections.OrderedDict(); cur = None
for l in open(log):
    m = re.match(r"Info: Soft region '([^']+)': X(\d+)\.\.(\d+) Y(\d+)\.\.(\d+), (\d+) of (\d+) labelled cells constrained \(([^)]*)\); (\d+) already placed", l)
    if m:
        p = m.group(1); r = (int(m.group(2)), int(m.group(4)), int(m.group(3)), int(m.group(5)))
        g = R.setdefault(r, {'p': [], 'c': collections.Counter()}); g['p'].append(p); cur = g
        g['c']['constrained'] += int(m.group(6)); g['c']['labelled'] += int(m.group(7))
        for part in m.group(8).split(', '):
            if part: k, t = part.split(' '); g['c'][t] += int(k)
        continue
    m = re.match(r"Info:\s+its (\d+) SLICE_LUTX cells need (\d+) to (\d+) LUT positions", l)
    if m and cur: cur['c']['lo'] += int(m.group(2)); cur['c']['hi'] += int(m.group(3))
    if 'Warning' in l and 'region' in l.lower(): print(l.rstrip())
print(f'{"region (prefixes)":46s} {"rect":18s} {"cells":>6s} {"LUT":>6s} {"FF":>6s} {"CY4":>5s} {"LUTpos need":>12s} {"sites":>6s} {"lo%":>4s} {"hi%":>4s} {"BRAM":>9s} {"DSP":>7s}')
for r, g in R.items():
    c = g['c']; cap = capacity(r); br = c['RAMB36E1'] + c['RAMB18E1'] / 2
    names = ' '.join(p.replace('enc.core.', '') for p in g['p'])
    print(f'{names[:46]:46s} {str(r).replace(" ", ""):18s} {c["constrained"]:6d} {c["SLICE_LUTX"]:6d} {c["SLICE_FFX"]:6d} {c["CARRY4"]:5d} {c["lo"]:5d}-{c["hi"]:6d} {cap["pos"]:6d} {100*c["lo"]/cap["pos"]:3.0f}% {100*c["hi"]/cap["pos"]:3.0f}% {br:4.1f}/{cap["bram"]:3d} {c["DSP48E1"]:3d}/{cap["dsp"]:3d}')
