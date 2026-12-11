#!/usr/bin/env python3
"""RUDY routing-demand map of a placed design (pnr_index.py pickle), with module attribution, longest and highest-fanout nets, and module spread.  rudy.py <placed.pkl> <labels_out.pkl>"""
import pickle, sys, collections, re
P = pickle.load(open(sys.argv[1],'rb'))
cells, bitname = P['cells'], P['bitname']
def modof(name):
    parts = name.split('.')
    hier = [p for p in parts[:-1]]
    if not hier: return 'harness'
    return '.'.join(hier[:3])
# nets
drv = {}; sinks = collections.defaultdict(list)
for cn, (t, bel, conns, dirs) in cells.items():
    if bel is None: continue
    for port, bits in conns.items():
        d = dirs.get(port, 'i')
        for b in bits:
            if not isinstance(b, int): continue
            if d == 'o': drv[b] = cn
            else: sinks[b].append(cn)
# label cells
lab = {}
for cn, (t, bel, conns, dirs) in cells.items():
    for port, bits in conns.items():
        if dirs.get(port) == 'o':
            for b in bits:
                if b in bitname: lab[cn] = modof(bitname[b]); break
        if cn in lab: break
    if cn not in lab and not cn.startswith('$'): lab[cn] = modof(cn)
for it in range(6):
    new = {}
    for cn, (t, bel, conns, dirs) in cells.items():
        if cn in lab: continue
        votes = collections.Counter()
        for port, bits in conns.items():
            for b in bits:
                if not isinstance(b, int): continue
                if dirs.get(port) == 'o':
                    for s in sinks.get(b, ())[:20]:
                        if s in lab: votes[lab[s]] += 1
                else:
                    d = drv.get(b)
                    if d in lab: votes[lab[d]] += 1
        if votes: new[cn] = votes.most_common(1)[0][0]
    lab.update(new)
    if not new: break
print('labelled', len(lab), 'of', len(cells))
# RUDY
BIN = 8
dem = collections.defaultdict(float); demmod = collections.defaultdict(lambda: collections.defaultdict(float))
netlen = []
clkbits = set()
for b, d in drv.items():
    if cells[d][0] in ('BUFGCTRL','BUFG','BUFGCE','BUFGCE_BUFG') or 'BUFG' in (cells[d][0] or ''): clkbits.add(b)
for b, ss in sinks.items():
    if b in clkbits or b not in drv or drv[b] in ('$PACKER_GND_DRV','$PACKER_VCC_DRV'): continue
    pts = [cells[drv[b]][1][:2]] + [cells[s][1][:2] for s in ss if cells[s][1]]
    xs = [p[0] for p in pts]; ys = [p[1] for p in pts]
    x0,x1,y0,y1 = min(xs),max(xs),min(ys),max(ys)
    hp = (x1-x0)+(y1-y0)
    m = lab.get(drv[b], '?')
    netlen.append((hp, len(ss), b, m))
    if hp == 0: continue
    area = (x1-x0+1)*(y1-y0+1)
    # spread over bins
    for bx in range(x0//BIN, x1//BIN+1):
        for by in range(y0//BIN, y1//BIN+1):
            ox = min(x1, bx*BIN+BIN-1) - max(x0, bx*BIN) + 1
            oy = min(y1, by*BIN+BIN-1) - max(y0, by*BIN) + 1
            v = hp * ox*oy / area
            dem[(bx,by)] += v; demmod[(bx,by)][m] += v
tot = sum(dem.values())
print('total HPWL demand', round(tot))
mx = max(k[0] for k in dem); my = max(k[1] for k in dem)
print('grid bins', mx+1, my+1, '(bin', BIN, 'tiles)')
# map
vals = sorted(dem.values()); p50 = vals[len(vals)//2]
print('median bin demand', round(p50), 'max', round(vals[-1]))
for by in range(my, -1, -1):
    row = ''
    for bx in range(mx+1):
        v = dem.get((bx,by),0)/p50
        row += ' .:-=+*#%@'[min(9,int(v*3))] if v>0 else ' '
    print(f'{by*BIN:4d} {row}')
print('top bins:')
for k,v in sorted(dem.items(), key=lambda kv:-kv[1])[:12]:
    top = sorted(demmod[k].items(), key=lambda kv:-kv[1])[:4]
    print(k[0]*BIN, k[1]*BIN, round(v), ' '.join(f'{m}:{x/v:.0%}' for m,x in top))
# per-module demand share in the hottest 10% bins
hot = set(k for k,v in sorted(dem.items(), key=lambda kv:-kv[1])[:max(1,len(dem)//10)])
mm = collections.defaultdict(float); mall = collections.defaultdict(float)
for k in dem:
    for m,x in demmod[k].items():
        mall[m]+=x
        if k in hot: mm[m]+=x
ht = sum(mm.values())
print('module share of demand: hottest 10% bins | whole chip')
for m,x in sorted(mm.items(), key=lambda kv:-kv[1])[:15]: print(f'  {m:30s} {x/ht:6.1%} {mall[m]/tot:6.1%}')
# fanout/long nets
netlen.sort(reverse=True)
print('longest nets (HPWL, fanout, module, name):')
for hp, fo, b, m in netlen[:15]: print(' ', hp, fo, m, bitname.get(b, drv[b]))
hf = sorted(netlen, key=lambda t:-t[1])[:15]
print('highest fanout:')
for hp, fo, b, m in hf: print(' ', fo, hp, m, bitname.get(b, drv[b]))
# demand by fanout class
cls = collections.defaultdict(float)
for hp, fo, b, m in netlen:
    c = '1' if fo==1 else '2-4' if fo<=4 else '5-16' if fo<=16 else '17-64' if fo<=64 else '65-256' if fo<=256 else '>256'
    cls[c]+=hp
print('HPWL by fanout class:', {k: f'{v/sum(cls.values()):.1%}' for k,v in cls.items()})
pickle.dump(lab, open(sys.argv[2],'wb'))
# module spread: cells per module, bbox of central 90%
pos = collections.defaultdict(list)
for cn,(t,bel,conns,dirs) in cells.items():
    if bel: pos[lab.get(cn,'?')].append(bel[:2])
print('module cells, x/y 5-95% range')
for m,ps in sorted(pos.items(), key=lambda kv:-len(kv[1]))[:22]:
    xs=sorted(p[0] for p in ps); ys=sorted(p[1] for p in ps); n=len(ps)
    print(f'  {m:28s} {n:6d}  x {xs[n//20]:3d}-{xs[n*19//20]:3d}  y {ys[n//20]:3d}-{ys[n*19//20]:3d}')

