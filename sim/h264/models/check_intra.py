#!/usr/bin/env python3
"""Cross-check of the intra prediction model (intra.py) against ffmpeg and
against the independent decoder-side model recon.py (Phase 6b R3).

Pictures of several sizes (1x1 to 11x9 MBs, i.e. up to 176x144) are coded
by intra.encode_frame with (a) the model's own mode decision (decide_mb)
and (b) random legal modes, so every I4x4 / I16 / chroma mode occurs at
the picture corners, edges and inside; bitstream.py writes the levels and
modes as a stream, ffmpeg decodes it (-xerror, no message allowed) and the
decoded picture must equal intra.py's reconstruction byte for byte, and so
must recon.py's decode of the same MB records. A wrong prediction rule
(availability, DC rounding, plane, chroma DC edge rules) shows up as a
mismatch.

    sim/h264/models/check_intra.py [--seed N] [--pics K]
"""
import argparse
import random
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import bitstream as bs  # noqa: E402
import intra  # noqa: E402
import recon  # noqa: E402

SIZES = [(1, 1), (2, 1), (1, 3), (2, 2), (4, 3), (11, 9)]


def where(mbx, mby, bx, by, n=4):
    """position class of a block: corner / top / left / inner (picture level)."""
    t = mby == 0 and by == 0
    l = mbx == 0 and bx == 0
    return "corner" if t and l else "top" if t else "left" if l else "inner"


def ffmpeg_decode(data):
    d = Path(tempfile.mkdtemp(prefix="r3_", dir="/tmp/claude-1000"))
    path = d / "intra.264"
    path.write_bytes(bytes(data))
    p = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-xerror", "-err_detect", "explode",
                        "-i", str(path), "-f", "rawvideo", "-pix_fmt", "yuv420p", "-"], capture_output=True)
    path.unlink()
    d.rmdir()
    return p


def run(seed, pics):
    r = random.Random(seed)
    cover = {}
    bad = []
    n_pics = n_mbs = 0
    stats = {}
    for mbw, mbh in SIZES:
        fp0 = bs.FrameParams(mbw, mbh)
        data = bytearray(bs.headers(fp0))
        mine = []
        k = pics if mbw * mbh < 50 else max(2, pics // 4)
        for i in range(k):
            qp = r.choice([r.randrange(52), r.randrange(10, 40)])
            chooser = "model" if i % 2 == 0 else "random"
            content = r.choice(("mixed", "mixed", "mixed", "noise", "flat", "noisy"))
            src = intra.synth_picture(r, mbw, mbh, content)
            outs, rec = intra.encode_frame(src, qp, chooser, rng=r, stats=stats if chooser == "model" else None)
            mbs = [intra.mb_record(mo) for mo in outs]
            fp = bs.FrameParams(mbw, mbh, idr=True, idr_pic_id=i & 0xFFFF, qp=qp)
            mbinfo = []
            data += bs.slice_nal(fp, mbs, mbinfo=mbinfo)
            ref = recon.recon_picture(fp, mbs, None, mbinfo)
            if ref.yuv() != rec.yuv():
                bad.append(f"{mbw}x{mbh} pic {i} QP {qp} ({chooser}): intra.py recon != recon.py")
            mine.append((rec.yuv(), f"{mbw}x{mbh} pic {i} QP {qp} ({chooser}, {content})"))
            for mo in outs:
                d = mo.dec
                if d.kind == intra.I4:
                    for b in range(16):
                        bx, by = intra.blk_xy(b)
                        key = ("I4", "VHD"[d.i4modes[b]], where(mo.mbx, mo.mby, bx, by), chooser)
                        cover[key] = cover.get(key, 0) + 1
                else:
                    key = ("I16", "VHDP"[d.i16mode], where(mo.mbx, mo.mby, 0, 0), chooser)
                    cover[key] = cover.get(key, 0) + 1
                key = ("C", "DHVP"[d.cmode], where(mo.mbx, mo.mby, 0, 0), chooser)
                cover[key] = cover.get(key, 0) + 1
            n_pics += 1
            n_mbs += mbw * mbh
        p = ffmpeg_decode(data)
        if p.returncode or p.stderr.strip():
            bad.append(f"{mbw}x{mbh}: ffmpeg rc={p.returncode}: {p.stderr.decode(errors='replace')[:300]}")
        size = 384 * mbw * mbh
        out = p.stdout
        if len(out) != size * len(mine):
            bad.append(f"{mbw}x{mbh}: decoded {len(out) // size} pictures, want {len(mine)}")
        for j, (want, name) in enumerate(mine):
            got = out[size * j:size * (j + 1)]
            if len(got) == size and got != want:
                n = sum(1 for a, b in zip(got, want) if a != b)
                bad.append(f"{name}: {n} samples differ from ffmpeg")
    # every mode at every position class (random chooser at least)
    missing = []
    for kind, modes in (("I4", "VHD"), ("I16", "VHDP"), ("C", "DHVP")):
        for m in modes:
            for w in ("corner", "top", "left", "inner"):
                legal = not (m in "VP" and w in ("corner", "top")) and not (m in "HP" and w in ("corner", "left"))
                if legal and not cover.get((kind, m, w, "random")):
                    missing.append(f"{kind} {m} {w}")
    if missing:
        bad.append("modes never exercised: " + ", ".join(missing))
    print(f"check_intra: {n_pics} pictures, {n_mbs} MBs, sizes {SIZES}, seed {seed}: {'FAIL' if bad else 'ok'}")
    print(f"  model decisions: {stats}")
    tot = {}
    for (kind, m, w, ch), c in cover.items():
        tot[(kind, m, ch)] = tot.get((kind, m, ch), 0) + c
    print("  mode counts (model / random):",
          ", ".join(f"{k}{m} {tot.get((k, m, 'model'), 0)}/{tot.get((k, m, 'random'), 0)}"
                    for k, ms in (("I4", "VHD"), ("I16", "VHDP"), ("C", "DHVP")) for m in ms))
    for m in bad[:20]:
        print("  " + m)
    return 1 if bad else 0


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--pics", type=int, default=16)
    a = ap.parse_args()
    return run(a.seed, a.pics)


if __name__ == "__main__":
    sys.exit(main())
