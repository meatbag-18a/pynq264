#!/usr/bin/env python3
"""Phase 6b step 9 (small): the new core (rtl/h264/h264_core.v, Verilator
tb_core) vs x264 Baseline on short 1080p sequences.

`run` mode, per clip (sim/hardh264/regress.py SOURCES) and QP:
  * core: NFRAMES frames from source frame 0, IDR every --idr (10: 1 I + 9 P;
    1: all intra), one tb_core run (no gaps, no back-pressure). Stream =
    h264hdr.py --num-ref-frames 1 --deblocking-off + the core's NALs.
    Conformance: ffmpeg -xerror silent and decode == recon (cropped to
    1080). PSNR/SSIM of the recon vs the source (ffmpeg psnr/ssim, whole
    sequence). Per frame: bytes, cycles, intra/skip MB counts (STAT).
  * x264 (--x264): libx264 -profile:v baseline, preset medium, tune psnr,
    -qp QP, keyint = --idr (no scenecut), with deblocking on and off
    (no-deblock=1).
Results append to --out as JSON lines.

`bd` mode: Bjontegaard delta rate (PSNR-Y, cubic fit of log rate over the
overlapping PSNR range) of the core vs each x264 variant, per clip.

    source pynq/env.sh
    sim/h264/eval_6b.py run --tb build/h264/vl_core_z/tb_core --clips crowd_run --qp 26 --frames 10 --idr 10 --x264
    sim/h264/eval_6b.py bd --out build/h264/eval6b/results.jsonl
"""
import argparse
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
sys.path.insert(0, str(ROOT / "sim/hardh264"))
from regress import SOURCES  # noqa: E402
from run import read_source, pad_yuv, crop_yuv, ffmpeg_metrics  # noqa: E402

W, H, PH = 1920, 1080, 1088
NMB = 120 * 68
FPS = 30.0
# extra sources: frame 0 of the regression's testsrc2 ("graphics"), frozen
# (a desktop-like static picture)
EXTRA = {"static": "lavfi:testsrc2=size=1920x1080:rate=30,loop=loop=-1:size=1"}


def kv(line):
    return {k: int(v) for k, v in re.findall(r"(\w+)=(\d+)", line)}


def run_core(a, work, src, pad, n, clip, qp):
    out, rec = work / "out.264", work / "rec.yuv"
    hdr = work / "hdr.264"
    if not hdr.exists():
        hdr.write_bytes(subprocess.run([sys.executable, "-I", str(ROOT / "sim/hardh264/h264hdr.py"), str(W), str(H),
                                        "--num-ref-frames", "1", "--deblocking-off"],
                                       check=True, capture_output=True).stdout)
    t = time.time()
    p = subprocess.run(["nice", "-n", "19", a.tb, str(W), str(PH), str(n), str(qp), "0", str(pad), str(out), str(rec)],
                       text=True, capture_output=True, env=dict(os.environ, TB_IDR_INTERVAL=str(a.idr)))
    r = dict(enc="core", clip=clip, qp=qp, frames=n, idr=a.idr, rc=p.returncode, sim_s=round(time.time() - t, 1))
    fr = [kv(ln) for ln in p.stdout.splitlines() if ln.startswith("FRAME")]
    st = [kv(ln) for ln in p.stdout.splitlines() if ln.startswith("STAT")]
    if p.returncode or len(fr) != n:
        r["error"] = (p.stdout + p.stderr)[-500:]
        return r
    r["per_frame"] = [dict(n=f["n"], idr=f["idr"], p=f["p"], bytes=f["bytes"], cycles=f["cycles"],
                           intra=s["intra"], skip=s["skip"], max_mb_cycles=s["max_mb_cycles"])
                      for f, s in zip(fr, st)]
    r["bytes"] = sum(f["bytes"] for f in fr)
    stream = work / "full.264"
    stream.write_bytes(hdr.read_bytes() + out.read_bytes())
    dec = work / "dec.yuv"
    d = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-xerror", "-y", "-i", str(stream), "-f", "rawvideo",
                        "-pix_fmt", "yuv420p", str(dec)], text=True, capture_output=True)
    recc = work / "rec_crop.yuv"
    crop_yuv(rec, recc, W, PH, W, H)
    r["ffmpeg_msgs"] = d.stderr.strip()[:300]
    r["recon_match"] = d.returncode == 0 and dec.exists() and dec.read_bytes() == recc.read_bytes()
    r.update(ffmpeg_metrics(src, recc, W, H))
    return r


def run_x264(work, src, n, clip, qp, keyint, deblock):
    out = work / "x264.264"
    params = f"keyint={keyint}:min-keyint={keyint}:scenecut=0" + ("" if deblock else ":no-deblock=1")
    t = time.time()
    subprocess.run(["nice", "-n", "19", "ffmpeg", "-nostdin", "-v", "error", "-y", "-s", f"{W}x{H}", "-pix_fmt",
                    "yuv420p", "-f", "rawvideo", "-r", str(FPS), "-i", str(src), "-c:v", "libx264", "-profile:v",
                    "baseline", "-preset", "medium", "-tune", "psnr", "-threads", "2", "-qp", str(qp),
                    "-x264-params", params, str(out)], check=True, capture_output=True)
    dec = work / "x264dec.yuv"
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", "-i", str(out), "-f", "rawvideo", "-pix_fmt", "yuv420p",
                    str(dec)], check=True, capture_output=True)
    r = dict(enc=f"x264_k{keyint}_{'db' if deblock else 'nodb'}", clip=clip, qp=qp, frames=n, idr=keyint,
             bytes=out.stat().st_size, sim_s=round(time.time() - t, 1))
    r.update(ffmpeg_metrics(src, dec, W, H))
    return r


def cmd_run(a):
    work = Path(a.work)
    work.mkdir(parents=True, exist_ok=True)
    src_of = dict(SOURCES, **EXTRA)
    ok = True
    for clip in a.clips.split(","):
        src = work / f"{clip}_{a.frames}f.yuv"
        pad = work / f"{clip}_{a.frames}f_pad.yuv"
        if not pad.exists():
            read_source(src_of[clip], W, H, a.frames, 0, 1, src)
            pad_yuv(src, pad, W, H, W, PH)
        for qp in [int(q) for q in a.qp.split(",")]:
            rs = [] if a.no_core else [run_core(a, work, src, pad, a.frames, clip, qp)]
            if a.x264:
                rs += [run_x264(work, src, a.frames, clip, qp, a.idr, db) for db in (True, False)]
            for r in rs:
                r["kbits_per_frame"] = round(8 * r["bytes"] / r["frames"] / 1000, 1) if "bytes" in r else None
                if r["enc"] == "core" and ("error" in r or r["ffmpeg_msgs"] or not r["recon_match"]):
                    ok = False
                s = {k: v for k, v in r.items() if k != "per_frame"}
                print(json.dumps(s), flush=True)
                with open(a.out, "a") as f:
                    f.write(json.dumps(r) + "\n")
    return 0 if ok else 1


def bd_rate(r1, d1, r2, d2):
    """Bjontegaard delta rate of set 2 vs set 1 in % (cubic fit of log rate vs PSNR)."""
    l1, l2 = np.log(r1), np.log(r2)
    p1, p2 = np.polyfit(d1, l1, 3), np.polyfit(d2, l2, 3)
    lo, hi = max(min(d1), min(d2)), min(max(d1), max(d2))
    if hi <= lo:
        return None
    i1 = np.polyval(np.polyint(p1), hi) - np.polyval(np.polyint(p1), lo)
    i2 = np.polyval(np.polyint(p2), hi) - np.polyval(np.polyint(p2), lo)
    return (np.exp((i2 - i1) / (hi - lo)) - 1) * 100


def cmd_bd(a):
    rows = [json.loads(ln) for ln in open(a.out) if ln.strip()]
    rows = [r for r in rows if "psnr_y" in r and r["frames"] == a.frames]
    # last result per (enc, clip, qp, idr) wins
    pts = {}
    for r in rows:
        pts[(r["enc"], r["clip"], r["idr"], r["qp"])] = r
    out = []
    for idr in sorted({k[2] for k in pts}):
        for clip in sorted({k[1] for k in pts if k[2] == idr}):
            core = sorted((v for k, v in pts.items() if k[0] == "core" and k[1] == clip and k[2] == idr),
                          key=lambda r: r["qp"])
            if len(core) < 4:
                continue
            res = dict(clip=clip, idr=idr, core_qps=[r["qp"] for r in core])
            for enc in ("db", "nodb"):
                x = sorted((v for k, v in pts.items() if k[0] == f"x264_k{idr}_{enc}" and k[1] == clip and k[2] == idr),
                           key=lambda r: r["qp"])
                if len(x) < 4:
                    continue
                b = bd_rate([r["bytes"] for r in x], [r["psnr_y"] for r in x],
                            [r["bytes"] for r in core], [r["psnr_y"] for r in core])
                res[f"bd_vs_{enc}"] = None if b is None else round(b, 1)
            out.append(res)
            print(json.dumps(res))
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("mode", choices=["run", "bd"])
    ap.add_argument("--tb", default=str(ROOT / "build/h264/vl_core/tb_core"))
    ap.add_argument("--clips", default="crowd_run,old_town,minecraft")
    ap.add_argument("--qp", default="20,26,32,38")
    ap.add_argument("--frames", type=int, default=10)
    ap.add_argument("--idr", type=int, default=10, help="IDR interval (core and x264 keyint)")
    ap.add_argument("--x264", action="store_true")
    ap.add_argument("--no-core", action="store_true")
    ap.add_argument("--work", default=str(ROOT / "build/h264/eval6b"))
    ap.add_argument("--out", default=str(ROOT / "build/h264/eval6b/results.jsonl"))
    a = ap.parse_args()
    return cmd_run(a) if a.mode == "run" else cmd_bd(a)


if __name__ == "__main__":
    sys.exit(main())
