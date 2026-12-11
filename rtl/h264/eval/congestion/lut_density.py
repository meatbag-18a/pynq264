#!/usr/bin/env python3
"""LUT-site occupancy per 8x8-tile bin of a placed design against prjxray's CLB grid (needs PRJXRAY_DB_DIR).  lut_density.py <placed.pkl>"""
import json,collections,pickle,sys,os
g=json.load(open(os.environ['PRJXRAY_DB_DIR']+"/zynq7/xc7z020/tilegrid.json"))
B=8
cap=collections.Counter(); kinds=collections.defaultdict(set)
for n,t in g.items():
    ty=t['type']
    if ty.startswith('CLB'): cap[(t['grid_x']//B,t['grid_y']//B)]+=2  # 2 slices
    if ty.startswith('BRAM_') and len(ty)<=7: kinds[(t['grid_x']//B,t['grid_y']//B)].add('B')
    if ty.startswith('DSP_') and len(ty)<=5: kinds[(t['grid_x']//B,t['grid_y']//B)].add('D')
    if ty.startswith('PSS'): kinds[(t['grid_x']//B,t['grid_y']//B)].add('P')
P=pickle.load(open(sys.argv[1],'rb')); cells=P['cells']
used=collections.defaultdict(set)
for cn,(t,bel,conns,dirs) in cells.items():
    if bel and t=='SLICE_LUTX': used[(bel[0]//B,bel[1]//B)].add((bel[0],bel[1],bel[2].split('.')[0],bel[2].split('.')[1][0]))
mx=max(k[0] for k in cap); my=max(k[1] for k in cap)
print('LUT-site utilisation per 8x8 bin (0-9 = 0-100%+; P = PS, blank = no CLB); x right, y down (grid order)')
tot_c=tot_u=0
for by in range(0,my+1):
    row=''
    for bx in range(0,mx+1):
        c=cap.get((bx,by),0)*4; u=len(used.get((bx,by),()))
        tot_c+=c; tot_u+=u
        if 'P' in kinds.get((bx,by),()) and c==0: row+='P'
        elif c==0: row+=' '
        else: row+=str(min(9,int(10*u/c)))
    print(f'{by*B:4d} {row}')
print('total LUT positions', tot_c, 'used', tot_u, f'{tot_u/tot_c:.1%}')
