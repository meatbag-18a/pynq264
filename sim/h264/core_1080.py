#!/usr/bin/env python3
"""1080p single-frame runs of the new intra core (Phase 6b R4) against the
old core's baseline runs (build/h264/runs/*_6b, frame 0).

Per source (sim/hardh264/regress.py SOURCES) and QP: frame 0 of the source
at 1920x1080 (padded to 1088), one IDR frame through the Verilator model
(sim/h264/verilator/tb_core.cpp), then
  * conformance: SPS/PPS (h264hdr.py --num-ref-frames 1 --deblocking-off) +
    the core's NAL, `ffmpeg -v error -xerror` silent, decode == rec.yuv
    (cropped to 1080) byte for byte;
  * bits/MB, cycles/MB (FRAME cycles= / 8160), STAT max_mb_cycles;
  * PSNR-Y / SSIM-Y against the source;
  * the old core: frame 0 of build/h264/runs/<run>_6b/hh_qp<QP>/stream.264
    (one slice NAL per frame after SPS/PPS): bits/MB, PSNR-Y (normal decode,
    the old stream's deblocking on).
One case at a time (memory). Results append to --out as JSON lines.

    source pynq/env.sh
    sim/h264/core_1080.py --tb build/h264/vl_core/tb_core --clips crowd_run --qp 28
"""
import argparse
import json
import os
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
sys.path.insert(0, str(ROOT / "sim/hardh264"))
from regress import SOURCES  # noqa: E402
from run import read_source, pad_yuv, crop_yuv, split_annexb, ffmpeg_metrics  # noqa: E402

OLD = {"crowd_run": "film_crowd_run", "old_town": "film_old_town", "minecraft": "game_minecraft",
       "csgo": "game_csgo", "fractal": "syn_fractal", "graphics": "syn_graphics", "noisy": "syn_noisy",
       "vhs_old_town": "vhs_old_town"}
W, H, PH = 1920, 1080, 1088
NMB = 120 * 68


def kv(line):
    return dict(x.split("=", 1) for x in line.split()[1:])


def run(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, **kw)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tb", default=str(ROOT / "build/h264/vl_core/tb_core"))
    ap.add_argument("--clips", default=",".join(s[0] for s in SOURCES))
    ap.add_argument("--qp", default="12,20,28")
    ap.add_argument("--work", default=str(ROOT / "build/h264/r4_1080"))
    ap.add_argument("--out", default=str(ROOT / "build/h264/r4_1080/results.jsonl"))
    a = ap.parse_args()
    work = Path(a.work)
    work.mkdir(parents=True, exist_ok=True)
    src_of = dict(SOURCES)
    hdr = work / "hdr.264"
    if not hdr.exists():
        hdr.write_bytes(run([sys.executable, "-I", str(ROOT / "sim/hardh264/h264hdr.py"), str(W), str(H),
                             "--num-ref-frames", "1", "--deblocking-off"], check=True).stdout)
    ok = True
    for clip in a.clips.split(","):
        src = work / f"{clip}_f0.yuv"
        pad = work / f"{clip}_f0_pad.yuv"
        if not pad.exists():
            read_source(src_of[clip], W, H, 1, 0, 1, src)
            pad_yuv(src, pad, W, H, W, PH)
        for qp in [int(q) for q in a.qp.split(",")]:
            out, rec = work / "out.264", work / "rec.yuv"
            t = time.time()
            p = run(["nice", "-n", "19", a.tb, str(W), str(PH), "1", str(qp), "0", str(pad), str(out), str(rec)],
                    text=True, env=dict(os.environ, TB_IDR_INTERVAL="1"))
            sim_s = time.time() - t
            r = dict(clip=clip, qp=qp, rc=p.returncode, sim_s=round(sim_s, 1))
            fl = [kv(ln) for ln in p.stdout.splitlines() if ln.startswith("FRAME")]
            st = [kv(ln) for ln in p.stdout.splitlines() if ln.startswith("STAT")]
            if p.returncode or not fl:
                r["error"] = (p.stdout + p.stderr)[-500:]
                ok = False
            else:
                r.update(bytes=int(fl[0]["bytes"]), cycles=int(fl[0]["cycles"]),
                         max_mb_cycles=int(st[0]["max_mb_cycles"]))
                r["bits_per_mb"] = round(8 * r["bytes"] / NMB, 1)
                r["cycles_per_mb"] = round(r["cycles"] / NMB, 1)
                stream = work / "full.264"
                stream.write_bytes(hdr.read_bytes() + out.read_bytes())
                dec = work / "dec.yuv"
                d = run(["ffmpeg", "-nostdin", "-v", "error", "-xerror", "-y", "-i", str(stream), "-f", "rawvideo",
                         "-pix_fmt", "yuv420p", str(dec)], text=True)
                recc = work / "rec_crop.yuv"
                crop_yuv(rec, recc, W, PH, W, H)
                r["ffmpeg_msgs"] = d.stderr.strip()[:300]
                r["recon_match"] = d.returncode == 0 and dec.exists() and dec.read_bytes() == recc.read_bytes()
                if r["ffmpeg_msgs"] or not r["recon_match"]:
                    ok = False
                m = ffmpeg_metrics(src, recc, W, H)
                r.update(psnr_y=m.get("psnr_y"), ssim_y=m.get("ssim_y"))
            # old core, frame 0
            old = ROOT / f"build/h264/runs/{OLD[clip]}_6b/hh_qp{qp}/stream.264"
            if old.exists():
                nals = split_annexb(old.read_bytes())
                r["old_bits_per_mb"] = round(8 * (len(nals[2]) + 4) / NMB, 1)
                od = work / "old_dec.yuv"
                run(["ffmpeg", "-nostdin", "-v", "error", "-y", "-i", str(old), "-frames:v", "1", "-f", "rawvideo",
                     "-pix_fmt", "yuv420p", str(od)], check=True)
                m = ffmpeg_metrics(src, od, W, H)
                r.update(old_psnr_y=m.get("psnr_y"), old_ssim_y=m.get("ssim_y"))
            print(json.dumps(r), flush=True)
            with open(a.out, "a") as f:
                f.write(json.dumps(r) + "\n")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
