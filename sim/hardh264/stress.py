#!/usr/bin/env python3
"""Randomised stress run of the hardh264 core (Verilator model).

Many short encodes, each with:
  * a random frame size (multiples of 16, 16..352 x 16..288; sometimes wide
    rows up to 1920 x 32, and occasionally a full 1920 x 1088 frame);
  * random content: uniform and Gaussian noise, flat areas (including 0 and
    255), hard edges, 0/255 checkerboards (largest coefficients), gradients,
    impulses, and random patchworks of all of these, per plane;
  * a random QP 0..51 per frame (low QPs, i.e. high bitrates, weighted up);
  * random input gaps and occasional long input stalls (tb.cpp TB_GAP_MAX).

Every frame must finish (tb.cpp's watchdog flags a hang) and be conformant:
ffmpeg decodes it with no error, and the decode with the loop filter skipped
equals the encoder's reconstruction. Failing cases are kept with their input
under build/h264/stress/<run>/fail/.

The core has no output handshake, so output back-pressure does not apply.

    source pynq/env.sh
    sim/hardh264/build.sh
    sim/hardh264/stress.py --mbs 10000000            # ~3 h on 2 cores
    sim/hardh264/stress.py --mbs 20000 --seed 5      # quick check
"""
import argparse
import json
import os
import random
import shutil
import subprocess
import sys
import time
from multiprocessing import Pool
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[2]
TB = Path(os.environ.get("STRESS_TB", ROOT / "build/h264/vl/tb"))	# override: test the harness on another model
HDR = ROOT / "sim/hardh264/h264hdr.py"


# ---------------------------------------------------------------- content
def region(rng, h, w):
    """One rectangle of content, uint8."""
    k = rng.integers(10)
    if k == 0:			# uniform noise, full range
        return rng.integers(0, 256, (h, w))
    if k == 1:			# Gaussian noise around a random level
        return rng.normal(rng.integers(0, 256), rng.choice([4, 16, 40, 80]), (h, w))
    if k == 2:			# flat, often at the extremes
        return np.full((h, w), rng.choice([0, 255, rng.integers(0, 256)]))
    if k == 3:			# 0/255 checkerboard, period 1..8 (largest coefficients)
        p = int(rng.integers(1, 9))
        yy, xx = np.indices((h, w))
        return ((yy // p + xx // p) % 2) * 255
    if k == 4:			# hard edges: stripes
        p = int(rng.integers(1, 17))
        a, b = rng.integers(0, 256, 2)
        idx = np.indices((h, w))[int(rng.integers(2))]
        return np.where((idx // p) % 2 == 0, a, b)
    if k == 5:			# gradient
        yy, xx = np.indices((h, w))
        return (xx * rng.uniform(-4, 4) + yy * rng.uniform(-4, 4) + rng.integers(0, 256)) % 256
    if k == 6:			# sparse impulses on a flat field
        base = np.full((h, w), rng.integers(0, 256))
        m = rng.random((h, w)) < rng.uniform(0.001, 0.05)
        base[m] = rng.choice([0, 255], m.sum())
        return base
    if k == 7:			# small random "glyph" rectangles (desktop/text-like)
        base = np.full((h, w), rng.choice([0, 255, 230, 30]))
        for _ in range(int(rng.integers(1, 30))):
            y0, x0 = rng.integers(0, h), rng.integers(0, w)
            base[y0:y0 + rng.integers(1, 6), x0:x0 + rng.integers(1, 6)] = rng.integers(0, 256)
        return base
    if k == 8:			# noise of small amplitude on a gradient
        yy, xx = np.indices((h, w))
        return (xx + yy) * rng.uniform(0, 2) + rng.normal(128, 6, (h, w))
    return rng.integers(0, 256, (h, w)) // 32 * 32	# posterised noise


def plane(rng, h, w):
    if rng.random() < 0.4:		# one content type for the whole plane
        p = region(rng, h, w)
    else:						# patchwork of rectangles
        p = np.zeros((h, w))
        for _ in range(int(rng.integers(2, 12))):
            y0, x0 = int(rng.integers(0, h)), int(rng.integers(0, w))
            rh, rw = int(rng.integers(1, h - y0 + 1)), int(rng.integers(1, w - x0 + 1))
            p[y0:y0 + rh, x0:x0 + rw] = region(rng, rh, rw)
    return np.clip(np.rint(p), 0, 255).astype(np.uint8)


def frames(rng, w, h, n):
    out = bytearray()
    for _ in range(n):
        out += plane(rng, h, w).tobytes()
        out += plane(rng, h // 2, w // 2).tobytes()
        out += plane(rng, h // 2, w // 2).tobytes()
    return bytes(out)


# ---------------------------------------------------------------- one job
def pick(rng):
    r = rng.random()
    if r < 0.02:
        w, h, n = 1920, 1088, 1
    elif r < 0.10:
        w, h, n = 16 * int(rng.integers(60, 121)), 16 * int(rng.integers(1, 3)), int(rng.integers(1, 3))
    else:
        w, h, n = 16 * int(rng.integers(1, 23)), 16 * int(rng.integers(1, 19)), int(rng.integers(1, 4))
    gap = int(rng.choice([0, 0, 1, 3, 8, 32]))
    return w, h, n, gap


def run_job(args):
    job, seed, workdir, faildir = args
    rng = np.random.default_rng([seed, job])
    w, h, n, gap = pick(rng)
    d = Path(workdir) / ("j%d" % (job % 64))
    d.mkdir(parents=True, exist_ok=True)
    yuv, s264, rec, full, dec = (d / x for x in ("in.yuv", "out.264", "rec.yuv", "full.264", "dec.yuv"))
    yuv.write_bytes(frames(rng, w, h, n))
    env = dict(os.environ, TB_SEED=str(seed * 1000003 + job), TB_GAP_MAX=str(gap), TB_QP_RANDOM="1")
    mbs = w * h // 256 * n
    res = dict(job=job, w=w, h=h, frames=n, gap=gap, mbs=mbs, status="ok")
    t = time.time()
    try:
        p = subprocess.run([str(TB), str(w), str(h), str(n), "26", "0", str(yuv), str(s264), str(rec)],
                           env=env, capture_output=True, text=True, timeout=120 + mbs * 0.05)
        log = p.stdout + p.stderr
    except subprocess.TimeoutExpired as e:
        log = (e.stdout or "") if isinstance(e.stdout, str) else ""
        p = None
    res["sim_s"] = round(time.time() - t, 2)
    fl = [l.split() for l in log.splitlines() if l.startswith("FRAME ")]
    res["qps"] = [int(x.split("=")[1]) for f in fl for x in f if x.startswith("qp=")]
    res["clk2"] = [int(x.split("=")[1]) for f in fl for x in f if x.startswith("clk2=")]
    res["bytes"] = [int(x.split("=")[1]) for f in fl for x in f if x.startswith("bytes=")]
    if p is None or p.returncode != 0 or len(fl) != n:
        res["status"] = "hang" if (p is not None and p.returncode == 3) else "sim-error"
        res["detail"] = log[-400:]
    else:
        hdr = subprocess.run([sys.executable, "-I", str(HDR), str(w), str(h)], capture_output=True, check=True).stdout
        full.write_bytes(hdr + s264.read_bytes())
        q = subprocess.run(["ffmpeg", "-v", "error", "-xerror", "-skip_loop_filter", "all", "-f", "h264",
                            "-i", str(full), "-f", "rawvideo", "-y", str(dec)], capture_output=True, text=True)
        if q.returncode != 0 or q.stderr.strip():
            res["status"] = "decode-error"
            res["detail"] = q.stderr[-400:]
        elif dec.read_bytes() != rec.read_bytes():
            res["status"] = "mismatch"
    if res["status"] != "ok":
        f = Path(faildir) / ("job%07d" % job)
        f.mkdir(parents=True, exist_ok=True)
        for x in (yuv, s264, rec, full, dec):
            if x.exists():
                shutil.copy(x, f / x.name)
        (f / "case.json").write_text(json.dumps(dict(res, seed=seed, env={k: env[k] for k in
                                     ("TB_SEED", "TB_GAP_MAX", "TB_QP_RANDOM")}, log=log[-4000:]), indent=1))
    return res


# ---------------------------------------------------------------- main
def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--mbs", type=int, default=10_000_000, help="stop after this many macroblocks")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--jobs", type=int, default=os.cpu_count() or 1)
    ap.add_argument("--name", default=None, help="run name (default: seed<N>)")
    a = ap.parse_args()
    out = ROOT / "build/h264/stress" / (a.name or "seed%d" % a.seed)
    work, fail = out / "work", out / "fail"
    out.mkdir(parents=True, exist_ok=True)
    total = dict(jobs=0, frames=0, mbs=0, clk2=0, bytes=0, status={}, qp_frames=[0] * 52,
                 max_clk2_per_mb=0.0, max_bits_per_mb=0.0, seed=a.seed, target_mbs=a.mbs)
    t0 = time.time()
    last = 0.0

    def gen():
        job = 0
        while True:
            yield (job, a.seed, str(work), str(fail))
            job += 1

    with Pool(a.jobs) as pool, open(out / "jobs.jsonl", "w") as jl:
        for r in pool.imap_unordered(run_job, gen(), chunksize=1):
            jl.write(json.dumps(r) + "\n")
            total["jobs"] += 1
            total["status"][r["status"]] = total["status"].get(r["status"], 0) + 1
            if r["status"] == "ok":
                mb1 = r["w"] * r["h"] // 256
                total["frames"] += r["frames"]
                total["mbs"] += r["mbs"]
                total["clk2"] += sum(r["clk2"])
                total["bytes"] += sum(r["bytes"])
                for q, c, b in zip(r["qps"], r["clk2"], r["bytes"]):
                    total["qp_frames"][q] += 1
                    if mb1 >= 4:	# tiny frames are dominated by fixed per-frame costs
                        total["max_clk2_per_mb"] = max(total["max_clk2_per_mb"], c / mb1)
                    total["max_bits_per_mb"] = max(total["max_bits_per_mb"], 8 * b / mb1)
            else:
                print("FAIL job %d: %s (%dx%d, %d frames, gap %d, QPs %s)" % (
                    r["job"], r["status"], r["w"], r["h"], r["frames"], r["gap"], r["qps"]), flush=True)
            now = time.time()
            if now - last > 60 or total["mbs"] >= a.mbs:
                last = now
                total["elapsed_s"] = round(now - t0)
                (out / "summary.json").write_text(json.dumps(total, indent=1))
                print("%6.0f s  jobs %d  frames %d  MBs %d (%.1f %%)  %s" % (
                    now - t0, total["jobs"], total["frames"], total["mbs"],
                    100.0 * total["mbs"] / a.mbs, total["status"]), flush=True)
            if total["mbs"] >= a.mbs:
                pool.terminate()
                break
    total["elapsed_s"] = round(time.time() - t0)
    (out / "summary.json").write_text(json.dumps(total, indent=1))
    bad = sum(v for k, v in total["status"].items() if k != "ok")
    print("done: %d MBs in %d frames (%d jobs), %d failing jobs; summary %s" % (
        total["mbs"], total["frames"], total["jobs"], bad, out / "summary.json"))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
