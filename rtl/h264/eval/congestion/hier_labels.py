#!/usr/bin/env python3
"""Label every cell of a placed design with its hierarchy prefix and report LUT positions per label.

hier_labels.py <placed.pkl from pnr_index.py> [depth=3]

A cell takes the first <depth> name components of its own name (b.* / h.*),
else of the net one of its outputs drives, else the majority label of its
neighbours over nets of fanout <= 64, repeated to a fixed point.  Writes
<placed.pkl>.lab (dict cell -> label).  Reference model for the fork's
-o region matching (closure plan A2)."""
import pickle, sys, collections
d=pickle.load(open(sys.argv[1],'rb')); cells=d['cells']; bn=d['bitname']
def pref(n, depth):
    if n.startswith('b.') or n.startswith('h.'):
        return '.'.join(n.split('.')[:depth])
    return None
DEPTH=int(sys.argv[2]) if len(sys.argv)>2 else 3
lab={}
# fanout per bit
fan=collections.Counter()
for n,(t,bel,conn,dirs) in cells.items():
    for p,bits in conn.items():
        for b in bits:
            if isinstance(b,int): fan[b]+=1
for n,(t,bel,conn,dirs) in cells.items():
    l=pref(n,DEPTH)
    if not l:
        for p,bits in conn.items():
            if dirs.get(p)=='output':
                for b in bits:
                    if isinstance(b,int) and b in bn:
                        l=pref(bn[b],DEPTH)
                        if l: break
            if l: break
    if l: lab[n]=l
print('direct', len(lab), 'of', len(cells))
# propagate
bitcells=collections.defaultdict(list)
for n,(t,bel,conn,dirs) in cells.items():
    for p,bits in conn.items():
        for b in bits:
            if isinstance(b,int) and fan[b]<=64: bitcells[b].append(n)
for it in range(12):
    new={}
    for n,(t,bel,conn,dirs) in cells.items():
        if n in lab: continue
        c=collections.Counter()
        for p,bits in conn.items():
            for b in bits:
                if isinstance(b,int) and fan[b]<=64:
                    for m in bitcells[b]:
                        if m in lab: c[lab[m]]+=1
        if c: new[n]=c.most_common(1)[0][0]
    lab.update(new)
    print('iter',it,'added',len(new),'total',len(lab))
    if not new: break
pickle.dump(lab,open(sys.argv[1]+'.lab','wb'))
# stats: LUT positions (slice + letter) and flip-flops per label, with the placed spread
pos=collections.defaultdict(set); ff=collections.Counter(); xs=collections.defaultdict(list)
for n,(t,bel,conn,dirs) in cells.items():
    l=lab.get(n,'?')
    if bel is None: continue
    if t=='SLICE_LUTX':
        pos[l].add((bel[0],bel[1],bel[2][:-4])); xs[l].append((bel[0],bel[1]))
    elif t=='SLICE_FFX': ff[l]+=1
tot=collections.Counter()
for l in sorted(pos, key=lambda l:-len(pos[l])):
    x=sorted(a for a,b in xs[l]); y=sorted(b for a,b in xs[l]); k=len(x)
    tot[l.split('.')[0]]+=len(pos[l])
    if len(pos[l])>=40: print(f'{l[:28]:28s} pos {len(pos[l]):6d} ff {ff[l]:6d}  x p10/50/90 {x[k//10]:4d}{x[k//2]:4d}{x[9*k//10]:4d}  y {y[k//10]:4d}{y[k//2]:4d}{y[9*k//10]:4d}')
print('LUT positions by top prefix:', dict(tot))
