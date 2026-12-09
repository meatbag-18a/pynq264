#!/usr/bin/env python3
"""Markdown table from run.py results: hardh264 points next to x264 Baseline
PSNR-Y interpolated (in log bitrate) at the same bitrate.

  sim/hardh264/table.py build/h264/runs/film_crowd_run build/h264/runs/game_csgo ...
"""
import json
import math
import sys
from pathlib import Path


def interp(pts, r):
    pts = sorted(pts)
    for (r0, p0), (r1, p1) in zip(pts, pts[1:]):
        if r0 <= r <= r1:
            t = (math.log(r) - math.log(r0)) / (math.log(r1) - math.log(r0))
            return f"{p0 + t * (p1 - p0):.1f}"
    if not pts:
        return "—"
    return f"> {max(p for _, p in pts):.1f}" if r > max(q for q, _ in pts) else f"< {min(p for _, p in pts):.1f}"


def main():
    print("| Clip | QP | hardh264 Mb/s | bits/MB | PSNR-Y | SSIM | CLK2/MB (max) | conformant "
          "| x264 all-intra PSNR-Y @ same rate | x264 IDR-10 PSNR-Y @ same rate |")
    print("|---|---|---|---|---|---|---|---|---|---|")
    for d in sys.argv[1:]:
        r = json.loads((Path(d) / "results.json").read_text())
        name = Path(d).name
        k1 = [(x["mbps"], x["psnr_y"]) for x in r["x264"] if x["encoder"].endswith("keyint1")]
        k10 = [(x["mbps"], x["psnr_y"]) for x in r["x264"] if x["encoder"].endswith("keyint10")]
        for x in r["hardh264"]:
            if "hung" in x:
                print(f"| {name} | {x['qp']} | **hung** | | | | | | | |")
                continue
            ok = x["decode_ok"] and x["recon_match"] and not x["decode_warnings"]
            print(f"| {name} | {x['qp']} | {x['mbps']:.1f} | {x['bits_per_mb']:.0f} | {x['psnr_y']:.2f} | "
                  f"{x['ssim_all']:.4f} | {x['clk2_per_mb_max']:.0f} | {'yes' if ok else '**no**'} | "
                  f"{interp(k1, x['mbps'])} | {interp(k10, x['mbps'])} |")


if __name__ == "__main__":
    main()
