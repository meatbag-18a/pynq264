#!/usr/bin/env python3
"""Encode a clip with the simulated hardh264 core and measure it.

For each QP:
  * encode every frame (IDR, intra only) with the Verilator model of
    rtl/h264/h264_intra_core.v (or the GHDL behavioural testbench);
  * prepend SPS/PPS to every IDR (sim/hardh264/h264hdr.py) to form an
    Annex B stream;
  * conformance: ffmpeg decodes it with -xerror and no warnings, and its
    output with the loop filter skipped equals the encoder reconstruction;
  * quality: PSNR/SSIM of the normal (deblocked) decode against the source;
  * throughput: CLK2 cycles per macroblock, from the simulation.
Optionally the same clip is encoded with x264 (Baseline profile, all-intra
and IDR every 10 frames) over a QP sweep, for rate/quality curves.

Run `sim/hardh264/build.sh` first. Example:
  sim/hardh264/run.py lavfi:testsrc2=size=1920x1080:rate=30 --frames 4 --qp 20,28 --x264
"""
import argparse
import json
import os
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
sys.path.insert(0, str(HERE))
import h264hdr  # noqa: E402

VLTB = ROOT / "build/h264/vl/tb"
GHDLWORK = ROOT / "build/h264/ghdl"


def sh(cmd, **kw):
    return subprocess.run(cmd, check=True, capture_output=True, text=True, **kw)


def read_source(src, w, h, frames, start, step, out):
    if src.startswith("lavfi:"):
        inp = ["-f", "lavfi", "-i", src[len("lavfi:"):]]
    else:
        inp = ["-i", src]
    sel = f"select=not(mod(n\\,{step}))," if step > 1 else ""
    vf = f"trim=start_frame={start},{sel}setpts=PTS-STARTPTS,scale={w}:{h}:flags=lanczos,format=yuv420p"
    # passthrough: never duplicate or drop frames to fit a frame rate
    sh(["ffmpeg", "-v", "error", "-y", *inp, "-vf", vf, "-fps_mode", "passthrough",
        "-frames:v", str(frames), "-f", "rawvideo", str(out)])
    n = out.stat().st_size // (w * h * 3 // 2)
    if n < frames:
        raise SystemExit(f"source gave only {n} frames")


def planes(buf, w, h):
    y = np.frombuffer(buf, np.uint8, w * h).reshape(h, w)
    u = np.frombuffer(buf, np.uint8, w * h // 4, w * h).reshape(h // 2, w // 2)
    v = np.frombuffer(buf, np.uint8, w * h // 4, w * h * 5 // 4).reshape(h // 2, w // 2)
    return y, u, v


def pad_yuv(src, dst, w, h, pw, ph):
    fs = w * h * 3 // 2
    data = src.read_bytes()
    with open(dst, "wb") as f:
        for i in range(len(data) // fs):
            for p, (pw_, ph_) in zip(planes(data[i * fs:(i + 1) * fs], w, h),
                                     [(pw, ph), (pw // 2, ph // 2), (pw // 2, ph // 2)]):
                f.write(np.pad(p, ((0, ph_ - p.shape[0]), (0, pw_ - p.shape[1])), mode="edge").tobytes())


def crop_yuv(src, dst, pw, ph, w, h):
    fs = pw * ph * 3 // 2
    data = src.read_bytes()
    with open(dst, "wb") as f:
        for i in range(len(data) // fs):
            for p, (cw, ch) in zip(planes(data[i * fs:(i + 1) * fs], pw, ph),
                                   [(w, h), (w // 2, h // 2), (w // 2, h // 2)]):
                f.write(np.ascontiguousarray(p[:ch, :cw]).tobytes())


def split_annexb(data):
    """Split a stream of 00 00 00 01-prefixed slice NALs (one per frame)."""
    parts = data.split(b"\x00\x00\x00\x01")
    return [p for p in parts if p]


def encode_chunk(sim, pw, ph, qp, inp, out264, recyuv, nframes):
    if sim == "vl":
        cmd = [str(VLTB), str(pw), str(ph), str(nframes), str(qp), "0", str(inp), str(out264), str(recyuv)]
    else:
        cmd = ["ghdl", "--elab-run", "--std=08", "-frelaxed", "-fsynopsys", f"--workdir={GHDLWORK}",
               "h264enc_tb", f"-gIMGWIDTH={pw}", f"-gIMGHEIGHT={ph}", f"-gNFRAMES={nframes}",
               f"-gINITQP={qp}", "-gFEEDDELAY=0", f"-gINFILE={inp}", f"-gOUTFILE={out264}",
               f"-gRECFILE={recyuv}", "--ieee-asserts=disable"]
    r = subprocess.run(cmd, capture_output=True, text=True)
    frames = [dict(re.findall(r"(\w+)=(\d+)", ln)) for ln in r.stdout.splitlines() if ln.startswith("FRAME")]
    stalls = [dict(re.findall(r"(\w+)=(\d+)", ln)) for ln in r.stdout.splitlines() if ln.startswith("STALL")]
    hung = r.returncode != 0 or len(frames) != nframes
    return frames, stalls, hung, (r.stderr.strip().splitlines() or [""])[-1]


def ffmpeg_metrics(ref, dist, w, h):
    args = ["ffmpeg", "-hide_banner", "-s", f"{w}x{h}", "-pix_fmt", "yuv420p", "-f", "rawvideo", "-i", str(dist),
            "-s", f"{w}x{h}", "-pix_fmt", "yuv420p", "-f", "rawvideo", "-i", str(ref),
            "-lavfi", "[0:v][1:v]psnr;[0:v][1:v]ssim", "-f", "null", "-"]
    err = subprocess.run(args, capture_output=True, text=True).stderr
    m = {}
    p = re.search(r"PSNR y:([\d.inf]+) u:([\d.inf]+) v:([\d.inf]+) average:([\d.inf]+)", err)
    s = re.search(r"SSIM Y:([\d.]+).*All:([\d.]+)", err)
    if p:
        m.update(psnr_y=float(p.group(1)), psnr_u=float(p.group(2)), psnr_v=float(p.group(3)),
                 psnr_avg=float(p.group(4)))
    if s:
        m.update(ssim_y=float(s.group(1)), ssim_all=float(s.group(2)))
    return m


def decode(stream, out, fps, nodeblock=False):
    args = ["ffmpeg", "-hide_banner", "-v", "warning", "-xerror"]
    if nodeblock:
        args += ["-skip_loop_filter", "all"]
    # The raw stream has no timing: give the demuxer a frame rate, or it warns
    # that it cannot estimate one (not a decoding problem).
    # rawvideo output in the stream's own pixel format (yuv420p or yuvj420p:
    # same bytes) so no range conversion happens.
    args += ["-f", "h264", "-framerate", str(fps), "-i", str(stream), "-f", "rawvideo", "-y", str(out)]
    r = subprocess.run(args, capture_output=True, text=True)
    # The demuxer's probe notice for large raw frames is not a decoding issue.
    benign = "not enough frames to estimate rate"
    warnings = [ln for ln in r.stderr.splitlines() if ln.strip() and benign not in ln]
    return r.returncode == 0, warnings


def run_hardh264(a, d, src, pad, w, h, pw, ph, qp):
    q = d / f"hh_qp{qp}"
    q.mkdir(exist_ok=True)
    fs = pw * ph * 3 // 2
    data = pad.read_bytes()
    n = len(data) // fs
    jobs = max(1, min(a.jobs, n))
    chunks = [list(range(i, n, jobs)) for i in range(jobs)]   # interleaved frame sets
    def work(ci):
        idx = chunks[ci]
        inp = q / f"in{ci}.yuv"
        inp.write_bytes(b"".join(data[i * fs:(i + 1) * fs] for i in idx))
        res = encode_chunk(a.sim, pw, ph, qp, inp, q / f"out{ci}.264", q / f"rec{ci}.yuv", len(idx))
        inp.unlink()
        return res
    with ThreadPoolExecutor(jobs) as ex:
        results = list(ex.map(work, range(jobs)))
    r = {"qp": qp, "frames": n}
    hung = [res[3] for res in results if res[2]]
    if hung:
        r["hung"] = hung[0]
        return r
    # reassemble frames in order
    slices, recs, frames, stalls = [None] * n, [None] * n, [None] * n, [None] * n
    for ci, (fr, st, _, _) in enumerate(results):
        sl = split_annexb((q / f"out{ci}.264").read_bytes())
        rec = (q / f"rec{ci}.yuv").read_bytes()
        for k, i in enumerate(chunks[ci]):
            slices[i] = sl[k]
            recs[i] = rec[k * fs:(k + 1) * fs]
            frames[i] = fr[k]
            stalls[i] = st[k]
        (q / f"out{ci}.264").unlink()
        (q / f"rec{ci}.yuv").unlink()
    hdr = h264hdr.sps(w, h, level_idc=51, full_range=a.full_range) + h264hdr.pps()
    stream = b"".join(hdr + b"\x00\x00\x00\x01" + s for s in slices)
    (q / "stream.264").write_bytes(stream)
    (q / "rec_pad.yuv").write_bytes(b"".join(recs))
    crop_yuv(q / "rec_pad.yuv", q / "rec.yuv", pw, ph, w, h)
    (q / "rec_pad.yuv").unlink()
    ok, warn = decode(q / "stream.264", q / "dec_nolf.yuv", a.fps, nodeblock=True)
    r["decode_ok"] = ok
    r["decode_warnings"] = warn[:5]
    r["recon_match"] = ok and (q / "dec_nolf.yuv").read_bytes() == (q / "rec.yuv").read_bytes()
    ok2, warn2 = decode(q / "stream.264", q / "dec.yuv", a.fps)
    r["decode_ok"] = r["decode_ok"] and ok2
    r["decode_warnings"] += warn2[:5]
    mbs = (pw // 16) * (ph // 16)
    clk2 = [int(f["clk2"]) for f in frames]
    r["bytes"] = len(stream)
    r["mbps"] = len(stream) * 8 / n * a.fps / 1e6
    r["bits_per_mb"] = len(stream) * 8 / n / mbs
    r["clk2_per_mb_mean"] = sum(clk2) / len(clk2) / mbs
    r["clk2_per_mb_max"] = max(clk2) / mbs
    r["rowdrain_frac"] = sum(int(s["rowdrain_clk2"]) for s in stalls) / sum(clk2)
    # CLK2 needed for 1080p30 (8160 MBs) at this content's worst frame
    r["clk2_mhz_for_1080p30"] = r["clk2_per_mb_max"] * 8160 * 30 / 1e6
    r.update(ffmpeg_metrics(src, q / "dec.yuv", w, h))
    for f in ("dec_nolf.yuv", "dec.yuv", "rec.yuv"):
        if not a.keep:
            (q / f).unlink(missing_ok=True)
    return r


def run_x264(a, d, src, w, h, keyint, qp):
    out = d / f"x264_k{keyint}_qp{qp}.264"
    sh(["ffmpeg", "-v", "error", "-y", "-s", f"{w}x{h}", "-pix_fmt", "yuv420p", "-f", "rawvideo",
        "-r", str(a.fps), "-i", str(src), "-c:v", "libx264", "-profile:v", "baseline", "-preset", a.x264_preset,
        "-qp", str(qp), "-x264-params", f"keyint={keyint}:min-keyint={keyint}:scenecut=0", str(out)])
    dec = d / "x264dec.yuv"
    sh(["ffmpeg", "-v", "error", "-y", "-i", str(out), "-f", "rawvideo", "-pix_fmt", "yuv420p", str(dec)])
    r = {"encoder": f"x264-baseline-keyint{keyint}", "qp": qp, "bytes": out.stat().st_size}
    n = src.stat().st_size // (w * h * 3 // 2)
    r["mbps"] = r["bytes"] * 8 / n * a.fps / 1e6
    r.update(ffmpeg_metrics(src, dec, w, h))
    dec.unlink()
    if not a.keep:
        out.unlink()
    return r


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("source", help="video file, or lavfi:<filtergraph>")
    ap.add_argument("--name", help="run name (default: from source)")
    ap.add_argument("--size", default="1920x1080")
    ap.add_argument("--frames", type=int, default=4)
    ap.add_argument("--start", type=int, default=0, help="first source frame")
    ap.add_argument("--step", type=int, default=1, help="take every Nth source frame (2: 60 -> 30 fps)")
    ap.add_argument("--fps", type=float, default=30.0, help="for bitrate figures")
    ap.add_argument("--qp", default="16,20,24,28", help="comma-separated QPs (< 30: chroma QP map not done)")
    ap.add_argument("--sim", choices=["vl", "ghdl"], default="vl")
    ap.add_argument("--jobs", type=int, default=os.cpu_count() or 1)
    ap.add_argument("--full-range", action="store_true", help="signal full range in the VUI")
    ap.add_argument("--x264", action="store_true", help="also measure x264 baseline curves")
    ap.add_argument("--x264-qp", default="12,16,20,24,28,32")
    ap.add_argument("--x264-preset", default="medium")
    ap.add_argument("--keep", action="store_true", help="keep decoded/recon YUVs")
    ap.add_argument("--outdir", default=str(ROOT / "build/h264/runs"))
    a = ap.parse_args()
    w, h = map(int, a.size.split("x"))
    pw, ph = (w + 15) // 16 * 16, (h + 15) // 16 * 16
    name = a.name or re.sub(r"[^A-Za-z0-9]+", "_", Path(a.source.split("=")[0]).stem)
    d = Path(a.outdir) / name
    d.mkdir(parents=True, exist_ok=True)
    src = d / "src.yuv"
    read_source(a.source, w, h, a.frames, a.start, a.step, src)
    pad = d / "src_pad.yuv"
    pad_yuv(src, pad, w, h, pw, ph)
    results = {"source": a.source, "size": a.size, "frames": a.frames, "sim": a.sim, "hardh264": [], "x264": []}
    for qp in map(int, a.qp.split(",")):
        r = run_hardh264(a, d, src, pad, w, h, pw, ph, qp)
        results["hardh264"].append(r)
        if "hung" in r:
            print(f"hardh264 qp={qp:2d}  HUNG: {r['hung']}", flush=True)
        else:
            print(f"hardh264 qp={qp:2d}  {r['mbps']:7.1f} Mb/s  {r['bits_per_mb']:6.0f} b/MB  "
                  f"PSNR-Y {r.get('psnr_y', 0):5.2f}  avg {r.get('psnr_avg', 0):5.2f}  SSIM {r.get('ssim_all', 0):.4f}  "
                  f"CLK2/MB {r['clk2_per_mb_mean']:5.0f} (max {r['clk2_per_mb_max']:5.0f})  "
                  f"-> {r['clk2_mhz_for_1080p30']:5.0f} MHz@1080p30  "
                  f"conformant={r['decode_ok'] and r['recon_match'] and not r['decode_warnings']}", flush=True)
    pad.unlink()
    if a.x264:
        for keyint in (1, 10):
            for qp in map(int, a.x264_qp.split(",")):
                r = run_x264(a, d, src, w, h, keyint, qp)
                results["x264"].append(r)
                print(f"{r['encoder']:24s} qp={qp:2d}  {r['mbps']:7.1f} Mb/s  PSNR-Y {r.get('psnr_y', 0):5.2f}  "
                      f"avg {r.get('psnr_avg', 0):5.2f}  SSIM {r.get('ssim_all', 0):.4f}", flush=True)
    if not a.keep:
        src.unlink()
    (d / "results.json").write_text(json.dumps(results, indent=1))
    print(f"results: {d / 'results.json'}")


if __name__ == "__main__":
    main()
