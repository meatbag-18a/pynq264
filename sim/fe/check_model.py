#!/usr/bin/env python3
"""Checks of the reference model (sim/fe/models/fe_model.py) against independent references.

    sim/fe/check_model.py

1. Colour matrix against float64 arithmetic written out from the standards' equations
   (not through gen_csc.py's matrix composition): all 12 coefficient sets, on random
   pixels, on the 8-bit grey ramp and on the cube corners. Reports the largest difference
   from the rounded real value; passes if it is <= 1 LSB and the share of differing samples
   is small.
2. RGB full -> YCbCr BT.709 4:4:4 against ffmpeg/swscale (full and limited output),
   tolerance 1 LSB (swscale uses 15-bit coefficients).
3. 4:2:0, padding and tiling against a plain per-pixel loop.
"""
import subprocess
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent / "models"))
import fe_model as M  # noqa: E402

KR = {709: 0.2126, 601: 0.299}
KB = {709: 0.0722, 601: 0.114}


def ref_float(code, in_type, out_full):
    """code: (n, 3) float 8-bit code units (in0, in1, in2) -> (n, 3) real (Y, Cb, Cr)."""
    a, b, c = code[:, 0], code[:, 1], code[:, 2]
    if in_type == 0:
        r, g, bl = a / 255, b / 255, c / 255
    elif in_type == 1:
        r, g, bl = (a - 16) / 219, (b - 16) / 219, (c - 16) / 219
    else:
        std = 709 if in_type in (2, 3) else 601
        kr, kb = KR[std], KB[std]
        kg = 1 - kr - kb
        if in_type in (2, 4):
            y, pb, pr = (b - 16) / 219, (c - 128) / 224, (a - 128) / 224
        else:
            y, pb, pr = b / 255, (c - 128) / 255, (a - 128) / 255
        r = y + 2 * (1 - kr) * pr
        bl = y + 2 * (1 - kb) * pb
        g = (y - kr * r - kb * bl) / kg
    y = 0.2126 * r + 0.7152 * g + 0.0722 * bl
    pb = (bl - y) / 1.8556
    pr = (r - y) / 1.5748
    if out_full:
        return np.stack([255 * y, 128 + 255 * pb, 128 + 255 * pr], axis=1)
    return np.stack([16 + 219 * y, 128 + 224 * pb, 128 + 224 * pr], axis=1)


def check_matrix():
    rng = np.random.default_rng(1)
    worst = 0
    for sel in range(12):
        code = np.concatenate([
            rng.integers(0, 256, (200000, 3)),
            np.repeat(np.arange(256)[:, None], 3, axis=1),
            np.array([[x, y, z] for x in (0, 16, 235, 240, 255) for y in (0, 16, 235, 255)
                      for z in (0, 16, 235, 240, 255)])]).astype(np.int64)
        got = M.csc((code << 4)[None], sel)[0].astype(np.int64)
        real = ref_float(code.astype(np.float64), sel >> 1, sel & 1)
        want = np.clip(np.floor(real + 0.5), 0, 255).astype(np.int64)
        d = np.abs(got - want)
        # a difference may only occur where the real value is within 0.01 of a rounding tie
        tie = np.abs((real + 0.5) - np.round(real + 0.5)) < 0.01
        bad = (d > 0) & ~tie
        print(f"sel {sel:2d} ({M.gen_csc.IN_TYPES[sel >> 1]:18s} -> {'full' if sel & 1 else 'limited'}): "
              f"max diff {d.max()}, differing {int((d > 0).sum())} of {d.size}, "
              f"not near a tie {int(bad.sum())}")
        assert d.max() <= 1 and not bad.any()
        worst = max(worst, int(d.max()))
        if sel >> 1 in (0, 1):                 # grey in -> neutral chroma exactly
            lo, hi = (0, 255) if sel >> 1 == 0 else (16, 235)
            g = np.arange(lo, hi + 1)
            out = M.csc((np.repeat(g[:, None], 3, axis=1) << 4)[None], sel)[0]
            assert (out[:, 1:] == 128).all()
            assert out[0, 0] == (0 if sel & 1 else 16) and out[-1, 0] == (255 if sel & 1 else 235)
        if sel in (4, 7):                      # identity
            assert (got == code[:, [1, 2, 0]]).all()
    # 12-bit 4:2:2 inputs: identity rounds to nearest
    v = np.arange(4096)
    out = M.csc(np.repeat(v[:, None], 3, axis=1)[None], 7)[0]
    assert (out[:, 0] == np.minimum((v + 8) >> 4, 255)).all()
    return worst


def check_ffmpeg(tmp):
    rng = np.random.default_rng(2)
    w, h = 256, 64
    rgb = rng.integers(0, 256, (h, w, 3), dtype=np.uint8)
    rgb[:8] = np.arange(256, dtype=np.uint8)[None, :, None]        # grey ramp rows
    (tmp / "in.rgb").write_bytes(rgb.tobytes())
    raw = (rgb[..., 0].astype(np.uint32) << 16) | (rgb[..., 1].astype(np.uint32) << 8) | rgb[..., 2]
    for full in (1, 0):
        rng_s = "full" if full else "limited"
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{w}x{h}",
                        "-i", str(tmp / "in.rgb"), "-vf",
                        f"scale=in_range=full:out_range={rng_s}:out_color_matrix=bt709:flags=accurate_rnd+full_chroma_int",
                        "-pix_fmt", "yuv444p", "-f", "rawvideo", str(tmp / "out.yuv")], check=True)
        ff = np.frombuffer((tmp / "out.yuv").read_bytes(), dtype=np.uint8).reshape(3, h, w).astype(np.int64)
        got = M.csc(M.unpack(raw, False), 0 * 2 + full).astype(np.int64)
        d = np.abs(got.transpose(2, 0, 1) - ff)
        print(f"ffmpeg RGB full -> YCbCr 709 {rng_s}: max diff {d.max()}, "
              f"differing {int((d > 0).sum())} of {d.size} (Y {int((d[0] > 0).sum())}, "
              f"Cb {int((d[1] > 0).sum())}, Cr {int((d[2] > 0).sum())})")
        assert d.max() <= 1


def check_tiling():
    rng = np.random.default_rng(3)
    for (w, h) in ((16, 16), (40, 24), (37, 19), (64, 50), (48, 20), (5, 1)):
        ycc = rng.integers(0, 256, (h, w, 3), dtype=np.uint8)
        y, cb, cr = M.to420(ycc)
        buf = M.tile(y, cb, cr)
        pw, ph = (w + 15) // 16 * 16, (h + 15) // 16 * 16
        assert len(buf) == pw * ph // 256 * 384
        px = lambda yy, xx, c: int(ycc[min(yy, h - 1), min(xx, w - 1), c])   # noqa: E731
        for yy in range(ph):
            for xx in range(pw):
                mb = (yy // 16) * (pw // 16) + xx // 16
                assert buf[mb * 384 + (yy % 16) * 16 + xx % 16] == px(yy, xx, 0)
        for cy in range(ph // 2):
            src = min(cy, (h + 1) // 2 - 1)            # padding rows repeat the last chroma row
            for cx in range(pw // 2):
                mb = (cy // 8) * (pw // 16) + cx // 8
                for c in (1, 2):
                    s = sum(px(2 * src + i, 2 * cx + j, c) for i in (0, 1) for j in (0, 1))
                    assert buf[mb * 384 + 256 + 64 * (c - 1) + (cy % 8) * 8 + cx % 8] == (s + 2) >> 2
        y2, cb2, cr2 = M.untile(buf, pw // 16, ph // 16)
        assert (y2 == y).all() and (cb2 == cb).all() and (cr2 == cr).all()
    print("4:2:0 / padding / tiling against the per-pixel loop: ok")


def check_422():
    # constant chroma stays constant; a linear chroma ramp is interpolated exactly
    w = 16
    y = np.arange(w) * 200 + 100
    cb = 1000 + 64 * np.arange(w // 2)
    cr = 3000 - 32 * np.arange(w // 2)
    c = np.empty(w, dtype=np.int64)
    c[0::2], c[1::2] = cb, cr
    raw = ((c >> 4) << 16) | ((y >> 4) << 8) | ((c & 15) << 4) | (y & 15)
    out = M.unpack(raw[None], True)[0]
    assert (out[:, 1] == y).all()
    assert (out[0::2, 2] == cb).all() and (out[0::2, 0] == cr).all()
    assert (out[1:-1:2, 2] == cb[:-1] + 32).all() and out[-1, 2] == cb[-1]
    assert (out[1:-1:2, 0] == cr[:-1] - 16).all() and out[-1, 0] == cr[-1]
    print("4:2:2 unpack and chroma interpolation: ok")


if __name__ == "__main__":
    tmp = Path(__file__).resolve().parents[2] / "build/fe/check_model"
    tmp.mkdir(parents=True, exist_ok=True)
    check_matrix()
    check_ffmpeg(tmp)
    check_tiling()
    check_422()
    print("model checks passed")
