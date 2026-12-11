#!/usr/bin/env python3
"""Count flip-flops in carry slices whose D enters through the AX-DX bypass pins (placed design).  ff_bypass.py <placed.pkl>"""
import pickle, sys, collections
P = pickle.load(open(sys.argv[1],'rb')); cells = P['cells']
drv = {}
for cn,(t,bel,conns,dirs) in cells.items():
    for p,bits in conns.items():
        for b in bits:
            if isinstance(b,int) and dirs.get(p)=='o': drv[b]=cn
site = lambda bel: (bel[0], bel[1], bel[2].split('.')[0])
carry_sites = set(); bysite = collections.defaultdict(list)
for cn,(t,bel,conns,dirs) in cells.items():
    if not bel: continue
    bysite[site(bel)].append(cn)
    if t=='CARRY4': carry_sites.add(site(bel))
ext = 0; tot = 0; ffs_in_carry = 0
for s in carry_sites:
    names = set(bysite[s])
    for cn in bysite[s]:
        t,bel,conns,dirs = cells[cn]
        if t!='SLICE_FFX': continue
        ffs_in_carry += 1
        d = conns.get('D',(None,))[0]
        if drv.get(d) not in names: ext += 1
nff = sum(1 for c in cells.values() if c[0]=='SLICE_FFX' and c[1])
print('slices with CARRY4', len(carry_sites), 'FFs in them', ffs_in_carry, 'of which D from outside the slice (bypass AX-DX)', ext, 'all FFs', nff)
