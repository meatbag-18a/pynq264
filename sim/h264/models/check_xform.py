#!/usr/bin/env python3
"""Cross-check of the S2 transform-loop model (xform.py) against ffmpeg and
against the independent decoder-side model recon.py (Phase 6b R2).

xform.py encodes 1-MB pictures (I4x4 with DC prediction inside the MB,
I16x16 DC, P_L0_16x16 with MV 0 on the previous picture) from random and
extreme source content at every QP 0..51; bitstream.py (R1) writes the
levels as a stream; ffmpeg decodes it. Every picture must decode without
errors and the decoded samples must equal both xform.py's reconstruction
and recon.py's. That checks the model's decode path (8.5.10-8.5.12, QPc,
the luma/chroma DC block mapping, the coefficient layout) against a real
decoder, and the encoder side produces codable levels (clamp).

    sim/h264/models/check_xform.py [--seed N] [--per-qp K] [-v]
"""
import argparse
import random
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import bitstream as bs  # noqa: E402
from bitstream import MB, FrameParams, I4, I16, P16, ZIGZAG  # noqa: E402
import recon  # noqa: E402
import xform as xf  # noqa: E402


def scan(raster):
    return [raster[ZIGZAG[i]] for i in range(16)]


def content(r, kind, n=16):
    """n samples of source content of a given kind."""
    if kind == "noise":
        return [r.randint(0, 255) for _ in range(n)]
    if kind == "extreme":
        return [r.choice((0, 255)) for _ in range(n)]
    if kind == "flat":
        v = r.randint(0, 255)
        return [v] * n
    if kind == "small":
        v = r.randint(8, 247)
        return [v + r.randint(-6, 6) for _ in range(n)]
    raise ValueError(kind)


KINDS = ("noise", "extreme", "flat", "small")


def mb_source(r):
    """16x16 luma + 2 x 8x8 chroma, a content kind per 4x4 block."""
    y = [[0] * 16 for _ in range(16)]
    for by in range(4):
        for bx in range(4):
            c = content(r, r.choice(KINDS))
            for i in range(16):
                y[4 * by + i // 4][4 * bx + i % 4] = c[i]
    ch = []
    for _ in range(2):
        p = [[0] * 8 for _ in range(8)]
        for by in range(2):
            for bx in range(2):
                c = content(r, r.choice(KINDS))
                for i in range(16):
                    p[4 * by + i // 4][4 * bx + i % 4] = c[i]
        ch.append(p)
    return y, ch


def luma_blk(plane, b):
    bx, by = xf.blk_xy(b)
    return [plane[4 * by + i // 4][4 * bx + i % 4] for i in range(16)]


def chroma_blk(plane, k):
    bx, by = k & 1, k >> 1
    return [plane[4 * by + i // 4][4 * bx + i % 4] for i in range(16)]


def encode_picture(r, kind, qp, ref):
    """One MB picture. Returns (MB record, recon.Frame of xform's recon)."""
    y, ch = mb_source(r)
    fr = recon.Frame(1, 1)
    inter = kind == P16
    mb = MB(kind)
    if kind == I4:
        # DC prediction from the MB's own reconstruction (8.3.1.2.3)
        for b in range(16):
            bx, by = xf.blk_xy(b)
            top = [fr.y[4 * bx + i, 4 * by - 1] for i in range(4)] if by else None
            left = [fr.y[4 * bx - 1, 4 * by + j] for j in range(4)] if bx else None
            pred = [recon._dc_pred(top, left)] * 16
            o = xf.encode_mb({b: (luma_blk(y, b), pred)}, qp, False, False)[b]
            mb.luma[b] = scan(o["levels"])
            for i in range(16):
                fr.y[4 * bx + i % 4, 4 * by + i // 4] = o["recon"][i]
        mb.i4modes = [2] * 16
        cpred = [[128] * 16] * 4, [[128] * 16] * 4
        lum = {}
    else:
        if kind == I16:
            lpred = {b: [128] * 16 for b in range(16)}
            cpred = [[128] * 16] * 4, [[128] * 16] * 4
            mb.i16mode = 2
        else:
            lpred = {b: [ref.y[4 * xf.blk_xy(b)[0] + i % 4, 4 * xf.blk_xy(b)[1] + i // 4]
                         for i in range(16)] for b in range(16)}
            cpred = tuple([[pl[4 * (k & 1) + i % 4, 4 * (k >> 1) + i // 4] for i in range(16)]
                           for k in range(4)] for pl in (ref.u, ref.v))
        lum = {b: (luma_blk(y, b), lpred[b]) for b in range(16)}
    blocks = dict(lum)
    for c in range(2):
        for k in range(4):
            blocks[16 + 4 * c + k] = (chroma_blk(ch[c], k), cpred[c][k])
    out = xf.encode_mb(blocks, qp, kind == I16, inter)
    if kind == I16:
        mb.dc = scan(out[xf.LUMA_DC_BLK]["levels"])
    for b in lum:
        mb.luma[b] = scan(out[b]["levels"])
        bx, by = xf.blk_xy(b)
        for i in range(16):
            fr.y[4 * bx + i % 4, 4 * by + i // 4] = out[b]["recon"][i]
    for c, pl in enumerate((fr.u, fr.v)):
        mb.cdc[c] = list(out[xf.CB_DC_BLK + c]["levels"])
        for k in range(4):
            o = out[16 + 4 * c + k]
            mb.cac[c][k] = scan(o["levels"])
            for i in range(16):
                pl[4 * (k & 1) + i % 4, 4 * (k >> 1) + i // 4] = o["recon"][i]
    return mb, fr


def run(seed, per_qp, verbose):
    r = random.Random(seed)
    seq = []
    for qp in range(52):
        for _ in range(per_qp):
            seq += [(I4, qp), (I16, qp), (P16, qp)]
    data = bytearray(bs.headers(FrameParams(1, 1)))
    mine, theirs = [], []
    ref = None
    frame_num, idr_id = 0, 0
    for kind, qp in seq:
        idr = kind != P16
        if idr:
            frame_num = 0
        fp = FrameParams(1, 1, slice_type="P" if kind == P16 else "I", idr=idr,
                         frame_num=frame_num, idr_pic_id=idr_id, qp=qp)
        if idr:
            idr_id = (idr_id + 1) & 0xFFFF
        mb, fr = encode_picture(r, kind, qp, ref)
        mbinfo = []
        data += bs.slice_nal(fp, [mb], mbinfo=mbinfo)
        theirs.append(recon.recon_picture(fp, [mb], ref, mbinfo).yuv())
        mine.append(fr.yuv())
        ref = fr
        frame_num = (frame_num + 1) & 15
    d = Path(tempfile.mkdtemp(prefix="r2_", dir="/tmp/claude-1000"))
    path = d / "xform.264"
    path.write_bytes(bytes(data))
    p = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-xerror", "-err_detect", "explode",
                        "-i", str(path), "-f", "rawvideo", "-"], capture_output=True)
    path.unlink()
    d.rmdir()
    bad = []
    if p.returncode or p.stderr.strip():
        bad.append(f"ffmpeg rc={p.returncode}: {p.stderr.decode(errors='replace')[:300]}")
    out = p.stdout
    if len(out) != 384 * len(seq):
        bad.append(f"decoded {len(out) // 384} pictures, want {len(seq)}")
    for i, (kind, qp) in enumerate(seq):
        got = out[384 * i:384 * (i + 1)]
        if mine[i] != theirs[i]:
            bad.append(f"picture {i} ({kind} QP {qp}): xform recon != recon.py")
        if len(got) == 384 and got != mine[i]:
            n = sum(1 for a, b in zip(got, mine[i]) if a != b)
            bad.append(f"picture {i} ({kind} QP {qp}): {n} samples differ from ffmpeg")
    print(f"check_xform: {len(seq)} pictures (I4/I16/P x QP 0-51 x {per_qp}), {len(data)} bytes, "
          f"seed {seed}: {'FAIL' if bad else 'ok'}")
    print(f"  decode-path maxima: {xf.STATS.max}, blocks over 16 bit: {xf.STATS.over16}")
    for m in bad[:20]:
        print("  " + m)
    return 1 if bad else 0


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--per-qp", type=int, default=4)
    ap.add_argument("-v", action="store_true")
    a = ap.parse_args()
    return run(a.seed, a.per_qp, a.v)


if __name__ == "__main__":
    sys.exit(main())
