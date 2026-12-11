#!/usr/bin/env python3
"""P-mode-decision tuning on the bit-exact model (me.py) over 1080p crops.

Config knobs (patched into me.py at run time; the threshold is set
absolutely, so thr_div 8 reproduces the pre-2026-12-11 setting):
  thr_div : SKIP_SAD_THR = int(256 * 0.625 * 2^(QP/6) / thr_div)
  ishift  : intra cost += cost >> ishift (0 = off)
  ic      : intra cost += ic * lambda

ishift < 0 subtracts cost >> -ishift (an intra bonus); ic may be negative.

    source pynq/env.sh
    sim/h264/tools/tune/tune.py --prep                       # 10 frames per clip -> build/h264/tune/src
    sim/h264/tools/tune/tune.py --cfg base:8:0:0 --crops 0:28:16:10,50:8:16:10,90:48:16:10 --frames 6
    sim/h264/tools/tune/bd.py base                           # BD-rate of every cfg vs base

Results append to build/h264/tune/res.jsonl (--out).
"""
import argparse
import json
import math
import sys
import time
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / "sim/h264/models"))
import bitstream as bs  # noqa: E402
import intra  # noqa: E402
import me  # noqa: E402
import mvpred  # noqa: E402

SRC = ROOT / "build/h264/tune/src"
OUT = ROOT / "build/h264/tune/res.jsonl"
# eval_6b.py's sources: the regression clips plus the frozen testsrc2 frame
STATIC = "lavfi:testsrc2=size=1920x1080:rate=30,loop=loop=-1:size=1"
W, H = 1920, 1080
ORIG_ICP = me.intra_cost_p


def set_cfg(thr_div, ishift, ic):
    me.SKIP_SAD_THR = [int(256 * 0.625 * 2 ** (qp / 6.0) / thr_div) for qp in range(52)]

    def icp(d, lam):
        c = ORIG_ICP(d, lam)
        base = d.cost4 if d.kind == intra.I4 else d.cost16
        adj = (base >> abs(ishift)) if ishift else 0
        return c + (adj if ishift > 0 else -adj) + ic * lam
    me.intra_cost_p = icp


def load(clip, n, x0, y0, mbw, mbh):
    fs = W * H * 3 // 2
    data = np.fromfile(SRC / f"{clip}.yuv", dtype=np.uint8)
    pics = []
    for i in range(n):
        f = data[i * fs:(i + 1) * fs]
        Y = f[:W * H].reshape(H, W)
        U = f[W * H:W * H * 5 // 4].reshape(H // 2, W // 2)
        V = f[W * H * 5 // 4:].reshape(H // 2, W // 2)
        y = Y[y0:y0 + 16 * mbh, x0:x0 + 16 * mbw]
        u = U[y0 // 2:y0 // 2 + 8 * mbh, x0 // 2:x0 // 2 + 8 * mbw]
        v = V[y0 // 2:y0 // 2 + 8 * mbh, x0 // 2:x0 // 2 + 8 * mbw]
        pics.append(intra.Pic(mbw, mbh, y.flatten().tolist(), u.flatten().tolist(), v.flatten().tolist()))
    return pics


def encode(pics, qp, idr=10):
    mbw, mbh = pics[0].mbw, pics[0].mbh
    mvctx, colmv = mvpred.MvContext(mbw, mbh), mvpred.ColMvStore(mbw * mbh)
    ref = None
    fn = 0
    out = []
    for i, src in enumerate(pics):
        isidr = i % idr == 0
        if isidr:
            fn = 0
        st = {}
        fp = bs.FrameParams(mbw, mbh, "I" if isidr else "P", isidr, fn, 0, qp)
        if isidr:
            mbs, rec = me.encode_i_frame(src, qp, mvctx, colmv)
        else:
            mbs, rec, decs = me.encode_p_frame(src, ref, qp, mvctx, colmv, me.MeParams(), st)
        nal = bs.slice_nal(fp, mbs)
        e = np.array(src.y.p, dtype=np.int32) - np.array(rec.y.p, dtype=np.int32)
        mse = float(np.mean(e * e))
        nskip = 0 if isidr else sum(1 for k, m in enumerate(mbs) if m.kind == bs.P16 and m.cbp() == 0
                                     and decs[(k % mbw, k // mbw)].is_skip_mv)
        nintra = sum(1 for m in mbs if m.kind != bs.P16) if not isidr else 0
        out.append(dict(i=i, bits=8 * len(nal), mse=mse, skip=nskip, intra=nintra, n=mbw * mbh))
        ref = rec
        fn = (fn + 1) & 15
    return out


def prep(clips, n):
    """Source frames 0..n-1 of each clip, 1080p yuv420p, as eval_6b.py reads them."""
    sys.path.insert(0, str(ROOT / "sim/hardh264"))
    from regress import SOURCES
    from run import read_source
    srcs = dict(SOURCES, static=STATIC)
    SRC.mkdir(parents=True, exist_ok=True)
    for c in clips:
        read_source(srcs[c], W, H, n, 0, 1, SRC / f"{c}.yuv")
        print("prepared", c, flush=True)


def main():
    global OUT
    ap = argparse.ArgumentParser()
    ap.add_argument("--prep", action="store_true", help="read the sources (10 frames) and exit")
    ap.add_argument("--cfg", help="name:thr_div:ishift:ic")
    ap.add_argument("--out", default=str(OUT))
    ap.add_argument("--clips", default="crowd_run,old_town,minecraft")
    ap.add_argument("--qp", default="20,26,32,38")
    ap.add_argument("--crops", default="40:12:10:8,100:40:10:8", help="mbx:mby:mbw:mbh,...")
    ap.add_argument("--frames", type=int, default=4)
    a = ap.parse_args()
    OUT = Path(a.out)
    OUT.parent.mkdir(parents=True, exist_ok=True)
    if a.prep:
        prep(a.clips.split(",") + ["static"], 10)
        return
    if not a.cfg:
        ap.error("--cfg is required (or --prep)")
    name, td, sh, ic = a.cfg.split(":")
    set_cfg(float(td), int(sh), int(ic))
    for clip in a.clips.split(","):
        crops = [tuple(int(v) for v in c.split(":")) for c in a.crops.split(",")]
        for cx, cy, cw, ch in crops:
            pics = load(clip, a.frames, 16 * cx, 16 * cy, cw, ch)
            for qp in [int(q) for q in a.qp.split(",")]:
                t = time.time()
                fr = encode(pics, qp)
                r = dict(cfg=name, clip=clip, crop=[cx, cy, cw, ch], qp=qp, frames=fr, t=round(time.time() - t, 1))
                with open(OUT, "a") as f:
                    f.write(json.dumps(r) + "\n")
                P = fr[1:]
                n = sum(p["n"] for p in P)
                print(name, clip, (cx, cy), qp, "Pbits", sum(p["bits"] for p in P) // len(P),
                      "skip %.1f intra %.1f" % (100 * sum(p["skip"] for p in P) / n, 100 * sum(p["intra"] for p in P) / n),
                      "t", r["t"], flush=True)


if __name__ == "__main__":
    main()
