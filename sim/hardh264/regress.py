#!/usr/bin/env python3
"""Regression runner for the H.264 encoder core (Verilator model).

Encodes a deterministic (seeded) set of cases -- corpus clips and synthetic
sources, at sizes from QCIF to 1080p, over QPs 0..51 -- and treats any
non-conformance as a hard failure:

  * the model must exit 0 (exit 3 = watchdog = hang) within its time limit
    and report one `FRAME` line and one slice per frame;
  * the header (SPS+PPS, from the profile's header command) followed by the
    slices must decode in ffmpeg (`-v error -xerror`) with no output at all;
  * every decoded frame must equal the encoder's reconstruction byte for byte
    (profile `old`: decoded with `-skip_loop_filter all`, since the intra core
    cannot disable deblocking; profile `new`: the stream disables deblocking
    and is decoded plainly).

Modes:
  quick  every source at small sizes (QCIF/CIF, 2-3 frames), all 52 QPs
         spread over the sources, plus two 1080p cases; a few minutes.
  full   every source x every QP 0..51 at 1080p, --frames frames (default
         10, or 30 for the new core); hours. Start it yourself.

The plan, with an estimated time, is printed before anything runs
(`--plan-only` stops there). Results go to build/h264/regress/<name>/
(`results.json`); failing cases are kept in `fail/<case>/` with their input,
outputs and `repro.sh`. Exit code 1 if any case fails.

Models: `--tb PATH` (default build/h264/vl/tb), same CLI for both cores:
    tb W H NFRAMES QP FEEDDELAY in.yuv out.264 rec.yuv
W, H are the padded (multiple-of-16) size; the SPS crops to the real size.
Sequence control for cores with P frames goes through the environment:
TB_IDR_INTERVAL (1 = all IDR; the old core ignores it), plus tb.cpp's
TB_SEED / TB_GAP_MAX.

`--ab OTHER_TB` runs every case through both binaries and requires equal
streams, reconstructions and per-frame FRAME lines (bytes, clk2, qp).
`--inject-fault KIND` corrupts results to prove the checks fire
(byte, recon, hang, dropframe, extra).

    source pynq/env.sh
    sim/hardh264/regress.py --quick                       # ~3-5 min
    sim/hardh264/regress.py --quick --ab build/h264/vl/tb.prev
    sim/hardh264/regress.py --full --plan-only            # estimate only
"""
import argparse
import hashlib
import json
import os
import random
import re
import shlex
import shutil
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
sys.path.insert(0, str(HERE))
from run import read_source, pad_yuv, crop_yuv, split_annexb, ffmpeg_metrics  # noqa: E402

# Sources of the Phase 6b baseline runs (build/h264/runs/*_6b/results.json).
CORPUS = "build/corpus"
SOURCES = [
    ("crowd_run", f"{CORPUS}/crowd_run_1080p50/clip30.y4m"),
    ("old_town", f"{CORPUS}/old_town_cross_1080p50/clip30.y4m"),
    ("minecraft", f"{CORPUS}/MINECRAFT/clip30.y4m"),
    ("csgo", f"{CORPUS}/CSGO/clip30.y4m"),
    ("fractal", "lavfi:mandelbrot=size=1920x1080:rate=30"),
    ("graphics", "lavfi:testsrc2=size=1920x1080:rate=30"),
    ("noisy", "lavfi:testsrc2=size=1920x1080:rate=30,noise=alls=40:allf=t+u"),
    ("vhs_old_town", f"lavfi:movie={CORPUS}/old_town_cross_1080p50/clip30.y4m,scale=720:576,gblur=sigma=0.8,"
                     "scale=1920:1080,chromashift=cbh=4:crh=-4,noise=c0s=14:c1s=20:c2s=20:allf=t,eq=saturation=0.8"),
]
CLIP_FRAMES = 30            # corpus clips are 30 frames long

HDR = f"{sys.executable} -I {HERE / 'h264hdr.py'} {{w}} {{h}}"
PROFILES = {
    # intra-only core: all IDR, deblocking cannot be disabled
    "old": dict(hdr=HDR, decode_flags=["-skip_loop_filter", "all"], idr_interval=1, quick_frames=2,
                full_frames=10),
    # new core (P frames): num_ref_frames = 1 and deblocking disabled in the
    # stream. h264hdr.py must accept these flags (Phase 6b R1).
    "new": dict(hdr=HDR + " --num-ref-frames 1 --deblocking-off", decode_flags=[], idr_interval=10,
                quick_frames=3, full_frames=30),
}
QUICK_SIZES = [(176, 144), (352, 288), (208, 120)]   # 208x120: exercises SPS cropping
QUICK_1080 = 2                                        # 1080p cases in quick mode (1 frame each)
CLK2_PER_S = 620e3
CLK2_PER_MB = 900
CASE_OVERHEAD_S = 1.0       # ffmpeg source/decode/metrics per case (small sizes)
FAULTS = ["byte", "recon", "hang", "dropframe", "extra"]


def mbs_of(w, h):
    return ((w + 15) // 16) * ((h + 15) // 16)


def est_s(c, nmodels=1):
    return nmodels * (mbs_of(c["w"], c["h"]) * c["frames"] * CLK2_PER_MB / CLK2_PER_S + CASE_OVERHEAD_S) \
        + mbs_of(c["w"], c["h"]) * c["frames"] * 0.0002     # decode/compare at 1080p


# ---------------------------------------------------------------- plan
def plan(mode, seed, frames, qps, sources):
    rng = random.Random(seed)
    cases = []

    def add(src, w, h, n, qp):
        name, path = src
        start = rng.randrange(0, CLIP_FRAMES - n + 1) if not path.startswith("lavfi:") else 0
        cases.append(dict(id=f"{len(cases):03d}_{name}_{w}x{h}_qp{qp}", clip=name, source=path,
                          w=w, h=h, frames=n, start=start, qp=qp))

    if mode == "quick":
        # every QP in qps once, spread round-robin over a shuffled source order;
        # each QP gets a seeded size
        q = list(qps)
        rng.shuffle(q)
        order = list(sources)
        rng.shuffle(order)
        for i, qp in enumerate(q):
            w, h = QUICK_SIZES[rng.randrange(len(QUICK_SIZES))]
            add(order[i % len(order)], w, h, frames, qp)
        # full-size frames: the extremes of the spread, on seeded sources
        hi = rng.sample(sources, min(QUICK_1080, len(sources)))
        ext = [min(qps), max(qps)] + [rng.choice(qps) for _ in range(QUICK_1080)]
        for i, s in enumerate(hi):
            add(s, 1920, 1080, 1, ext[i])
    else:
        for s in sources:
            for qp in qps:
                add(s, 1920, 1080, frames, qp)
    return cases


# ---------------------------------------------------------------- one case
class Ctx:
    pass


def sh(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, **kw)


def source_yuv(ctx, c):
    """Padded yuv420p input for the model (cached) and the unpadded source."""
    key = f"{c['clip']}_{c['w']}x{c['h']}_f{c['frames']}_s{c['start']}"
    raw, pad = ctx.srcdir / f"{key}.yuv", ctx.srcdir / f"{key}_pad.yuv"
    with ctx.srclock(key):
        if not pad.exists():
            read_source(c["source"], c["w"], c["h"], c["frames"], c["start"], 1, raw)
            pw, ph = (c["w"] + 15) // 16 * 16, (c["h"] + 15) // 16 * 16
            pad_yuv(raw, pad.with_suffix(".tmp"), c["w"], c["h"], pw, ph)
            pad.with_suffix(".tmp").rename(pad)
    return raw, pad


def header(ctx, w, h):
    cmd = ctx.hdr.format(w=w, h=h)
    r = sh(shlex.split(cmd))
    if r.returncode != 0 or not r.stdout:
        raise SystemExit(f"header command failed: {cmd}\n{r.stderr.decode(errors='replace')}")
    return r.stdout, cmd


def frame_lines(text):
    return [ln.strip() for ln in text.splitlines() if ln.startswith("FRAME ")]


def run_tb(ctx, tb, c, pad, d, tag):
    pw, ph = (c["w"] + 15) // 16 * 16, (c["h"] + 15) // 16 * 16
    out, rec = d / f"out{tag}.264", d / f"rec{tag}.yuv"
    cmd = [str(tb), str(pw), str(ph), str(c["frames"]), str(c["qp"]), "0", str(pad), str(out), str(rec)]
    env_add = dict(TB_IDR_INTERVAL=str(ctx.idr_interval), TB_SEED=str(ctx.seed * 1000003 + c["n"]),
                   TB_GAP_MAX=str(ctx.gap_max))
    limit = 60 + mbs_of(c["w"], c["h"]) * c["frames"] * 0.05
    t = time.time()
    try:
        p = subprocess.run(["nice", "-n", str(ctx.nice), *cmd], env=dict(os.environ, **env_add),
                           capture_output=True, text=True, timeout=limit)
        rc, log = p.returncode, p.stdout + p.stderr
    except subprocess.TimeoutExpired as e:
        so = e.stdout or ""
        rc, log = f"timeout ({limit:.0f} s)", so.decode(errors="replace") if isinstance(so, bytes) else so
    return dict(cmd=cmd, env=env_add, rc=rc, log=log, frames=frame_lines(log), out=out, rec=rec,
                sim_s=round(time.time() - t, 2))


def inject(kind, r, c):
    """Test hook: damage one model run so the checks must fire."""
    if kind == "hang":
        r["rc"] = 3
        r["log"] += "\n[inject-fault] watchdog\n"
    elif kind == "dropframe":
        r["frames"] = r["frames"][:-1]
    elif kind == "extra":
        r["frames"] = r["frames"] + [r["frames"][-1]]
    elif kind in ("byte", "recon"):
        f = r["out"] if kind == "byte" else r["rec"]
        b = bytearray(f.read_bytes())
        if kind == "byte":       # middle of the last slice, past its header
            last = bytes(b).rfind(b"\x00\x00\x00\x01")
            i = last + 4 + max(8, (len(b) - last - 4) // 2)
            i = min(i, len(b) - 2)
        else:
            i = len(b) // 2
        b[i] ^= 0x10 if b[i] ^ 0x10 else 0x01
        f.write_bytes(bytes(b))


def decode(stream, out, flags):
    cmd = ["ffmpeg", "-nostdin", "-hide_banner", "-v", "error", "-xerror", *flags,
           "-f", "h264", "-i", str(stream), "-f", "rawvideo", "-y", str(out)]
    # rawvideo in the stream's own pixel format (yuv420p/yuvj420p: same bytes), no range conversion
    p = subprocess.run(cmd, capture_output=True, text=True)
    return p.returncode, (p.stdout + p.stderr).strip(), cmd


def check(ctx, c, r, d, tag, w, h, fs_crop, raw):
    """Conformance of one model run. Returns (errors, metrics, repro cmds)."""
    errs, m, repro = [], {}, []
    n = c["frames"]
    if r["rc"] != 0:
        errs.append("hang (watchdog, exit 3)" if r["rc"] == 3 else f"tb exit {r['rc']}")
    if len(r["frames"]) != n:
        errs.append(f"{len(r['frames'])} FRAME lines, expected {n}")
    if errs or not r["out"].exists() or not r["rec"].exists():
        if not errs:
            errs.append("tb produced no output")
        return errs, m, repro
    pw, ph = (w + 15) // 16 * 16, (h + 15) // 16 * 16
    data = r["out"].read_bytes()
    slices = split_annexb(data)
    if len(slices) != n:
        errs.append(f"{len(slices)} slices, expected {n}")
    recpad = r["rec"].read_bytes()
    if len(recpad) != n * pw * ph * 3 // 2:
        errs.append(f"reconstruction has {len(recpad) / (pw * ph * 1.5):.2f} frames, expected {n}")
        return errs, m, repro
    full = d / f"stream{tag}.264"
    full.write_bytes(ctx.hdrs[(w, h)][0] + data)
    rec = d / f"rec{tag}_crop.yuv"
    crop_yuv(r["rec"], rec, pw, ph, w, h)
    dec = d / f"dec{tag}.yuv"
    rc, txt, cmd = decode(full, dec, ctx.decode_flags)
    repro.append(shlex.join(cmd))
    if rc != 0 or txt:
        errs.append(f"ffmpeg ({' '.join(ctx.decode_flags) or 'plain'}): rc={rc} {txt[:300].replace(chr(10), " | ")}")
    got = dec.read_bytes() if dec.exists() else b""
    want = rec.read_bytes()
    if len(got) != len(want):
        errs.append(f"decoded {len(got) / fs_crop:.2f} frames, expected {n}")
    bad = [i for i in range(n) if got[i * fs_crop:(i + 1) * fs_crop] != want[i * fs_crop:(i + 1) * fs_crop]]
    if bad:
        errs.append(f"decode != reconstruction in frame(s) {bad}")
    # quality: the stream as a viewer decodes it (deblocked for the old core)
    if ctx.decode_flags:
        dec2 = d / f"dec{tag}_lf.yuv"
        rc2, txt2, cmd2 = decode(full, dec2, [])
        repro.append(shlex.join(cmd2))
        if rc2 != 0 or txt2:
            errs.append(f"ffmpeg (plain): rc={rc2} {txt2[:300].replace(chr(10), " | ")}")
    else:
        dec2 = dec
    if dec2.exists() and dec2.stat().st_size == len(want):
        m = ffmpeg_metrics(raw, dec2, w, h)
    clk2 = [int(x) for x in re.findall(r"clk2=(\d+)", "\n".join(r["frames"]))]
    mb1 = mbs_of(w, h)
    m.update(bytes=len(data), bits_per_mb=len(data) * 8 / n / mb1)
    if clk2:
        m.update(clk2=clk2, clk2_per_mb_mean=sum(clk2) / len(clk2) / mb1, clk2_per_mb_max=max(clk2) / mb1)
    return errs, m, repro


def run_case(ctx, c):
    w, h = c["w"], c["h"]
    d = ctx.workdir / c["id"]
    d.mkdir(parents=True, exist_ok=True)
    raw, pad = source_yuv(ctx, c)
    fs_crop = w * h * 3 // 2
    res = dict({k: c[k] for k in ("id", "clip", "w", "h", "frames", "start", "qp")}, status="pass", errors=[])
    tbs = [("", ctx.tb)] + ([("_b", ctx.ab)] if ctx.ab else [])
    runs = {}
    for tag, tb in tbs:
        r = run_tb(ctx, tb, c, pad, d, tag)
        if ctx.fault and tag == "":
            inject(ctx.fault, r, c)
        errs, m, repro = check(ctx, c, r, d, tag, w, h, fs_crop, raw)
        runs[tag] = r
        pre = "B: " if tag else ""
        res["errors"] += [pre + e for e in errs]
        res["sim_s" + tag] = r["sim_s"]
        if tag == "":
            res.update(m)
            res["frame_lines"] = r["frames"]
        r["repro"] = repro
    if ctx.ab and runs[""]["rc"] == 0 and runs["_b"]["rc"] == 0:
        a, b = runs[""], runs["_b"]
        for what, x, y in (("stream", a["out"], b["out"]), ("reconstruction", a["rec"], b["rec"])):
            if not (x.exists() and y.exists() and x.read_bytes() == y.read_bytes()):
                res["errors"].append(f"A/B: {what} differs")
        if a["frames"] != b["frames"]:
            diff = [i for i, (p, q) in enumerate(zip(a["frames"], b["frames"])) if p != q]
            res["errors"].append(f"A/B: FRAME lines differ (frames {diff or 'count'}): "
                                 f"{a['frames'][diff[0]] if diff else len(a['frames'])} vs "
                                 f"{b['frames'][diff[0]] if diff else len(b['frames'])}")
    if res["errors"]:
        res["status"] = "FAIL"
        keep_failure(ctx, c, res, d, pad, raw, runs)
    if not ctx.keep:
        shutil.rmtree(d, ignore_errors=True)
    return res


def keep_failure(ctx, c, res, d, pad, raw, runs):
    f = ctx.faildir / c["id"]
    f.mkdir(parents=True, exist_ok=True)
    shutil.copy(pad, f / "in.yuv")
    shutil.copy(raw, f / "src.yuv")
    for x in d.iterdir():
        if x.is_file():
            shutil.copy(x, f / x.name)
    why = "; ".join(res["errors"]).replace("\n", " | ")
    lines = ["#!/bin/sh", f"# {c['id']}: {why}", f"# run from {ROOT}",
             f"cd {shlex.quote(str(ROOT))}", f"F={shlex.quote(str(f))}"]
    for tag, r in runs.items():
        envs = " ".join(f"{k}={v}" for k, v in r["env"].items())
        cmd = list(r["cmd"])
        cmd[6:9] = ["$F/in.yuv", f"$F/out{tag}.264", f"$F/rec{tag}.yuv"]
        lines.append(f"env {envs} " + " ".join(x if x.startswith("$F") else shlex.quote(x) for x in cmd))
        lines.append(f"{ctx.hdrs[(c['w'], c['h'])][1]} > $F/hdr.264")
        lines.append(f"cat $F/hdr.264 $F/out{tag}.264 > $F/stream{tag}.264")
        for rc in r["repro"]:
            lines.append(rc.replace(str(d), "$F"))
        lines.append(f"cmp $F/dec{tag}.yuv $F/rec{tag}_crop.yuv   # rec{tag}_crop.yuv: rec{tag}.yuv cropped to "
                     f"{c['w']}x{c['h']} (identical when no cropping)")
    if ctx.fault:
        lines.append(f"# NOTE: --inject-fault {ctx.fault} damaged run A; the commands above reproduce the clean run")
    (f / "repro.sh").write_text("\n".join(lines) + "\n")
    (f / "repro.sh").chmod(0o755)
    (f / "case.json").write_text(json.dumps(dict(res, log=runs[""]["log"][-4000:]), indent=1))


# ---------------------------------------------------------------- main
def sha(p):
    return hashlib.sha256(Path(p).read_bytes()).hexdigest()[:16]


def fmt(v, f):
    return f.format(v) if v is not None else "-"


def table(results):
    hdr = "| case | clip | size | QP | frames | bits/MB | CLK2/MB max | mean | PSNR-Y | result |"
    out = [hdr, "|" + "---|" * 10]
    for r in results:
        out.append(f"| {r['id'][:3]} | {r['clip']} | {r['w']}x{r['h']} | {r['qp']} | {r['frames']} | "
                   f"{fmt(r.get('bits_per_mb'), '{:.0f}')} | {fmt(r.get('clk2_per_mb_max'), '{:.0f}')} | "
                   f"{fmt(r.get('clk2_per_mb_mean'), '{:.0f}')} | {fmt(r.get('psnr_y'), '{:.2f}')} | "
                   f"{'pass' if r['status'] == 'pass' else 'FAIL'} |")
    return "\n".join(out)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    g = ap.add_mutually_exclusive_group()
    g.add_argument("--quick", dest="mode", action="store_const", const="quick", help="(default)")
    g.add_argument("--full", dest="mode", action="store_const", const="full")
    ap.set_defaults(mode="quick")
    ap.add_argument("--tb", default=str(ROOT / "build/h264/vl/tb"), help="model binary")
    ap.add_argument("--profile", choices=sorted(PROFILES), default="old")
    ap.add_argument("--hdr-cmd", help="header command template ({w} {h}); default from --profile")
    ap.add_argument("--decode-flags", help="ffmpeg flags for the reconstruction check; default from --profile")
    ap.add_argument("--frames", type=int, help="frames per case (default from profile and mode)")
    ap.add_argument("--idr-interval", type=int, help="TB_IDR_INTERVAL for the model (default from profile)")
    ap.add_argument("--qp", help="QP list, e.g. 0,12,20 or 0-51 (default all 52)")
    ap.add_argument("--clips", help="comma-separated clip names (default all): " + ",".join(s[0] for s in SOURCES))
    ap.add_argument("--only", help="regex on case ids: run only matching cases")
    ap.add_argument("--max-cases", type=int, help="run only the first N planned cases")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--gap-max", type=int, default=0, help="TB_GAP_MAX (random input gaps; inflates CLK2)")
    ap.add_argument("--ab", metavar="OTHER_TB", help="also run OTHER_TB; streams/recon/FRAME lines must match")
    ap.add_argument("--inject-fault", choices=FAULTS, help="test hook: damage every case's run A")
    ap.add_argument("-j", "--jobs", type=int, default=1)
    ap.add_argument("--nice", type=int, default=19)
    ap.add_argument("--name", help="run name (default: <mode>_<profile>_seed<N>)")
    ap.add_argument("--plan-only", action="store_true")
    ap.add_argument("--keep", action="store_true", help="keep every case's work files")
    a = ap.parse_args()
    os.chdir(ROOT)      # sources use paths relative to the repository

    prof = PROFILES[a.profile]
    frames = a.frames or prof["quick_frames" if a.mode == "quick" else "full_frames"]
    if a.qp:
        qps = []
        for part in a.qp.split(","):
            lo, _, hi = part.partition("-")
            qps += range(int(lo), int(hi or lo) + 1)
    else:
        qps = list(range(52))
    assert all(0 <= q <= 51 for q in qps), "QP out of range"
    srcs = [s for s in SOURCES if not a.clips or s[0] in a.clips.split(",")]
    cases = plan(a.mode, a.seed, frames, qps, srcs)
    if a.only:
        cases = [c for c in cases if re.search(a.only, c["id"])]
    if a.max_cases:
        cases = cases[:a.max_cases]
    for i, c in enumerate(cases):
        c["n"] = i

    ctx = Ctx()
    ctx.tb, ctx.ab = Path(a.tb), Path(a.ab) if a.ab else None
    ctx.hdr = a.hdr_cmd or prof["hdr"]
    ctx.decode_flags = shlex.split(a.decode_flags) if a.decode_flags is not None else prof["decode_flags"]
    ctx.idr_interval = a.idr_interval or prof["idr_interval"]
    ctx.seed, ctx.gap_max, ctx.fault, ctx.keep, ctx.nice = a.seed, a.gap_max, a.inject_fault, a.keep, a.nice
    name = a.name or f"{a.mode}_{a.profile}_seed{a.seed}" + (f"_fault_{a.inject_fault}" if a.inject_fault else "")
    out = ROOT / "build/h264/regress" / name

    nm = 2 if a.ab else 1
    total_mb = sum(mbs_of(c["w"], c["h"]) * c["frames"] for c in cases)
    est = sum(est_s(c, nm) for c in cases) / max(1, min(a.jobs, os.cpu_count() or 1))
    print(f"regress: {a.mode} mode, profile {a.profile}, seed {a.seed}, tb {ctx.tb}"
          + (f", A/B vs {ctx.ab}" if ctx.ab else "") + (f", INJECTING FAULT '{a.inject_fault}'" if a.inject_fault else ""))
    print(f"  header: {ctx.hdr}\n  decode check flags: {ctx.decode_flags or '(none)'}; "
          f"TB_IDR_INTERVAL={ctx.idr_interval}; TB_GAP_MAX={ctx.gap_max}")
    for c in cases:
        print(f"  {c['id']:40s} {c['frames']:2d} fr from {c['start']:2d}  ~{est_s(c, nm):6.1f} s")
    cov = sorted({c["qp"] for c in cases})
    print(f"  {len(cases)} cases, {total_mb} MBs x {nm} model(s), QPs covered: {len(cov)}/52"
          f"{'' if len(cov) == 52 else ' ' + str(cov)}")
    print(f"  estimated time: {est / 60:.1f} min ({est / 3600:.2f} h) at {CLK2_PER_S / 1e3:.0f}k CLK2/s, "
          f"{CLK2_PER_MB} CLK2/MB, {a.jobs} job(s)", flush=True)
    if a.plan_only:
        return 0
    for t in [ctx.tb] + ([ctx.ab] if ctx.ab else []):
        if not os.access(t, os.X_OK):
            raise SystemExit(f"model not executable: {t}")

    if out.exists():
        shutil.rmtree(out / "fail", ignore_errors=True)
        shutil.rmtree(out / "work", ignore_errors=True)
    ctx.workdir, ctx.faildir, ctx.srcdir = out / "work", out / "fail", ROOT / "build/h264/regress/_src"
    for p in (ctx.workdir, ctx.srcdir):
        p.mkdir(parents=True, exist_ok=True)
    import threading
    locks, glock = {}, threading.Lock()

    def srclock(key):
        with glock:
            return locks.setdefault(key, threading.Lock())
    ctx.srclock = srclock
    ctx.hdrs = {}
    for w, h in {(c["w"], c["h"]) for c in cases}:
        ctx.hdrs[(w, h)] = header(ctx, w, h)

    t0 = time.time()
    results = [None] * len(cases)

    def one(i):
        c = cases[i]
        try:
            r = run_case(ctx, c)
        except (Exception, SystemExit) as e:      # a harness error is a failure too
            r = dict({k: c[k] for k in ("id", "clip", "w", "h", "frames", "start", "qp")},
                     status="FAIL", errors=[f"harness: {type(e).__name__}: {e}"])
        results[i] = r
        tag = "pass" if r["status"] == "pass" else "FAIL " + "; ".join(r["errors"])
        print(f"[{time.time() - t0:6.0f} s] {c['id']:40s} "
              f"{fmt(r.get('bits_per_mb'), '{:6.0f}')} b/MB  CLK2/MB {fmt(r.get('clk2_per_mb_max'), '{:4.0f}')}  "
              f"PSNR-Y {fmt(r.get('psnr_y'), '{:5.2f}')}  {tag}", flush=True)

    with ThreadPoolExecutor(max(1, a.jobs)) as ex:
        list(ex.map(one, range(len(cases))))
    if not a.keep:
        shutil.rmtree(ctx.workdir, ignore_errors=True)
    elapsed = time.time() - t0
    nfail = sum(r["status"] != "pass" for r in results)
    summary = dict(mode=a.mode, profile=a.profile, seed=a.seed, tb=str(ctx.tb), tb_sha256=sha(ctx.tb),
                   ab=str(ctx.ab) if ctx.ab else None, ab_sha256=sha(ctx.ab) if ctx.ab else None,
                   hdr_cmd=ctx.hdr, decode_flags=ctx.decode_flags, idr_interval=ctx.idr_interval,
                   gap_max=ctx.gap_max, inject_fault=a.inject_fault, argv=sys.argv[1:],
                   cases=len(results), passed=len(results) - nfail, failed=nfail, qps_covered=cov,
                   mbs=total_mb, estimated_s=round(est), elapsed_s=round(elapsed), results=results)
    (out / "results.json").write_text(json.dumps(summary, indent=1))
    print()
    print(table(results))
    print(f"\n{len(results) - nfail}/{len(results)} passed, {nfail} failed, {elapsed:.0f} s "
          f"(estimate {est:.0f} s); {out / 'results.json'}")
    if nfail:
        print(f"failing cases kept in {ctx.faildir}/ (input, outputs, repro.sh)")
    return 1 if nfail else 0


if __name__ == "__main__":
    sys.exit(main())
