#!/usr/bin/env python3
"""Colour test pattern for the mode A board test, and its check (stdlib + ffmpeg).

  pattern.py gen OUT.png           1920x1080 RGB (full range 0-255): top row 8 colour bars at 100 %
                                   (white yellow cyan green magenta red blue black), middle a grey
                                   ramp 0..255 in 16 patches, bottom near-black 0..28 and near-white
                                   228..255 steps (shows crushed or lifted levels)
  pattern.py check REC [--at S]    decode one frame of the recording (H.264, full range BT.709 by its
                                   VUI) and compare every patch's Y/Cb/Cr with what the front end
                                   should produce from that RGB, and with what the common errors
                                   would produce: the source sending limited RGB (16-235) taken as
                                   full, full RGB taken as limited (expanded), or the BT.601 matrix.
                                   Prints a table and the best-matching explanation.
The patches are big (>= 120 x 180 px) and sampled in their middle 50 %, so 4:2:0 chroma, scaling
and edge ringing don't matter.
"""
import subprocess
import sys

W, H = 1920, 1080
BARS = [("white", (255, 255, 255)), ("yellow", (255, 255, 0)), ("cyan", (0, 255, 255)),
        ("green", (0, 255, 0)), ("magenta", (255, 0, 255)), ("red", (255, 0, 0)),
        ("blue", (0, 0, 255)), ("black", (0, 0, 0))]


def patches():
    """(name, rgb, x0, y0, x1, y1)"""
    p = []
    bw = W // 8
    for i, (n, c) in enumerate(BARS):
        p.append((n, c, i * bw, 0, (i + 1) * bw, 360))
    gw = W // 16
    for i in range(16):
        v = min(255, i * 17)
        p.append((f"grey{v}", (v, v, v), i * gw, 360, (i + 1) * gw, 720))
    lo = [0, 4, 8, 12, 16, 20, 24, 28]
    hi = [228, 232, 236, 240, 244, 248, 252, 255]
    sw = W // 16
    for i, v in enumerate(lo + hi):
        p.append((f"lvl{v}", (v, v, v), i * sw, 720, (i + 1) * sw, 1080))
    return p


def gen(out):
    img = bytearray(W * H * 3)
    for _, (r, g, b), x0, y0, x1, y1 in patches():
        row = bytes((r, g, b)) * (x1 - x0)
        for y in range(y0, y1):
            img[(y * W + x0) * 3:(y * W + x1) * 3] = row
    ppm = b"P6\n%d %d\n255\n" % (W, H) + bytes(img)
    subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "image2pipe", "-c:v", "ppm",
                    "-i", "-", out], input=ppm, check=True)


def ycc(rgb, matrix=709, in_limited=False, expand=False):
    """Full-range Y'CbCr (0..255) the front end makes from 8-bit RGB codes. in_limited: the codes are
    16..235 RGB, read correctly; expand: full RGB wrongly read as limited (stretched, clamped)."""
    kr, kb = (0.2126, 0.0722) if matrix == 709 else (0.299, 0.114)
    if expand:
        rgb = [max(0, min(255, (c - 16) * 255 / 219)) for c in rgb]
    elif in_limited:
        rgb = [(c - 16) * 255 / 219 for c in rgb]
    r, g, b = (c / 255 for c in rgb)
    y = kr * r + (1 - kr - kb) * g + kb * b
    cb = (b - y) / (2 * (1 - kb))
    cr = (r - y) / (2 * (1 - kr))
    cl = lambda v: max(0, min(255, round(v)))
    return cl(255 * y), cl(128 + 255 * cb), cl(128 + 255 * cr)


def frame(rec, at):
    r = subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-ss", str(at), "-i", rec,
                        "-map", "0:v", "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "yuv444p", "-"],
                       capture_output=True, check=True)
    b = r.stdout
    if len(b) < 3 * W * H:
        sys.exit("could not decode a 1920x1080 frame at %s s" % at)
    return b[:W * H], b[W * H:2 * W * H], b[2 * W * H:3 * W * H]


def check(rec, at):
    Y, U, V = frame(rec, at)
    models = {"correct (full RGB, BT.709)": {}, "limited RGB taken as full": {},
              "full RGB taken as limited": {}, "BT.601 matrix": {}}
    err = {k: 0.0 for k in models}
    print(f"{'patch':10s} {'RGB':>15s}  {'got Y Cb Cr':>13s}  {'want':>13s}")
    for n, rgb, x0, y0, x1, y1 in patches():
        xs = range(x0 + (x1 - x0) // 4, x1 - (x1 - x0) // 4, 4)
        ys = range(y0 + (y1 - y0) // 4, y1 - (y1 - y0) // 4, 4)
        pts = [yy * W + xx for yy in ys for xx in xs]
        got = tuple(round(sum(P[i] for i in pts) / len(pts)) for P in (Y, U, V))
        want = {"correct (full RGB, BT.709)": ycc(rgb),
                # the source sends limited RGB codes (16 + 219 c) and fe_csc reads them as full
                "limited RGB taken as full": ycc([16 + c * 219 / 255 for c in rgb]),
                "full RGB taken as limited": ycc(rgb, expand=True),
                "BT.601 matrix": ycc(rgb, matrix=601)}
        for k, w in want.items():
            err[k] += sum((a - b) ** 2 for a, b in zip(got, w))
        w = want["correct (full RGB, BT.709)"]
        print(f"{n:10s} {str(rgb):>15s}  {'%3d %3d %3d' % got:>13s}  {'%3d %3d %3d' % w:>13s}")
    print()
    for k, e in sorted(err.items(), key=lambda kv: kv[1]):
        print(f"  rms error vs '{k}': {(e / (3 * len(patches()))) ** 0.5:6.1f} codes")
    best = min(err, key=err.get)
    rms = (err[best] / (3 * len(patches()))) ** 0.5
    if rms > 15:
        print(f"pattern not visible in the recording (best rms {rms:.1f} codes): was it shown on the display "
              f"that feeds the board? (run.sh --screen N)")
        sys.exit(2)
    print(f"best match: {best}")


if __name__ == "__main__":
    if len(sys.argv) >= 3 and sys.argv[1] == "gen":
        gen(sys.argv[2])
    elif len(sys.argv) >= 3 and sys.argv[1] == "check":
        at = float(sys.argv[sys.argv.index("--at") + 1]) if "--at" in sys.argv else 5.0
        check(sys.argv[2], at)
    else:
        sys.exit(__doc__)
