#!/usr/bin/env python3
"""Hand-built streams from the bitstream model, decoded by ffmpeg (Phase 6b R1).

Each case builds a short sequence of pictures from random MB records
(bitstream.py), writes SPS/PPS (h264hdr, --num-ref-frames 1
--deblocking-off) + slice NALs, and checks:
  * `ffmpeg -v error -xerror -err_detect explode` prints nothing and exits 0;
  * ffprobe sees the right number of frames with the right pict_type;
  * the decoded pixels equal recon.py's reconstruction, every frame
    (except cases marked parse-only: diagonal Intra4x4 modes).

    sim/h264/models/check_streams.py [--seed N] [--keep DIR] [-v]
"""
import argparse
import random
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import bitstream as bs  # noqa: E402
from bitstream import MB, FrameParams, I4, I16, P16, PSKIP, blk_xy  # noqa: E402
import recon  # noqa: E402


class Gen:
    """Random MB records for one picture, valid for the neighbour availability."""

    def __init__(self, rng, fp, ref_mvs=None, diag=False, big=False, p_mix=(0.3, 0.4, 0.3),
                 dense=0.5, qp_delta=False):
        self.r, self.fp, self.diag, self.big = rng, fp, diag, big
        self.p_mix, self.dense, self.qp_delta = p_mix, dense, qp_delta

    def _mag(self, limit):
        r = self.r.random()
        if r < 0.6:
            m = 1
        elif r < 0.85:
            m = self.r.randint(2, 4)
        elif r < 0.97 or not self.big:
            m = self.r.randint(5, 20)
        else:
            m = self.r.randint(20, 2000)      # Baseline escape: |level| <= 2063 at suffixLength 0
        return max(1, min(m, limit))

    def block(self, n, limit):
        """n coefficients in scan order; shapes chosen to hit CAVLC corners."""
        r = self.r.random()
        out = [0] * n
        if r < 1 - self.dense:
            return out
        shape = self.r.randrange(6)
        if shape == 0:                              # single trailing +-1
            out[self.r.randrange(n)] = self.r.choice((1, -1))
        elif shape == 1:                            # dense, mostly ones
            for i in range(n):
                if self.r.random() < 0.8:
                    out[i] = self.r.choice((1, -1)) * (1 if self.r.random() < 0.7 else self._mag(limit))
        elif shape == 2:                            # long zero runs, few coefficients
            for i in self.r.sample(range(n), self.r.randint(1, min(3, n))):
                out[i] = self.r.choice((1, -1)) * self._mag(limit)
        else:                                       # random density
            p = self.r.random()
            for i in range(n):
                if self.r.random() < p:
                    out[i] = self.r.choice((1, -1)) * self._mag(limit)
        # keep the block's dequantised sum inside the standard's 16-bit range
        # (8.5.12: streams exceeding it are not conformant): sum |c| <= limit
        while sum(abs(c) for c in out) > limit:
            i = max(range(n), key=lambda k: abs(out[k]))
            if abs(out[i]) > 1:
                out[i] = (abs(out[i]) // 2) * (1 if out[i] > 0 else -1)
            else:
                out[self.r.choice([k for k in range(n) if out[k]])] = 0
        return out

    def limits(self, qp):
        """Budgets of sum |level| per block: 4x4 luma, AC (shares the range
        with its DC), I16 DC, chroma DC (chroma QP <= luma QP)."""
        q6 = qp // 6
        return (max(1, 32000 // (25 << q6)), max(1, 16000 // (25 << q6)),
                max(1, 16000 * 4 // (18 << q6)), max(1, 16000 * 2 // (18 << q6)))

    def intra_modes(self, mbx, mby, mb):
        top, left = mby > 0, mbx > 0
        mb.i16mode = self.r.choice([2] + ([0] if top else []) + ([1] if left else [])
                                   + ([3] if top and left else []))
        mb.cmode = self.r.choice([0] + ([2] if top else []) + ([1] if left else [])
                                 + ([3] if top and left else []))
        modes = []
        for b in range(16):
            bx, by = blk_xy(b)
            t, l = by > 0 or top, bx > 0 or left
            ok = [2] + ([0] if t else []) + ([1] if l else [])
            if self.diag:
                # 3 DDL, 7 VL need top; 8 HU needs left; 4 DDR, 5 VR, 6 HD need all
                tl = (bx > 0 or left) and (by > 0 or top)
                ok += ([3, 7] if t else []) + ([8] if l else []) + ([4, 5, 6] if t and tl and l else [])
            modes.append(self.r.choice(ok))
        mb.i4modes = modes

    def mb(self, kind, mbx, mby, qp, pic=None):
        mb = MB(kind=kind)
        d = 0
        if self.qp_delta:
            d = self.r.choice((0, 0, 1, -1, 2, -3, 25, -26))
            if self.r.random() < 0.9 and not 0 <= qp + d <= 51:
                d = 0
        l4, ac, dc, cdc = self.limits((qp + d + 52) % 52)
        if kind in (I4, I16):
            self.intra_modes(mbx, mby, mb)
        if kind == I16:
            mb.dc = self.block(16, dc)
            if self.r.random() < 0.5:
                mb.luma = [[0] + self.block(15, ac) for _ in range(16)]
        else:
            # pick a CBP-luma pattern first so all 16 luma patterns occur
            pat = self.r.randrange(16)
            mb.luma = [self.block(16, l4) if pat >> (b >> 2) & 1 else [0] * 16 for b in range(16)]
        cpat = self.r.randrange(3)
        if cpat >= 1:
            mb.cdc = [self.block(4, cdc) for _ in range(2)]
        if cpat == 2:
            mb.cac = [[[0] + self.block(15, ac) for _ in range(4)] for _ in range(2)]
        if mb.cbp() or kind == I16:
            mb.qp_delta = d
        return mb

    def picture(self, mbinfo_pic):
        """Records for a whole picture; P pictures need the MV context, so the
        MBs are generated in order against a live Picture."""
        fp = self.fp
        pic = bs.Picture(fp.mbw, fp.mbh)
        mbs = []
        qp = fp.qp
        for addr in range(fp.mbw * fp.mbh):
            mbx, mby = addr % fp.mbw, addr // fp.mbw
            if fp.slice_type == "I":
                kind = self.r.choice((I4, I16))
            else:
                x = self.r.random()
                kind = PSKIP if x < self.p_mix[0] else P16 if x < self.p_mix[0] + self.p_mix[1] else \
                    self.r.choice((I4, I16))
            if kind == PSKIP:
                mb = MB(kind=P16, mv=pic.skip_mv(mbx, mby))
            else:
                mb = self.mb(kind, mbx, mby, qp)
                if kind == P16:
                    mvp = pic.mvp(mbx, mby)
                    if self.r.random() < 0.3:
                        mb.mv = mvp                 # mvd 0
                    else:
                        mb.mv = (4 * self.r.randint(-12, 12), 4 * self.r.randint(-8, 8))
                        if self.r.random() < 0.2:
                            mb.mv = (4 * self.r.randint(-40, 40), 4 * self.r.randint(-40, 40))
            # keep the decoder's QP prediction in step
            if mb.cbp() or mb.kind == I16:
                qp = (qp + mb.qp_delta + 52) % 52
            mbs.append(mb)
            # update the live context exactly as the writer will
            w = bs.BitWriter()
            if fp.slice_type == "P" and bs.is_skip(pic, mbx, mby, mb):
                pic.ctx[(mbx, mby)] = bs.Ctx(kind=PSKIP, mv=tuple(mb.mv), ref=0)
            else:
                pic.ctx[(mbx, mby)] = bs.write_mb(w, pic, fp, mbx, mby, mb, mb)
        return mbs


def ffmpeg_decode(path, n_frames, mbw, mbh):
    p = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-xerror", "-err_detect", "explode",
                        "-i", str(path), "-f", "rawvideo", "-"], capture_output=True)
    return p.returncode, p.stderr.decode(errors="replace"), p.stdout


def ffprobe_types(path):
    p = subprocess.run(["ffprobe", "-v", "error", "-show_frames", "-show_entries", "frame=pict_type,key_frame",
                        "-of", "csv=p=0", str(path)], capture_output=True, text=True)
    return [tuple(l.split(",")) for l in p.stdout.split()], p.stderr     # (key_frame, pict_type)


def run_case(name, seq, mbw, mbh, rng, keep, pixels=True, verbose=False, **genkw):
    """seq: list of (slice_type, idr, qp). Returns a result dict."""
    data = bytearray(bs.headers(FrameParams(mbw, mbh)))
    frames, ref = [], None
    frame_num, idr_id = 0, 0
    stats = {"MB": 0, I4: 0, I16: 0, P16: 0, PSKIP: 0, "cbp": set(), "i16t": set(), "blocks": 0,
             "trailing_skip": 0}
    for st, idr, qp in seq:
        if idr:
            frame_num = 0
        fp = FrameParams(mbw, mbh, slice_type=st, idr=idr, frame_num=frame_num, idr_pic_id=idr_id, qp=qp)
        if idr:
            idr_id = (idr_id + 1) & 0xFFFF
        mbs = Gen(rng, fp, **genkw).picture(None)
        mbinfo, blocks = [], []
        data += bs.slice_nal(fp, mbs, blocks=blocks, mbinfo=mbinfo)
        for mb, (k, _) in zip(mbs, mbinfo):
            stats["MB"] += 1
            stats[k] += 1
            if k != PSKIP:
                stats["cbp"].add((k, mb.cbp()))
            if k == I16:
                stats["i16t"].add(bs.i16_mb_type(mb, mb.cbp()))
        if mbinfo[-1][0] == PSKIP:
            stats["trailing_skip"] += 1
        stats["blocks"] += len(blocks)
        fr = recon.recon_picture(fp, mbs, ref, mbinfo) if pixels else None
        frames.append((st, fr))
        ref = fr
        frame_num = (frame_num + 1) & 15
    d = Path(keep) if keep else Path(tempfile.mkdtemp(prefix="r1_", dir="/tmp/claude-1000"))
    d.mkdir(parents=True, exist_ok=True)
    path = d / f"{name}.264"
    path.write_bytes(bytes(data))
    rc, err, out = ffmpeg_decode(path, len(seq), mbw, mbh)
    types, perr = ffprobe_types(path)
    fsize = mbw * mbh * 384
    ok = rc == 0 and not err.strip() and not perr.strip()
    msgs = []
    if not ok:
        msgs.append(f"ffmpeg rc={rc} stderr={err.strip()[:300]!r} ffprobe={perr.strip()[:200]!r}")
    want_types = [("1" if idr else "0", st) for st, idr, _ in seq]
    got_types = types
    if ([t for _, t in got_types] != [st for st, _, _ in seq] or len(out) != fsize * len(seq)
            or any(k != "1" for (k, _), (_, idr, _) in zip(got_types, seq) if idr)):
        ok = False
        msgs.append(f"frames: got {got_types} ({len(out) // fsize} decoded), want {want_types}")
    pix_bad = 0
    if pixels and len(out) == fsize * len(seq):
        for i, (_, fr) in enumerate(frames):
            want = fr.yuv()
            got = out[i * fsize:(i + 1) * fsize]
            if want != got:
                pix_bad += 1
                n = sum(1 for a, b in zip(want, got) if a != b)
                j = next(k for k in range(fsize) if want[k] != got[k])
                msgs.append(f"frame {i}: {n} samples differ, first at byte {j} "
                            f"(want {want[j]} got {got[j]})")
        ok = ok and pix_bad == 0
    if not keep:
        path.unlink()
        d.rmdir()
    return dict(name=name, ok=ok, msgs=msgs, frames=len(seq), bytes=len(data), stats=stats,
                pixels=pixels, types="".join(t for _, t in got_types))


def cases(seed):
    r = random.Random(seed)
    I_, P_ = "I", "P"
    yield "idr_i16_i4", [(I_, True, 26)], 6, 4, dict()
    yield "idr_dense_qp12", [(I_, True, 12)], 5, 3, dict(dense=0.9)
    yield "idr_sparse_qp36", [(I_, True, 36)], 4, 4, dict(dense=0.2)
    yield "idr_big_levels_qp0", [(I_, True, 0)], 4, 3, dict(big=True, dense=0.8)
    yield "idr_qp_delta", [(I_, True, 30)], 5, 4, dict(qp_delta=True)
    yield "p_all_skip", [(I_, True, 24), (P_, False, 24)], 4, 3, dict(p_mix=(1.0, 0.0, 0.0))
    yield "p_mix", [(I_, True, 24)] + [(P_, False, 24)] * 4, 6, 4, dict()
    yield "p_dense_mv", [(I_, True, 20), (P_, False, 20), (P_, False, 20)], 5, 4, dict(p_mix=(0.1, 0.8, 0.1),
                                                                                    dense=0.8)
    yield "p_skip_heavy", [(I_, True, 28)] + [(P_, False, 28)] * 3, 8, 3, dict(p_mix=(0.8, 0.15, 0.05))
    yield "p_intra_heavy", [(I_, True, 26), (P_, False, 26)], 5, 4, dict(p_mix=(0.1, 0.1, 0.8))
    yield "gop_frame_num_wrap", [(I_, True, 26)] + [(P_, False, 26)] * 17 + [(I_, True, 26), (P_, False, 26)], \
        2, 2, dict(p_mix=(0.5, 0.3, 0.2))
    yield "non_idr_i", [(I_, True, 26), (P_, False, 26), (I_, False, 26), (P_, False, 26)], 3, 2, dict()
    yield "p_qp_delta_big", [(I_, True, 0), (P_, False, 0)], 4, 3, dict(big=True, qp_delta=True)
    yield "diag_modes_parse_only", [(I_, True, 26), (P_, False, 26)], 6, 4, dict(diag=True)
    for i in range(6):
        mbw, mbh = r.randint(1, 8), r.randint(1, 6)
        qp = r.randint(0, 51)
        seq = [(I_, True, qp)] + [(P_, False, qp)] * r.randint(1, 4)
        yield f"random{i}_{mbw}x{mbh}_qp{qp}", seq, mbw, mbh, dict(dense=r.random(), big=qp < 6,
                                                                   qp_delta=r.random() < 0.5)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--keep", help="keep the .264 files in this directory")
    ap.add_argument("-v", action="store_true")
    a = ap.parse_args()
    rng = random.Random(a.seed)
    n_bad = 0
    allcbp, alli16 = set(), set()
    for name, seq, mbw, mbh, kw in cases(a.seed):
        res = run_case(name, seq, mbw, mbh, rng, a.keep, pixels=not kw.get("diag"), verbose=a.v, **kw)
        s = res["stats"]
        allcbp |= s["cbp"]
        alli16 |= s["i16t"]
        print(f"{'ok  ' if res['ok'] else 'FAIL'} {name:28s} {mbw}x{mbh} MBs, {res['frames']:2d} frames "
              f"{res['types']:>20s} {res['bytes']:6d} B  I4 {s[I4]:3d} I16 {s[I16]:3d} P16 {s[P16]:3d} "
              f"skip {s[PSKIP]:3d} blocks {s['blocks']:5d} "
              f"{'pixels==recon' if res['pixels'] and res['ok'] else ('parse-only' if not res['pixels'] else '')}"
              + (f" trailing-skip-slices {s['trailing_skip']}" if s["trailing_skip"] else ""))
        for m in res["msgs"]:
            print("     ", m)
        n_bad += not res["ok"]
    i4cbp = {c for k, c in allcbp if k == I4}
    p16cbp = {c for k, c in allcbp if k == P16}
    print(f"coverage: I4x4 CBPs {len(i4cbp)}/48, P16 CBPs {len(p16cbp)}/48 (incl. 0 only if mv != skip mv), "
          f"I16 mb_types {len(alli16)}/24")
    print("ALL OK" if not n_bad else f"{n_bad} FAILED")
    return 1 if n_bad else 0


if __name__ == "__main__":
    sys.exit(main())
