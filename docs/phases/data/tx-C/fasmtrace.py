#!/usr/bin/env python3
"""fasmtrace.py <top.fasm> <sinks> [-v]: trace routed nets in a FASM back from an OLOGIC input pin
to the CLB output (LOGIC_OUTS) or BUFGCTRL output that drives it, summing prjxray's pip delays
(slow corner max, ns). <sinks>: lines '<grid x> <grid y> <OLOGIC site rel Y> <pin> <label>'
(sinks.py makes them from cellbels.py's OSERDES bels). On a passthrough build the sums are
0.07-0.10 ns below nextpnr's own SDF interconnect delays (wire RC not modelled here)."""
import json
import sys
from collections import defaultdict

D = '/home/user/projects/fpga-video-mirror/pynq/opt/share/nextpnr/prjxray-db/zynq7'
tg = json.load(open(D + '/xc7z020/tilegrid.json'))
by_xy = {(t['grid_x'], t['grid_y']): (n, t['type']) for n, t in tg.items()}
tile_xy = {n: (t['grid_x'], t['grid_y']) for n, t in tg.items()}
tile_type = {n: t['type'] for n, t in tg.items()}

tc = json.load(open(D + '/xc7z020/tileconn.json'))
fwd = defaultdict(list)  # (type, wire) -> [(dx, dy, other type, other wire)]
for e in tc:
    (dx, dy), (ta, tb) = e['grid_deltas'], e['tile_types']
    for wa, wb in e['wire_pairs']:
        fwd[(ta, wa)].append((dx, dy, tb, wb))
        fwd[(tb, wb)].append((-dx, -dy, ta, wa))

_tt = {}


def ttype(t):
    if t not in _tt:
        try:
            _tt[t] = json.load(open(f'{D}/tile_type_{t}.json'))
        except FileNotFoundError:
            _tt[t] = {'pips': {}, 'sites': [], 'wires': {}}
        into = defaultdict(list)
        for p in _tt[t]['pips'].values():
            into[p['dst_wire']].append(p)
            if p['is_directional'] == '0':
                q = dict(p, src_wire=p['dst_wire'], dst_wire=p['src_wire'], src_to_dst=p['dst_to_src'])
                into[q['dst_wire']].append(q)
        _tt[t]['into'] = into
    return _tt[t]


def node(tile, wire):
    seen = {(tile, wire)}
    todo = [(tile, wire)]
    while todo:
        t, w = todo.pop()
        x, y = tile_xy[t]
        for dx, dy, tb, wb in fwd.get((tile_type[t], w), ()):
            nb = by_xy.get((x + dx, y + dy))
            if nb and nb[1] == tb and (nb[0], wb) not in seen:
                seen.add((nb[0], wb))
                todo.append((nb[0], wb))
    return seen


fasm = defaultdict(set)  # tile -> {(dst, src)}
for line in open(sys.argv[1]):
    parts = line.strip().split('.')
    if len(parts) == 3 and parts[0] in tile_type:
        fasm[parts[0]].add((parts[1], parts[2]))


def trace(tile, wire, limit=80):
    total, path = 0.0, []
    cur = (tile, wire)
    for _ in range(limit):
        nd = node(*cur)
        stop = [f'{t}.{w}' for t, w in nd if 'LOGIC_OUTS' in w or ('BUFGCTRL' in w and w.endswith('_O'))
                or 'MMCM_CLKOUT' in w]
        if stop:
            src = stop[0]
            return total, path, src
        cands = []
        for t, w in nd:
            for p in ttype(tile_type[t])['into'].get(w, ()):
                if (w, p['src_wire']) in fasm[t]:
                    cands.append((0, t, p))
        if not cands:
            # pips without FASM bits (always on): take them where the node has exactly one
            for t, w in nd:
                for p in ttype(tile_type[t])['into'].get(w, ()):
                    cands.append((1, t, p))
            if len(cands) != 1:
                return total, path, f'?? stuck at {sorted(nd)[:4]} ({len(cands)} unbitted candidates)'
        if len(cands) > 1:
            return total, path, f'?? {len(cands)} enabled pips into {sorted(nd)[:4]}'
        _, t, p = cands[0]
        d = float(p['src_to_dst']['delay'][3]) if p.get('src_to_dst') and p['src_to_dst'].get('delay') else 0.0
        total += d
        path.append(f'{t}:{p["src_wire"]}->{p["dst_wire"]}({d:.3f})')
        cur = (t, p['src_wire'])
    return total, path, '?? too long'


for line in open(sys.argv[2]):
    if not line.strip():
        continue
    x, y, rel, pin, label = line.split()[:5]
    tname, tty = by_xy[(int(x), int(y))]
    site = [s for s in ttype(tty)['sites'] if s['type'].startswith('OLOGIC') and s['name'] == f'X0Y{rel}'][0]
    w = site['site_pins']['SR' if pin == 'RST' else pin]['wire']
    total, path, src = trace(tname, w)
    print(f'{label:<16} {pin:<4} pips {len(path):3d}  sum {total:6.3f} ns  from {src}')
    if '-v' in sys.argv:
        print('    ' + ' '.join(reversed(path)))
