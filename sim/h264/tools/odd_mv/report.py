#!/usr/bin/env python3
"""Table of oddmv.py's results: BD-rate (PSNR-Y, eval_6b.bd_rate; rate =
bits of all crops and frames, PSNR from the pooled MSE) of each variant
against BASE per clip, the P-picture mix, ME slots and p_me cycles
(oddmv.cycles, recomputed from the slot counts).

    report.py [--base base] [--md] RES.jsonl [RES.jsonl ...]
"""
import json
import math
import sys
from collections import defaultdict
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / "sim/h264"))
sys.path.insert(0, str(Path(__file__).resolve().parent))
from eval_6b import bd_rate  # noqa: E402
import oddmv  # noqa: E402

args = sys.argv[1:]
base, md = "base", False
if "--base" in args:
    k = args.index("--base")
    base = args[k + 1]
    del args[k:k + 2]
if "--md" in args:
    md = True
    args.remove("--md")
rows = {}
for f in args:
    for l in open(f):
        r = json.loads(l)
        rows[(r["cfg"], r["clip"], tuple(r["crop"]), r["qp"])] = r      # a re-run replaces
agg = defaultdict(lambda: defaultdict(float))
for (cfg, clip, crop, qp), r in rows.items():
    a = agg[(cfg, clip, qp)]
    npx = crop[2] * crop[3] * 256
    npass = len(oddmv.me.refine_passes(oddmv.VARIANTS[cfg]))
    for fr in r["frames"]:
        a["bits"] += fr["bits"]
        a["se"] += fr["mse"] * npx
        a["px"] += npx
        if "slots" in fr:
            for k in ("skip", "intra", "odd", "slots", "n"):
                a[k] += fr[k]
            a["pbits"] += fr["bits"]
            a["cyc"] += oddmv.cycles(fr["slots"] / fr["n"], npass) * fr["n"]
            a["smax"] = max(a["smax"], fr["slots_max"])
    a["npass"] = npass


def pt(cfg, clip):
    q = sorted(k[2] for k in agg if k[:2] == (cfg, clip))
    return q, [agg[(cfg, clip, x)]["bits"] for x in q], \
        [10 * math.log10(255 ** 2 / (agg[(cfg, clip, x)]["se"] / agg[(cfg, clip, x)]["px"])) for x in q]


clips = sorted({k[1] for k in agg if k[0] == base})
cfgs = [c for c in oddmv.VARIANTS if any(k[0] == c for k in agg)]
hdr = ["variant", "passes"] + clips + ["mean", "skip %", "intra %", "odd %", "P bits/MB", "evals mean", "max",
                                      "ME cycles mean", "max"]
out = []
for c in cfgs:
    bds = []
    for cl in clips:
        q0, R0, D0 = pt(base, cl)
        q1, R1, D1 = pt(c, cl)
        bds.append(bd_rate(R0, D0, R1, D1) if q0 == q1 and len(q0) >= 4 else float("nan"))
    t = defaultdict(float)
    for k, a in agg.items():
        if k[0] == c and k[1] in clips:
            for kk in ("skip", "intra", "odd", "slots", "n", "pbits", "cyc"):
                t[kk] += a[kk]
            t["smax"] = max(t["smax"], a["smax"])
            npass = int(a["npass"])
    n = t["n"]
    pts = "+".join(str(len(x)) for x in oddmv.me.refine_passes(oddmv.VARIANTS[c]))
    out.append([c, pts] + ["%+.1f" % b for b in bds] + ["%+.1f" % np.mean(bds), "%.1f" % (100 * t["skip"] / n),
               "%.1f" % (100 * t["intra"] / n), "%.1f" % (100 * t["odd"] / n), "%.0f" % (t["pbits"] / n),
               "%.1f" % (t["slots"] / n), "%d" % t["smax"], "%.1f" % (t["cyc"] / n),
               "%d" % oddmv.cycles(t["smax"], npass)])
if md:
    print("| " + " | ".join(hdr) + " |")
    print("|---|---|" + "---:|" * (len(hdr) - 2))
    for r in out:
        print("| " + " | ".join(r) + " |")
else:
    w = [max(len(str(x)) for x in col) for col in zip(hdr, *out)]
    for r in [hdr] + out:
        print("  ".join(str(x).rjust(n) for x, n in zip(r, w)))
