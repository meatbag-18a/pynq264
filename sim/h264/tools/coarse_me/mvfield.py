#!/usr/bin/env python3
"""Full-search motion field of source frames (numpy; no encoder model).

For frame pairs (i-1, i) of a 1080p clip: per 16x16 MB the SAD of every even
integer MV in +-32 x +-16 (reference block inside the picture), source
against source. Prints what a coarse search could find at best:
  * the most frequent best MVs (is there a dominant / global MV?),
  * the share of MBs whose best MV is farther than +-2 from zero,
  * SAD totals: zero MV, best within +-2 of zero, full search, and the
    dominant MV with a +-2 refinement.

    sim/h264/tools/coarse_me/mvfield.py crowd_run [--pairs 1,5,9]
"""
import argparse
import sys
from collections import Counter
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[4]
SRC = ROOT / "build/h264/coarse/src"
W, H = 1920, 1080
MBW, MBH = 120, 67                  # whole MBs only (row 67 is half a row)
RX, RY = 32, 16


def luma(clip, i):
    fs = W * H * 3 // 2
    with open(SRC / f"{clip}.yuv", "rb") as f:
        f.seek(i * fs)
        return np.frombuffer(f.read(W * H), np.uint8).reshape(H, W).astype(np.int16)


def sad_field(cur, ref, dx, dy):
    """SAD per MB of cur(x, y) vs ref(x + dx, y + dy); invalid (outside) = big."""
    hh, ww = 16 * MBH, 16 * MBW
    out = np.full((MBH, MBW), 1 << 30, np.int64)
    x0, x1 = max(0, -dx), min(ww, ww - dx)
    y0, y1 = max(0, -dy), min(hh, hh - dy)
    c0, c1 = (x0 + 15) // 16, x1 // 16
    r0, r1 = (y0 + 15) // 16, y1 // 16
    a = cur[16 * r0:16 * r1, 16 * c0:16 * c1]
    b = ref[16 * r0 + dy:16 * r1 + dy, 16 * c0 + dx:16 * c1 + dx]
    d = np.abs(a - b).astype(np.int64)
    out[r0:r1, c0:c1] = d.reshape(r1 - r0, 16, c1 - c0, 16).sum(axis=(1, 3))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("clip")
    ap.add_argument("--pairs", default="1,5,9")
    a = ap.parse_args()
    mvs = [(dx, dy) for dy in range(-RY, RY + 1, 2) for dx in range(-RX, RX + 1, 2)]
    for i in [int(v) for v in a.pairs.split(",")]:
        cur, ref = luma(a.clip, i), luma(a.clip, i - 1)
        sads = np.stack([sad_field(cur, ref, dx, dy) for dx, dy in mvs])
        best = sads.argmin(axis=0)
        bs = sads.min(axis=0)
        zero = sads[mvs.index((0, 0))]
        near = np.stack([sads[mvs.index((dx, dy))] for dx in (-2, 0, 2) for dy in (-2, 0, 2)]).min(axis=0)
        cnt = Counter(mvs[k] for k in best.flatten())
        dom = cnt.most_common(1)[0][0]
        domr = np.stack([sads[mvs.index((dom[0] + dx, dom[1] + dy))] for dx in (-2, 0, 2) for dy in (-2, 0, 2)
                         if (dom[0] + dx, dom[1] + dy) in mvs]).min(axis=0)
        far = np.array([max(abs(mvs[k][0]), abs(mvs[k][1])) > 2 for k in best.flatten()]).reshape(best.shape)
        gain = far & (bs * 10 < near * 8)          # far MV at least 20 % better than the near search
        n = MBW * MBH
        print(f"{a.clip} frame {i}: top MVs " + " ".join(f"{m}:{100 * c / n:.0f}%" for m, c in cnt.most_common(5)))
        print(f"   best MV beyond +-2: {100 * far.sum() / n:.1f} % of MBs; and >= 20 % lower SAD: "
              f"{100 * gain.sum() / n:.1f} %")
        print(f"   mean SAD/MB: zero {zero.mean():.0f}  +-2 {near.mean():.0f}  full {bs.mean():.0f}  "
              f"min(+-2, dominant +-2) {np.minimum(near, domr).mean():.0f}")


if __name__ == "__main__":
    main()
