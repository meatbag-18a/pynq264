#!/usr/bin/env python3
"""Task Q2: odd integer MVs with bilinear chroma, measured on the bit-exact
model (me.py) over 1080p crops. See README.md and docs/todo-q2-odd-mv.md.

    oddmv.py prep [--corpus DIR]                 # 10 frames per clip -> build/h264/odd_mv/src
    oddmv.py run VARIANT [--clips ..] [--crops ..] [--frames N] [--qp ..] [--check]
    oddmv.py pan VARIANT --v DX,DY [...]         # synthetic pan: a crop of frame 0 moving by (DX, DY) per picture
    oddmv.py variants

A variant is a name from VARIANTS. Results append to
build/h264/odd_mv/res.jsonl (--out), one line per (variant, clip, crop, QP),
in tune.py's format (so tune/bd.py --res reads it) plus the ME slot and MV
parity counts. --check decodes every stream with ffmpeg and compares it with
the model reconstruction, as check_pframes.py does.
"""
import argparse
import json
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / "sim/h264/models"))
import bitstream as bs  # noqa: E402
import intra  # noqa: E402
import me  # noqa: E402
import mvpred  # noqa: E402

SRC = ROOT / "build/h264/odd_mv/src"
OUT = ROOT / "build/h264/odd_mv/res.jsonl"
W, H = 1920, 1080
CLIPS = {"crowd_run": "crowd_run_1080p50/clip30.y4m", "old_town": "old_town_cross_1080p50/clip30.y4m",
         "minecraft": "MINECRAFT/clip30.y4m"}

P = me.MeParams
# name -> (MeParams, refinement passes for the cycle estimate)
VARIANTS = {
    "base":   P(),                                          # today: even MVs, step-2 ring
    "r2r1":   P(even_only=False, pattern="r2r1"),           # 8 + 8, two passes (the plan's 16-point mode)
    "full2":  P(even_only=False, pattern="full2"),          # 24, one pass
    "r2c1":   P(even_only=False, pattern="r2c1"),           # 8 + 4, two passes
    "c2c1":   P(even_only=False, pattern="c2c1"),           # 4 + 4, two passes
    "r1":     P(even_only=False, pattern="r1"),             # 8, one pass
    "c1c2":   P(even_only=False, pattern="c1c2"),           # 8, one pass
    "c1x2":   P(even_only=False, pattern="c1x2"),           # 8, one pass
    "r1c2":   P(even_only=False, pattern="r1c2"),           # 12, one pass
    "r1r2":   P(even_only=False, pattern="r1r2"),           # 16, one pass
    "r1r1":   P(even_only=False, pattern="r1r1"),           # 8 + 8, two passes
    "y1":     P(even_only=False, pattern="y1", even_x=True),         # 8, one pass; odd in y only
    "e_r2r1": P(even_only=False, pattern="r2r1", cand_even=True),   # even candidates, odd only in the last ring
    "e_r2c1": P(even_only=False, pattern="r2c1", cand_even=True),
}


def cycles(slots, passes):
    """p_me go -> done for one MB (rtl/h264/p/p_me.v): 4 per evaluated MV, 16
    per dependent phase (the candidates and each refinement pass: set-up and
    the drain of window 7 + SAD + sum + cost), 6 fixed. Matches the p_me
    bench: 10 evals 78, 11 evals 82 cycles with one refinement pass."""
    return 6 + 4 * slots + 16 * (1 + passes)


def frames_of(clip, n):
    fs = W * H * 3 // 2
    data = np.fromfile(SRC / f"{clip}.yuv", dtype=np.uint8)
    out = []
    for i in range(n):
        f = data[i * fs:(i + 1) * fs]
        out.append((f[:W * H].reshape(H, W), f[W * H:W * H * 5 // 4].reshape(H // 2, W // 2),
                    f[W * H * 5 // 4:].reshape(H // 2, W // 2)))
    return out


def crop(fr, x0, y0, mbw, mbh):
    """x0, y0 in luma pel, even."""
    Y, U, V = fr
    y = Y[y0:y0 + 16 * mbh, x0:x0 + 16 * mbw]
    u = U[y0 // 2:y0 // 2 + 8 * mbh, x0 // 2:x0 // 2 + 8 * mbw]
    v = V[y0 // 2:y0 // 2 + 8 * mbh, x0 // 2:x0 // 2 + 8 * mbw]
    return intra.Pic(mbw, mbh, y.flatten().tolist(), u.flatten().tolist(), v.flatten().tolist())


def pan_pics(fr, x0, y0, mbw, mbh, v, n):
    """A (dx, dy)-per-picture pan over one frame. Luma moves by whole pels;
    chroma is the 2x-upsampled plane sampled at the same luma positions (so
    an odd offset is a true half-sample chroma shift, as a camera pan gives)."""
    Y, U, V = fr
    up = lambda p: np.repeat(np.repeat(p, 2, 0), 2, 1).astype(np.int32)
    U2, V2 = up(U), up(V)
    pics = []
    for i in range(n):
        x, y = x0 + i * v[0], y0 + i * v[1]
        ly = Y[y:y + 16 * mbh, x:x + 16 * mbw]
        ds = lambda p: ((p[y:y + 16 * mbh:2, x:x + 16 * mbw:2] + p[y:y + 16 * mbh:2, x + 1:x + 16 * mbw + 1:2]
                         + p[y + 1:y + 16 * mbh + 1:2, x:x + 16 * mbw:2]
                         + p[y + 1:y + 16 * mbh + 1:2, x + 1:x + 16 * mbw + 1:2] + 2) >> 2)
        pics.append(intra.Pic(mbw, mbh, ly.flatten().tolist(), ds(U2).flatten().tolist(),
                              ds(V2).flatten().tolist()))
    return pics


def encode(pics, qp, p, idr=10, check=False):
    mbw, mbh = pics[0].mbw, pics[0].mbh
    mvctx, colmv = mvpred.MvContext(mbw, mbh), mvpred.ColMvStore(mbw * mbh)
    ref, fn, out, nals, recs = None, 0, [], [], []
    npass = len(me.refine_passes(p))
    for i, src in enumerate(pics):
        isidr = i % idr == 0
        if isidr:
            fn = 0
        fp = bs.FrameParams(mbw, mbh, "I" if isidr else "P", isidr, fn, 0, qp)
        d = dict(i=i, n=mbw * mbh, skip=0, intra=0)
        if isidr:
            mbs, rec = me.encode_i_frame(src, qp, mvctx, colmv)
        else:
            mbs, rec, decs = me.encode_p_frame(src, ref, qp, mvctx, colmv, p, {})
            d["skip"] = sum(1 for k, m in enumerate(mbs) if m.kind == bs.P16 and m.cbp() == 0
                            and decs[(k % mbw, k // mbw)].is_skip_mv)
            d["intra"] = sum(1 for m in mbs if m.kind != bs.P16)
            sl = [x.slots for x in decs.values()]
            d["slots"], d["slots_max"] = sum(sl), max(sl)
            d["cyc"], d["cyc_max"] = sum(cycles(s, npass) for s in sl), cycles(max(sl), npass)
            d["odd"] = sum(1 for x in decs.values() if x.kind == bs.P16 and (x.mv[0] & 4 or x.mv[1] & 4))
        nal = bs.slice_nal(fp, mbs)
        e = np.array(src.y.p, dtype=np.int32) - np.array(rec.y.p, dtype=np.int32)
        d["bits"], d["mse"] = 8 * len(nal), float(np.mean(e * e))
        for nm, sp, rp in (("mse_u", src.u, rec.u), ("mse_v", src.v, rec.v)):
            e = np.array(sp.p, dtype=np.int32) - np.array(rp.p, dtype=np.int32)
            d[nm] = float(np.mean(e * e))
        out.append(d)
        nals.append(nal)
        recs.append(rec)
        ref = rec
        fn = (fn + 1) & 15
    if check:
        ffmpeg_check(mbw, mbh, nals, recs)
    return out


def ffmpeg_check(mbw, mbh, nals, recs):
    """ffmpeg decode == model reconstruction, every frame, byte for byte."""
    w, h = 16 * mbw, 16 * mbh
    hdr = subprocess.run([sys.executable, str(ROOT / "sim/hardh264/h264hdr.py"), str(w), str(h),
                          "--num-ref-frames", "1", "--deblocking-off"], check=True, capture_output=True).stdout
    with tempfile.TemporaryDirectory() as td:
        f = Path(td) / "s.264"
        f.write_bytes(hdr + b"".join(nals))
        r = subprocess.run(["ffmpeg", "-v", "error", "-xerror", "-err_detect", "explode", "-i", str(f),
                            "-f", "rawvideo", "-pix_fmt", "yuv420p", "-"], capture_output=True)
        assert r.returncode == 0 and not r.stderr, ("ffmpeg", r.stderr[-300:])
        want = b"".join(bytes(x.y.p) + bytes(x.u.p) + bytes(x.v.p) for x in recs)
        assert r.stdout == want, "ffmpeg decode != model reconstruction"


def emit(out, rec):
    out.parent.mkdir(parents=True, exist_ok=True)
    with open(out, "a") as f:
        f.write(json.dumps(rec) + "\n")
    Pf = [x for x in rec["frames"] if "slots" in x]
    n = sum(x["n"] for x in Pf)
    print(rec["cfg"], rec["clip"], rec["crop"][:2], rec["qp"], "Pbits/MB %.0f" % (sum(x["bits"] for x in Pf) / n),
          "skip %.1f intra %.1f odd %.1f" % tuple(100 * sum(x[k] for x in Pf) / n for k in ("skip", "intra", "odd")),
          "slots %.1f cyc %.1f" % (sum(x["slots"] for x in Pf) / n, sum(x["cyc"] for x in Pf) / n),
          "ffmpeg-ok" if rec.get("checked") else "", "t", rec["t"], flush=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=("prep", "run", "pan", "variants"))
    ap.add_argument("variant", nargs="?")
    ap.add_argument("--corpus", default="/home/user/projects/fpga-video-mirror/build/corpus")
    ap.add_argument("--out", default=str(OUT))
    ap.add_argument("--clips", default="crowd_run,old_town,minecraft")
    ap.add_argument("--qp", default="20,26,32,38")
    ap.add_argument("--crops", default="0:28:16:10,50:8:16:10,90:48:16:10", help="mbx:mby:mbw:mbh,...")
    ap.add_argument("--frames", type=int, default=10)
    ap.add_argument("--v", default="1,0", help="pan: luma pel per picture")
    ap.add_argument("--check", action="store_true", help="ffmpeg decode == model recon for every stream")
    a = ap.parse_args()
    if a.cmd == "variants":
        for k, p in VARIANTS.items():
            pt = me.refine_passes(p)
            print(f"{k:8s} even_only={p.even_only} cand_even={p.cand_even} passes={[len(x) for x in pt]}")
        return
    if a.cmd == "prep":
        sys.path.insert(0, str(ROOT / "sim/hardh264"))
        from run import read_source
        SRC.mkdir(parents=True, exist_ok=True)
        for c, rel in CLIPS.items():
            read_source(str(Path(a.corpus) / rel), W, H, 10, 0, 1, SRC / f"{c}.yuv")
            print("prepared", c, flush=True)
        return
    p = VARIANTS[a.variant]
    crops = [tuple(int(v) for v in c.split(":")) for c in a.crops.split(",")]
    qps = [int(q) for q in a.qp.split(",")]
    for clip in a.clips.split(","):
        fr = frames_of(clip, 1 if a.cmd == "pan" else a.frames)
        for cx, cy, cw, ch in crops:
            if a.cmd == "pan":
                v = tuple(int(x) for x in a.v.split(","))
                pics = pan_pics(fr[0], 16 * cx, 16 * cy, cw, ch, v, a.frames)
                name = f"pan{v[0]}_{v[1]}_{clip}"
            else:
                pics = [crop(f, 16 * cx, 16 * cy, cw, ch) for f in fr]
                name = clip
            for qp in qps:
                t = time.time()
                frs = encode(pics, qp, p, check=a.check)
                emit(Path(a.out), dict(cfg=a.variant, clip=name, crop=[cx, cy, cw, ch], qp=qp, frames=frs,
                                       checked=a.check, t=round(time.time() - t, 1)))


if __name__ == "__main__":
    main()
