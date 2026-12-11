#!/usr/bin/env python3
"""Classify CARRY4 DI sources in a packed design: constant, shared with the S LUT's inputs, S-LUT6, separate; and whether DI comes via a LUT or the bypass pin.  carry_di.py <packed.pkl>"""
import pickle, sys, collections
P = pickle.load(open(sys.argv[1],'rb')); cells = P['cells']
drv = {}; nsink = collections.Counter()
for cn,(t,bel,conns,dirs) in cells.items():
    for p,bits in conns.items():
        for b in bits:
            if not isinstance(b,int): continue
            if dirs.get(p)=='o': drv[b]=(cn,p)
            else: nsink[b]+=1
const = {b for b,(c,p) in drv.items() if c in ('$PACKER_GND_DRV','$PACKER_VCC_DRV')}
def lut_inputs(cn):
    t,bel,conns,dirs = cells[cn]
    return [bits[0] for p,bits in conns.items() if p.startswith('A') and len(p)==2 and bits and isinstance(bits[0],int)]
def is_ft(cn): return '$LUT$' in cn  # packer feed-through LUT
def src(b):
    # through a packer feed-through LUT1 to its input net
    d = drv.get(b)
    if d and cells[d[0]][0]=='SLICE_LUTX' and is_ft(d[0]):
        ins = lut_inputs(d[0])
        if len(ins)==1: return ins[0], True
    return b, False
cat = collections.Counter(); ex = collections.defaultdict(list)
for cn,(t,bel,conns,dirs) in cells.items():
    if t!='CARRY4': continue
    for i in range(4):
        di = conns.get(f'DI{i}',()); s = conns.get(f'S{i}',())
        if not di or not s or not isinstance(di[0],int): continue
        used = any(conns.get(f'{o}{i}') and isinstance(conns[f'{o}{i}'][0],int) and nsink[conns[f'{o}{i}'][0]] for o in ('O','CO')) or (i<3)
        dsrc, dlut = src(di[0])
        sd = drv.get(s[0]); sins = lut_inputs(sd[0]) if sd and cells[sd[0]][0]=='SLICE_LUTX' else []
        if sd and is_ft(sd[0]) and len(sins)==1: pass
        kind = 'const' if dsrc in const else 'shared-with-S-LUT' if dsrc in sins else 'S-LUT6' if len(sins)==6 else 'separate'
        cat[(('LUT' if dlut else ('lut-driven' if drv.get(di[0]) and cells[drv[di[0]][0]][0]=='SLICE_LUTX' else 'bypass')), kind)] += 1
for k,v in sorted(cat.items()): print(f'{v:7d} {k}')
print('total', sum(cat.values()))
