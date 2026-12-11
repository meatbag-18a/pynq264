#!/usr/bin/env python3
"""BD-rate (PSNR-Y) of each cfg in tune.py's results vs a base cfg, per
clip, plus the P mix and bits (s = P_Skip %, i = intra %, pb = P bits/MB).

    sim/h264/tools/tune/bd.py BASE [CFG ...] [--res build/h264/tune/res.jsonl]
"""
import json, math, sys
from collections import defaultdict
from pathlib import Path
import numpy as np
ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / "sim/h264"))
from eval_6b import bd_rate  # noqa: E402
args = sys.argv[1:]
res = ROOT / "build/h264/tune/res.jsonl"
if "--res" in args:
    k = args.index("--res")
    res = Path(args[k + 1])
    del args[k:k + 2]
sys.argv = [sys.argv[0]] + args
rows = [json.loads(l) for l in open(res)]
agg = defaultdict(lambda: dict(bits=0, se=0.0, px=0, pb=0, pn=0, skip=0, intra=0, np_=0))
for r in rows:
    a = agg[(r["cfg"], r["clip"], r["qp"])]
    npx = r["crop"][2] * r["crop"][3] * 256
    for f in r["frames"]:
        a["bits"] += f["bits"]; a["se"] += f["mse"] * npx; a["px"] += npx
        if f["i"] % 10:
            a["pb"] += f["bits"]; a["pn"] += f["n"]; a["skip"] += f["skip"]; a["intra"] += f["intra"]; a["np_"] += 1
def pt(cfg, clip):
    q = sorted(k[2] for k in agg if k[0] == cfg and k[1] == clip)
    R = [agg[(cfg, clip, x)]["bits"] for x in q]
    D = [10 * math.log10(255 ** 2 / (agg[(cfg, clip, x)]["se"] / agg[(cfg, clip, x)]["px"])) for x in q]
    return q, R, D
base = sys.argv[1]
cfgs = sys.argv[2:] or sorted({k[0] for k in agg})
clips = sorted({k[1] for k in agg if k[0] == base})
for c in cfgs:
    bds = []
    line = []
    for cl in clips:
        q0, R0, D0 = pt(base, cl); q1, R1, D1 = pt(c, cl)
        if q0 != q1 or len(q0) < 4:
            line.append(f"{cl}:n/a"); continue
        b = bd_rate(R0, D0, R1, D1)
        if cl != "static":      # mean over natural content only (static: I frames dominate)
            bds.append(b)
        line.append(f"{cl}:{b:+.1f}")
    mix = []
    for cl in clips:
        for x in sorted(k[2] for k in agg if k[0] == c and k[1] == cl):
            a = agg[(c, cl, x)]
            if a["pn"]:
                mix.append(f"{cl[:3]}{x}:s{100*a['skip']/a['pn']:.0f}/i{100*a['intra']/a['pn']:.0f}/pb{a['pb']/a['pn']:.0f}")
    print(f"{c:14s} mean {np.mean(bds) if bds else float('nan'):+6.1f}%  " + " ".join(line))
    print("   ", " ".join(mix))
