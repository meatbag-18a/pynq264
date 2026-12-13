#!/usr/bin/env python3
"""Coarse motion search study on the bit-exact model (me.py), task Q1.

    source pynq/env.sh
    C=sim/h264/tools/coarse_me/coarse.py
    $C prep                                     # 10 frames of each clip -> build/h264/coarse/src
    $C pans  --cfg base,gmv,probe1              # synthetic pans / cut: P mix, bits, ffmpeg check
    $C clips --cfg base --clips minecraft       # 1080p crop, QP 20/26/32/38, IDR 10, ffmpeg check
    $C bd base                                  # BD-rate (PSNR-Y) of every cfg vs base, per clip
    $C list

Results append to build/h264/coarse/{pans,clips}.jsonl (JSON lines).
Every stream is decoded by ffmpeg and compared with the model's
reconstruction; a mismatch is reported and makes the exit status 1.
"""
import argparse
import json
import math
import os
import random
import subprocess
import sys
import time
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[4]
MAIN = ROOT.parents[1] if ROOT.parent.name == "build" else ROOT     # corpus lives in the main checkout
sys.path.insert(0, str(ROOT / "sim/h264/models"))
import bitstream as bs  # noqa: E402
import check_pframes as cp  # noqa: E402
import me  # noqa: E402
import mvpred  # noqa: E402

OUT = ROOT / "build/h264/coarse"
SRC = OUT / "src"
CORPUS = {"crowd_run": "crowd_run_1080p50", "old_town": "old_town_cross_1080p50", "minecraft": "MINECRAFT",
          "csgo": "CSGO"}
W, H = 1920, 1080

CROSS8 = ((-8, 0), (8, 0), (0, -8), (0, 8))
RING8 = tuple((dx, dy) for dy in (-8, 0, 8) for dx in (-8, 0, 8) if (dx, dy) != (0, 0))
# name -> MeParams options. S1 cycles: 4 per candidate, 1 per partial read (see the doc).
CFGS = {
    "base": {},
    # (a) dominant MV of the previous P picture
    "gmv": dict(gmv=True),
    "vote": dict(gmv="vote"),
    # (b) fixed long-range candidates
    "h8": dict(ring=((-8, 0), (8, 0))),
    "cross8": dict(ring=CROSS8),
    "cross8z": dict(ring=CROSS8, ring_centre="zero"),
    "ring8": dict(ring=RING8),
    # (b') rotating full-range probes
    "probe1": dict(probe=1),
    "probe2": dict(probe=2),
    "probe4": dict(probe=4),
    "probe1l": dict(probe=1, late=True),
    "probe2l": dict(probe=2, late=True),
    "probe4l": dict(probe=4, late=True),
    # (c) pre-searches
    "psad4": dict(psad=4),
    "psad8": dict(psad=8),
    "psad16": dict(psad=16),
    "psad8x2": dict(psad=8, psad_q=(0, 2)),
    "dec4": dict(dec4=True),
    "full": dict(full=True),
    # combinations
    "gmv_probe1": dict(gmv=True, probe=1),
    "vote_probe1": dict(gmv="vote", probe=1),
    "vote_probe2": dict(gmv="vote", probe=2),
    "vote_probe1l": dict(gmv="vote", probe=1, late=True),
    "vote_probe2l": dict(gmv="vote", probe=2, late=True),
    "vote_probe4l": dict(gmv="vote", probe=4, late=True),
    "vote_psad8l": dict(gmv="vote", psad=8, late=True),
    "vote_psad4": dict(gmv="vote", psad=4),
    "vote_psad8": dict(gmv="vote", psad=8),
    "gmv_probe2": dict(gmv=True, probe=2),
    "gmv_psad4": dict(gmv=True, psad=4),
    "gmv_psad8": dict(gmv=True, psad=8),
    "gmv_psad12": dict(gmv=True, psad=12),
    "gmv_dec4": dict(gmv=True, dec4=True),
    "gmv_probe1_dec4": dict(gmv=True, probe=1, dec4=True),
    # zero-cycle trade-offs: every coarse evaluation is paid for with a ring corner
    "pay": dict(gmv="vote", probe=1, late=True, xc_dedup=True, pay=True),
    "pay_half": dict(gmv="vote", probe=1, late=True, xc_dedup=True, pay=True, probe_every=2),
    "pay_probe": dict(probe=1, late=True, pay=True),
    "pay_gmv": dict(gmv="vote", xc_dedup=True, pay=True),
    "pay_col": dict(gmv="vote", probe=1, late=True, xc_dedup=True, pay=True, gmv_for_col=True),
    # slot sharing: gmv in the co-located slot when that is empty, the probe in ring slot (+2, +2)
    "z1": dict(zc=True, gmv="vote", probe=1),
    "z2": dict(zc=True, gmv="vote", probe=1, probe_every=2),
    "z1s": dict(zc=True, gmv="vote", probe=1, vote_sat=63, probe_step1=True),
    "z1s15": dict(zc=True, gmv="vote", probe=1, vote_sat=15, probe_step1=True),
    "odd_z1": dict(zc=True, gmv="vote", probe=1, even_only=False, refine_pts=16, probe_all=True),
    "odd_z2": dict(zc=True, gmv="vote", probe=1, probe_every=2, even_only=False, refine_pts=16, probe_all=True),
    "dedup": dict(gmv="vote", probe=1, late=True, xc_dedup=True),
    # the RTL's schemes on todo/me-combined: z = COARSE_RTL (slot sharing), v1 = the first built scheme;
    # r1 = ODD_MV = 1 with the step-1 ring
    "z": dict(me.COARSE_RTL),
    "r1": dict(even_only=False, pattern="r1"),
    "r1_z": dict(even_only=False, pattern="r1", probe_all=True, **me.COARSE_RTL),
    "r1_v1": dict(even_only=False, pattern="r1", probe_all=True, **me.COARSE_V1),
    "c1c2": dict(even_only=False, pattern="c1c2"),
    "c1c2_z": dict(even_only=False, pattern="c1c2", probe_all=True, **me.COARSE_RTL),
    # fixed slots (no swap per MB), as measured before the swap was chosen: A (0,1)/(0,-1),
    # B (1,0)/(-1,0), C (0,2)/(0,-2); F: C swapped per MB
    "c1c2_zA": dict(even_only=False, pattern="c1c2", probe_all=True, zc_slots=(6, 1, 6, 1), **me.COARSE_RTL),
    "c1c2_zB": dict(even_only=False, pattern="c1c2", probe_all=True, zc_slots=(4, 3, 4, 3), **me.COARSE_RTL),
    "c1c2_zC": dict(even_only=False, pattern="c1c2", probe_all=True, zc_slots=(7, 0, 7, 0), **me.COARSE_RTL),
    "c1c2_zF": dict(even_only=False, pattern="c1c2", probe_all=True, zc_slots=(7, 0, 0, 7), **me.COARSE_RTL),
    "z_fix": dict(zc_slots=(7, 0, 7, 0), **me.COARSE_RTL),
    "r1_zfix": dict(even_only=False, pattern="r1", probe_all=True, zc_slots=(7, 0, 7, 0), **me.COARSE_RTL),
    "c1x2": dict(even_only=False, pattern="c1x2"),
    "c1x2_z": dict(even_only=False, pattern="c1x2", probe_all=True, **me.COARSE_RTL),
    "r1_full": dict(even_only=False, pattern="r1", full=True),
    # with odd MVs and the 16-point refinement (task Q2's mode); the probes stay on the even grid
    "odd": dict(even_only=False, refine_pts=16),
    "odd_vote_probe1l": dict(even_only=False, refine_pts=16, gmv="vote", probe=1, late=True),
    "odd_vote_probe1": dict(even_only=False, refine_pts=16, gmv="vote", probe=1),
    "odd_vote_probe1la": dict(even_only=False, refine_pts=16, gmv="vote", probe=1, late=True, probe_all=True),
    "odd_pay": dict(even_only=False, refine_pts=16, gmv="vote", probe=1, late=True, probe_all=True, xc_dedup=True,
                    pay=True),
    "odd_full": dict(even_only=False, refine_pts=16, full=True),
}


# Fast SAD for this study: numpy on the reference picture instead of the
# window-cache model's per-sample reads (same values; me.py's self-test and
# check_pframes.py keep the window model and its access checks). --slow-sad
# turns it off.
_FAST = {}
_ORIG_EPF, _ORIG_SAD = me.encode_p_frame, me.sad16


def _epf(src, ref, qp, mvctx, colmv, p=me.MeParams(), stats=None):
    _FAST["ref"] = np.array(ref.y.p, dtype=np.int32).reshape(ref.y.h, ref.y.w)
    _FAST["src"] = np.array(src.y.p, dtype=np.int32).reshape(src.y.h, src.y.w)
    return _ORIG_EPF(src, ref, qp, mvctx, colmv, p, stats)


def _sad16(src, win, mbx, mby, mv):
    x0, y0 = 16 * mbx, 16 * mby
    return int(np.abs(_FAST["src"][y0:y0 + 16, x0:x0 + 16]
                      - _FAST["ref"][y0 + mv[1]:y0 + mv[1] + 16, x0 + mv[0]:x0 + mv[0] + 16]).sum())


def fast_sad(on):
    me.encode_p_frame, me.sad16 = (_epf, _sad16) if on else (_ORIG_EPF, _ORIG_SAD)


def params(name):
    return me.MeParams(**CFGS[name])


# ---------------------------------------------------------------- synthetic pans

def xcontent(kind, r, mbw, mbh, n, **kw):
    """check_pframes.content plus "xpan": segments [(first frame, world, (vx, vy))]
    of global translation; a new world number is a scene cut. kw noise: +-noise."""
    if kind != "xpan":
        yield from ORIG_CONTENT(kind, r, mbw, mbh, n, **kw)
        return
    Wd, Hd = 16 * mbw + 64, 16 * mbh + 64
    worlds = {}
    ox = oy = 0
    segs = kw["segs"]
    for i in range(n):
        f0, wid, v = [s for s in segs if s[0] <= i][-1]
        if wid not in worlds:
            worlds[wid] = CachedWorld(r, Wd, Hd)
        if i:
            ox, oy = ox - v[0], oy - v[1]
        yield cp.view(worlds[wid], mbw, mbh, ox, oy, noise=kw.get("noise", 0), r=r)


class CachedWorld(cp.World):
    """check_pframes.World with a disk cache (the texture generator takes
    ~15 s at 480x272): keyed by the random state before, which is restored
    to the state after, so the content is the same as without the cache."""

    def __init__(self, r, W, H, kind="mixed"):
        import hashlib
        import pickle
        key = hashlib.sha1(repr((r.getstate(), W, H, kind)).encode()).hexdigest()[:20]
        f = OUT / "worlds" / key
        if f.exists():
            self.p, state = pickle.loads(f.read_bytes())
            r.setstate(state)
            return
        super().__init__(r, W, H, kind)
        f.parent.mkdir(parents=True, exist_ok=True)
        tmp = f.with_suffix(".%d" % os.getpid())
        tmp.write_bytes(pickle.dumps((self.p, r.getstate())))
        tmp.rename(f)


ORIG_CONTENT = cp.content
cp.content = xcontent
cp.World = CachedWorld

PANS = [    # name, kind, kw
    ("static", "static", {}),
    ("pan_2_m2", "pan", {"v": (2, -2)}),
    ("pan_m4_2", "pan", {"v": (-4, 2)}),
    ("pan_10_6", "pan", {"v": (10, 6)}),
    ("pan_10_6_noise2", "xpan", {"segs": [(0, 0, (10, 6))], "noise": 2}),
    ("pan_m24_12", "pan", {"v": (-24, 12)}),
    ("pan_odd_7_3", "pan", {"v": (7, 3)}),
    ("pan_odd_m5_3", "pan", {"v": (-5, 3)}),
    ("pan_36_0", "pan", {"v": (36, 0)}),            # beyond the +-32 range
    ("pan_0_18", "pan", {"v": (0, 18)}),            # beyond the +-16 range
    ("cut_pan", "xpan", {"segs": [(0, 0, (10, 6)), (5, 1, (-12, 4))]}),      # scene cut at P picture 5
    ("accel", "xpan", {"segs": [(0, 0, (4, 0)), (3, 0, (8, 2)), (6, 0, (14, 4))]}),
    ("object", "object", {"objects": 3}),
]


def clip_pan(clip, v, n, mbw, mbh):
    """A real texture panned: crops of frame 0 of a clip, the content moving by v per picture."""
    pics = []
    x0, y0 = 640, 320
    for i in range(n):
        pics += load(clip, 1, x0 - i * v[0], y0 - i * v[1], mbw, mbh)
    return pics


def cmd_pans(a):
    bad = 0
    Wp, Hp = [int(v) for v in a.size.split("x")]
    mbw, mbh = Wp // 16, Hp // 16
    pans = list(PANS)
    if a.clip_pan:      # e.g. crowd_run:10,6
        clip, v = a.clip_pan.split(":")
        v = tuple(int(x) for x in v.split(","))
        pans = [(f"{clip}_pan_{v[0]}_{v[1]}".replace("-", "m"), "clip", dict(clip=clip, v=v))]
        a.only = None
    for name, kind, kw in pans:
        if a.only and name not in a.only.split(","):
            continue
        if kind == "clip":
            pics = clip_pan(kw["clip"], kw["v"], a.frames, mbw, mbh)
        else:
            pics = list(cp.content(kind, random.Random(a.seed), mbw, mbh, a.frames, **kw))
        for cfg in a.cfg.split(","):
            for qp in [int(q) for q in a.qp.split(",")]:
                fr, stream, want = encode(pics, qp, params(cfg))
                ok = ffmpeg_ok(stream, want, f"{cfg}_{name}_qp{qp}")
                P = [x for x in fr if "intra" in x]
                n = sum(x["n"] for x in P)
                row = dict(cfg=cfg, case=name, qp=qp, size=a.size, frames=a.frames, ok=ok,
                           intra=100 * sum(x["intra"] for x in P) / n, skip=100 * sum(x["skip"] for x in P) / n,
                           pbits=sum(x["bits"] for x in P) / n, slots=sum(x["slots"] for x in P) / n,
                           intra_f=[round(100 * x["intra"] / x["n"]) for x in P])
                with open(OUT / "pans.jsonl", "a") as f:
                    f.write(json.dumps(row) + "\n")
                print(f"{cfg:12s} {name:16s} qp{qp} intra {row['intra']:5.1f} % skip {row['skip']:5.1f} % "
                      f"P bits/MB {row['pbits']:7.1f} slots {row['slots']:5.2f} intra % per P picture {row['intra_f']} "
                      f"{'ok' if ok else 'FFMPEG MISMATCH'}", flush=True)
                bad += not ok
    return bad


# ---------------------------------------------------------------- real clips

def cmd_prep(a):
    SRC.mkdir(parents=True, exist_ok=True)
    for c, d in CORPUS.items():
        subprocess.run(["nice", "-n", "19", "ffmpeg", "-nostdin", "-v", "error", "-y", "-i",
                        str(MAIN / "build/corpus" / d / "clip30.y4m"), "-vf", "format=yuv420p", "-frames:v", "10",
                        "-f", "rawvideo", str(SRC / f"{c}.yuv")], check=True)
        print("prepared", c, flush=True)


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
        pics.append(cp.intra.Pic(mbw, mbh, y.flatten().tolist(), u.flatten().tolist(), v.flatten().tolist()))
    return pics


def encode(pics, qp, p, idr=10):
    """-> (per-frame dicts, stream bytes, reconstruction bytes)."""
    mbw, mbh = pics[0].mbw, pics[0].mbh
    mvctx, colmv = mvpred.MvContext(mbw, mbh), mvpred.ColMvStore(mbw * mbh)
    ref = None
    fn = idr_id = 0
    out, stream, want = [], bytearray(cp.headers(16 * mbw, 16 * mbh)), bytearray()
    for i, src in enumerate(pics):
        isidr = i % idr == 0
        if isidr:
            fn = 0
        fp = bs.FrameParams(mbw, mbh, "I" if isidr else "P", isidr, fn, idr_id, qp)
        row = dict(i=i, n=mbw * mbh)
        if isidr:
            idr_id += 1
            mbs, rec = me.encode_i_frame(src, qp, mvctx, colmv)
        else:
            mbs, rec, decs = me.encode_p_frame(src, ref, qp, mvctx, colmv, p)
            ds = [decs[(k % mbw, k // mbw)] for k in range(mbw * mbh)]
            row.update(skip=sum(1 for m, d in zip(mbs, ds) if m.kind == bs.P16 and m.cbp() == 0 and d.is_skip_mv),
                       intra=sum(1 for m in mbs if m.kind != bs.P16),
                       slots=sum(d.slots for d in ds), slots_max=max(d.slots for d in ds),
                       pre=sum(d.pre_reads for d in ds),
                       far=sum(1 for d in ds if d.kind == bs.P16 and
                               max(abs(d.mv[0] - d.mvp[0]), abs(d.mv[1] - d.mvp[1])) > 16))
        nal = bs.slice_nal(fp, mbs)
        stream += nal
        want += cp.crop_yuv(rec, 16 * mbw, 16 * mbh)
        e = np.array(src.y.p, dtype=np.int32) - np.array(rec.y.p, dtype=np.int32)
        row.update(bits=8 * len(nal), mse=float(np.mean(e * e)))
        out.append(row)
        ref = rec
        fn = (fn + 1) & 15
    return out, bytes(stream), bytes(want)


def ffmpeg_ok(stream, want, tag):
    d = OUT / "streams"
    d.mkdir(parents=True, exist_ok=True)
    path = d / f"{tag}.264"
    path.write_bytes(stream)
    pr = subprocess.run(["nice", "-n", "19", "ffmpeg", "-nostdin", "-v", "error", "-xerror", "-err_detect", "explode",
                         "-i", str(path), "-f", "rawvideo", "-"], capture_output=True)
    ok = pr.returncode == 0 and not pr.stderr.strip() and pr.stdout == want
    if ok:
        path.unlink()
    return ok


def cmd_clips(a):
    bad = 0
    cx, cy, cw, ch = [int(v) for v in a.crop.split(":")]
    for cfg in a.cfg.split(","):
        p = params(cfg)
        for clip in a.clips.split(","):
            pics = load(clip, a.frames, 16 * cx, 16 * cy, cw, ch)
            for qp in [int(q) for q in a.qp.split(",")]:
                t = time.time()
                fr, stream, want = encode(pics, qp, p)
                ok = ffmpeg_ok(stream, want, f"{cfg}_{clip}_{a.crop.replace(':', '_')}_qp{qp}")
                bad += not ok
                r = dict(cfg=cfg, clip=clip, crop=[cx, cy, cw, ch], qp=qp, frames=fr, ok=ok, t=round(time.time() - t, 1))
                with open(OUT / "clips.jsonl", "a") as f:
                    f.write(json.dumps(r) + "\n")
                P = [x for x in fr if "intra" in x]
                n = sum(x["n"] for x in P)
                print(f"{cfg:12s} {clip:10s} qp{qp} P bits/MB {sum(x['bits'] for x in P) / n:7.1f} "
                      f"skip {100 * sum(x['skip'] for x in P) / n:5.1f} intra {100 * sum(x['intra'] for x in P) / n:5.1f} "
                      f"slots {sum(x['slots'] for x in P) / n:5.2f} (max {max(x['slots_max'] for x in P)}) "
                      f"{'ok' if ok else 'FFMPEG MISMATCH'} t {r['t']}", flush=True)
    return bad


# ---------------------------------------------------------------- BD-rate

def cmd_bd(a):
    sys.path.insert(0, str(ROOT / "sim/h264"))
    from eval_6b import bd_rate
    rows = {}
    for ln in open(a.res or OUT / "clips.jsonl"):
        r = json.loads(ln)
        if a.crop and ":".join(str(v) for v in r["crop"]) != a.crop:
            continue
        rows[(r["cfg"], r["clip"], tuple(r["crop"]), r["qp"])] = r        # last run wins

    def pts(cfg, clip):
        ks = sorted(k for k in rows if k[0] == cfg and k[1] == clip)
        qps = sorted({k[3] for k in ks})
        R, D, mix = [], [], []
        for q in qps:
            fr = [f for k in ks if k[3] == q for f in rows[k]["frames"]]
            px = sum(f["n"] for f in fr)
            R.append(sum(f["bits"] for f in fr))
            D.append(10 * math.log10(255 ** 2 / (sum(f["mse"] * f["n"] for f in fr) / px)))
            P = [f for f in fr if "intra" in f]
            n = sum(f["n"] for f in P)
            mix.append((q, 100 * sum(f["skip"] for f in P) / n, 100 * sum(f["intra"] for f in P) / n,
                        sum(f["bits"] for f in P) / n, sum(f["slots"] for f in P) / n,
                        max(f["slots_max"] for f in P), sum(f["pre"] for f in P) / n))
        return qps, R, D, mix

    cfgs = a.cfgs or sorted({k[0] for k in rows})
    clips = sorted({k[1] for k in rows if k[0] == a.base})
    print("BD-rate (PSNR-Y) vs", a.base, "| per QP: skip % / intra % / P bits per MB; slots = mean (max) evals per P MB")
    for c in cfgs:
        line, bds = [], []
        for cl in clips:
            q0, R0, D0, _ = pts(a.base, cl)
            q1, R1, D1, mix = pts(c, cl)
            if q0 != q1 or len(q0) < 4:
                line.append(f"{cl} n/a")
                continue
            b = bd_rate(R0, D0, R1, D1)
            bds.append(b)
            line.append(f"{cl} {b:+.1f} % [" + " ".join(f"{q}:{s:.0f}/{i:.0f}/{pb:.0f}" for q, s, i, pb, *_ in mix)
                        + f"] slots {np.mean([m[4] for m in mix]):.1f} ({max(m[5] for m in mix)})"
                        + (f" pre {np.mean([m[6] for m in mix]):.1f}" if mix[0][6] else ""))
        print(f"{c:16s} mean {np.mean(bds) if bds else float('nan'):+6.1f} %")
        for ln in line:
            print("      ", ln)


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("prep")
    sub.add_parser("list")
    s = sub.add_parser("pans")
    s.add_argument("--cfg", default="base")
    s.add_argument("--size", default="480x272")
    s.add_argument("--frames", type=int, default=10)
    s.add_argument("--qp", default="26")
    s.add_argument("--only", help="comma-separated case names")
    s.add_argument("--seed", type=int, default=7)
    s.add_argument("--clip-pan", help="CLIP:vx,vy: frame 0 of a clip panned by v per picture, instead of the synthetic cases")
    s = sub.add_parser("clips")
    s.add_argument("--cfg", default="base")
    s.add_argument("--clips", default="crowd_run,old_town,minecraft")
    s.add_argument("--qp", default="20,26,32,38")
    s.add_argument("--crop", default="16:16:48:28", help="mbx:mby:mbw:mbh of the 1080p frame")
    s.add_argument("--frames", type=int, default=10)
    s = sub.add_parser("bd")
    s.add_argument("base")
    s.add_argument("cfgs", nargs="*")
    s.add_argument("--res")
    s.add_argument("--crop")
    ap.add_argument("--slow-sad", action="store_true", help="SAD through the window-cache model (access checks)")
    a = ap.parse_args()
    fast_sad(not a.slow_sad)
    OUT.mkdir(parents=True, exist_ok=True)
    if a.cmd == "list":
        for k, v in CFGS.items():
            print(f"{k:16s} {v}")
        return 0
    return {"prep": cmd_prep, "pans": cmd_pans, "clips": cmd_clips, "bd": cmd_bd}[a.cmd](a)


if __name__ == "__main__":
    sys.exit(1 if main() else 0)
