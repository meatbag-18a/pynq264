import sys, collections
def load(f):
    R=[]
    for l in open(f):
        if not l.startswith('MET 1 '): continue
        p=l.split(); d={k:int(v) for k,v in (x.split('=') for x in p[4:] if not x.startswith('mv='))}
        d['mvx'],d['mvy']=map(int,[x for x in p if x.startswith('mv=')][0][3:].split(','))
        R.append(d)
    return R
for f in sys.argv[1:]:
    R=load(f); n=len(R)
    m=lambda k,S=R: sum(r[k] for r in S)/max(1,len(S))
    inter=[r for r in R if r['i']]; intra=[r for r in R if not r['i']]
    print(f"{f}: MBs {n} inter {len(inter)} intra {len(intra)} | per MB mean: gap {m('gap'):.2f} go {m('go'):.2f} pred {m('pred'):.2f} me {m('me'):.2f} icw {m('icw'):.2f} outw {m('outw'):.2f} ne {m('ne'):.2f}")
    print(f"   inter: go {m('go',inter):.2f} me {m('me',inter):.2f} dec {m('dec',inter):.2f} mcw {m('mcw',inter):.2f} mc {m('mc',inter):.2f} outw {m('outw',inter):.2f}; intra: go {m('go',intra):.2f} me {m('me',intra):.2f} outw {m('outw',intra):.2f}")
    for name,S in (('x odd',[r for r in inter if r['mvx']&4]),('y odd',[r for r in inter if r['mvy']&4]),('both even',[r for r in inter if not (r['mvx']|r['mvy'])&4])):
        print(f"   {name:9s} {len(S):5d}: go {m('go',S):.2f} mc {m('mc',S):.2f} mcw {m('mcw',S):.2f} dec {m('dec',S):.2f}")
    print("   me hist", sorted(collections.Counter(r['me'] for r in R).items())[:14])
    print("   mc hist", sorted(collections.Counter(r['mc'] for r in inter).items()))
