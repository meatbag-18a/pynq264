"""Predictive integer motion estimation and P-MB decision model (Phase 6b
Track P, P3/P4; docs/h264-pframes.md).

First stab. Streams from it decode exactly in ffmpeg on small synthetic
sequences (check_pframes.py); not yet run on real sequences. Not normative: this is what
S1 is to implement bit-exactly; the stream is exact whatever it decides,
because S2 predicts from the reference store and S3 derives the coding.

Units: the search works in integer pel; bitstream MVs are quarter-pel
(4x). Per MB (c, r) of a P picture:

  1. neighbours A/B/C/D (mvpred.MvContext), mvp = mvpred.mvp16, skip MV =
     mvpred.skip_mv, co-located (inter, mv) from mvpred.ColMvStore.
  2. search area: the MV range (+-32 x +-16) intersected with "reference
     block inside the picture" (spec §1: no out-of-picture MVs in v1). All
     bounds are even, so clipping keeps even MVs even.
  3. candidates, in this order: skip MV, mvp, zero, A, B, C, co-located
     (intra/unavailable neighbours and an intra co-located give none);
     each rounded towards zero to an even value in even-MV mode, clipped
     to the search area, then de-duplicated (first occurrence kept). <= 6
     distinct (skip MV is zero or mvp).
  4. cost(mv) = 16 * SAD(mv) + LAMBDA16[QP] * bits(mv), with bits = 1 if
     mv == skip MV (it may become P_Skip; one ue(v) bit of mb_skip_run is
     a fair estimate), else 1 (mb_type ue(0)) + se(v) lengths of the two
     quarter-pel mvd components. SAD on source luma vs reference luma
     (16x16). Strictly lower cost replaces the best (first evaluated wins
     ties).
  5. refinement around the best candidate: 8 points (dx, dy in {-2, 0, 2},
     not both 0) in even-MV mode; with odd MVs either 24 points (dx, dy in
     -2..2, one pass) or 16 = the step-2 ring, then the step-1 ring around
     the new best (two passes; the 1080p60-compatible option, see
     docs/h264-pframes.md P3). Raster order within a ring (dy outer, dx
     inner); points outside the search area are dropped (not clipped).
     MeParams.pattern names other odd-MV patterns (PATTERNS; task Q2,
     docs/todo-q2-odd-mv.md); MeParams.cand_even keeps the candidates even
     while the refinement may go odd.
  6. decision (decide_p_mb): forced skip if the skip MV is in the search
     area and SAD(skip) <= SKIP_SAD_THR[QP] (Qstep/6) -> P16 with the skip
     MV, no intra; else intra (intra.decide_mb unchanged, its chosen cost plus
     the extra mb_type bits of the P slice) if strictly cheaper than the
     best ME cost; else P16 with the best MV. S3 codes the P16 MB as
     P_Skip iff CBP = 0 and MV == skip MV (spec §1).

encode_p_frame() runs this plus an S2 model (inter prediction from the
reference, xform with inter rounding) and returns bitstream.MB records and
the reconstruction, like intra.encode_frame().

    python3 sim/h264/models/me.py       # self-test (seconds, 3x2 MBs)
"""
import sys
from dataclasses import dataclass, field
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import bitstream as bs  # noqa: E402
import intra  # noqa: E402
import mvpred  # noqa: E402
import refstore  # noqa: E402
import xform as xf  # noqa: E402

LAMBDA16 = intra.LAMBDA16
SKIP_BITS = 1
# Forced-skip SAD threshold (16x16 luma): mean |residual| below ~Qstep/6,
# i.e. 256 * 0.625 * 2^(QP/6) / 6. Tuned 2026-12-11 (docs/h264-pframes.md
# P4 / decision 4): Qstep/8 left flat areas of a frozen picture re-coded as
# intra in every P picture; Qstep/6 makes them skip at +0.4 % BD-rate on
# natural content (Qstep/4: +2.2 %). No intra-in-P bias: every penalty or
# bonus tried was within +-0.3 % or worse.
SKIP_SAD_THR = [int(256 * 0.625 * 2 ** (qp / 6.0) / 6) for qp in range(52)]


def ue_len(v):
    return 2 * (v + 1).bit_length() - 1


def se_len(v):
    return ue_len(2 * v - 1 if v > 0 else -2 * v)


@dataclass
class MeParams:
    even_only: bool = True          # phase 1: even integer MVs (integer chroma MVs)
    refine_pts: int = 8             # 8 (step-2 ring), 16 (step-2 then step-1 ring), 24 (full +-2)
    range_x: int = 32               # integer pel
    range_y: int = 16
    use_col: bool = True            # co-located candidate
    forced_skip: bool = True
    pattern: str = ""               # a PATTERNS name (odd MVs); "" = by refine_pts (today)
    cand_even: bool = False         # round the candidates to even although even_only is off
    even_x: bool = False            # odd MVs in y only: x stays even (candidates rounded in x; use a
                                    # pattern with even dx). Not built in the RTL (study, task Q2).


def to_even(v):
    """Round an integer towards zero to an even value."""
    return v - (v & 1) if v >= 0 else v + ((-v) & 1)


def search_area(mbx, mby, mbw, mbh, p):
    """(xmin, xmax, ymin, ymax) of integer MVs: range and in-picture."""
    return (max(-p.range_x, -16 * mbx), min(p.range_x, 16 * (mbw - 1 - mbx)),
            max(-p.range_y, -16 * mby), min(p.range_y, 16 * (mbh - 1 - mby)))


def in_area(mv, area):
    return area[0] <= mv[0] <= area[1] and area[2] <= mv[1] <= area[3]


def q2i(mv):
    """Quarter-pel MV of an integer-MV encoder -> integer pel."""
    assert mv[0] % 4 == 0 and mv[1] % 4 == 0, ("non-integer MV", mv)
    return mv[0] // 4, mv[1] // 4


def candidates(skip, mvp, nbs, col, area, p):
    """Ordered, de-duplicated integer-pel candidates. skip/mvp: quarter-pel;
    nbs: (a, b, c) mvpred.Nb; col: (inter, mv quarter-pel) or None."""
    raw = [skip, mvp, (0, 0)]
    raw += [n.mv for n in nbs if n.ref == 0]
    if p.use_col and col is not None and col[0]:
        raw.append(col[1])
    out = []
    for mv in raw:
        x, y = mv[0] >> 2, mv[1] >> 2           # floor; exact for integer MVs
        if p.even_only or p.cand_even:
            x, y = to_even(x), to_even(y)
        elif p.even_x:
            x = to_even(x)
        x = min(max(x, area[0]), area[1])
        y = min(max(y, area[2]), area[3])
        if (x, y) not in out:
            out.append((x, y))
    return out


def ring(step):
    return [(dx, dy) for dy in (-step, 0, step) for dx in (-step, 0, step) if (dx, dy) != (0, 0)]


def cross(step):
    """The 4 axis points at distance step, raster order."""
    return [(0, -step), (-step, 0), (step, 0), (0, step)]


def raster(pts):
    return sorted(pts, key=lambda d: (d[1], d[0]))


# Odd-MV refinement patterns (task Q2): name -> list of passes. Each pass is
# evaluated around the best MV so far, in raster order (dy outer, dx inner).
PATTERNS = {
    "r2r1": [ring(2), ring(1)],                         # = refine_pts 16
    "full2": [[(dx, dy) for dy in range(-2, 3) for dx in range(-2, 3) if (dx, dy) != (0, 0)]],  # = 24
    "r2c1": [ring(2), cross(1)],                        # today's ring, then the 4 nearest
    "c2c1": [cross(2), cross(1)],                       # 4 + 4, two passes
    "r1": [ring(1)],                                    # 8 points, one pass
    "c1c2": [raster(cross(1) + cross(2))],              # 8 points, one pass
    "c1x2": [raster(cross(1) + [(-2, -2), (2, -2), (-2, 2), (2, 2)])],     # 8 points, one pass
    "r1c2": [raster(ring(1) + cross(2))],               # 12 points, one pass
    "r1r2": [raster(ring(1) + ring(2))],                # 16 points, one pass
    "r1r1": [ring(1), ring(1)],                         # 8 + 8, two passes
    "y1": [[(dx, dy) for dy in (-1, 0, 1) for dx in (-2, 0, 2) if (dx, dy) != (0, 0)]],    # 8, x even (even_x)
}


def refine_passes(p):
    """List of passes; each pass is a pattern around the best MV so far."""
    if p.pattern:
        assert not p.even_only, "patterns need odd MVs"
        return PATTERNS[p.pattern]
    if p.refine_pts == 8:
        return [ring(2)]
    assert not p.even_only, "16/24 points need odd MVs"
    if p.refine_pts == 16:
        return [ring(2), ring(1)]
    assert p.refine_pts == 24
    return [[(dx, dy) for dy in range(-2, 3) for dx in range(-2, 3) if (dx, dy) != (0, 0)]]


def mv_bits(mv, skip_q, mvp_q):
    """Estimated bits of P16 with integer MV mv (mb_type + mvd), or SKIP_BITS."""
    q = (4 * mv[0], 4 * mv[1])
    if q == tuple(skip_q):
        return SKIP_BITS
    return 1 + se_len(q[0] - mvp_q[0]) + se_len(q[1] - mvp_q[1])


def sad16(src, win, mbx, mby, mv):
    x0, y0 = 16 * mbx, 16 * mby
    s = src.y.block(x0, y0, 16)
    r = win.block16(x0 + mv[0], y0 + mv[1])
    return sum(abs(a - b) for a, b in zip(s, r))


@dataclass
class PDecision:
    kind: str                       # bs.P16, or intra.I4 / intra.I16
    mv: tuple = (0, 0)              # quarter-pel (P16)
    mvp: tuple = (0, 0)             # quarter-pel
    skip_mv: tuple = (0, 0)         # quarter-pel
    is_skip_mv: bool = False        # rec_skip for h264_mbwriter
    forced_skip: bool = False
    cost_p: int = 0
    cost_intra: int = 0
    intra: object = None            # intra.Decision (always computed, as S1 does)
    evals: list = field(default_factory=list)   # [(mv, sad, cost)] in SAD-unit order
    slots: int = 0                  # SAD-unit candidate slots used (4 cycles each)

    @property
    def mvd(self):
        return (self.mv[0] - self.mvp[0], self.mv[1] - self.mvp[1])

    # intra.neighbour_modes looks at .kind and .i4modes of the left/top MB
    @property
    def i4modes(self):
        return self.intra.i4modes if self.kind == intra.I4 else [intra.DC_] * 16


def intra_cost_p(d, lam):
    """intra.decide_mb's chosen cost plus the P-slice mb_type bits
    (mb_type + 5: I_NxN ue(5) vs ue(0); I_16x16 ue(6 + m) vs ue(1 + m),
    CBP-0 mb_type as in intra.py)."""
    if d.kind == intra.I4:
        return d.cost4 + lam * (ue_len(5) - ue_len(0))
    return d.cost16 + lam * (ue_len(6 + d.i16mode) - ue_len(1 + d.i16mode))


def decide_p_mb(src, rec, win, mbx, mby, qp, nbs, col, left_dec, top_dec, p=MeParams(), stats=None):
    """S1 for one MB of a P picture. nbs = (a, b, c, d) from MvContext;
    col: ColMvStore entry; left_dec/top_dec: decisions of the left/top MB
    (PDecision or intra.Decision) or None outside the picture."""
    lam = LAMBDA16[qp]
    mbw, mbh = src.mbw, src.mbh
    a, b, c, d = nbs
    mvp = mvpred.mvp16(a, b, c, d)
    skq = mvpred.skip_mv(a, b, c, d)
    area = search_area(mbx, mby, mbw, mbh, p)
    dec = PDecision(bs.P16, mvp=mvp, skip_mv=skq)
    best = None
    seen = {}

    def evaluate(mv):
        sad = sad16(src, win, mbx, mby, mv)
        cost = 16 * sad + lam * mv_bits(mv, skq, mvp)
        dec.evals.append((mv, sad, cost))
        dec.slots += 1
        seen[mv] = (sad, cost)
        return cost

    for mv in candidates(skq, mvp, (a, b, c), col, area, p):
        cost = evaluate(mv)
        if best is None or cost < best[1]:
            best = (mv, cost)
    for pattern in refine_passes(p):
        centre = best[0]
        for dx, dy in pattern:
            mv = (centre[0] + dx, centre[1] + dy)
            if not in_area(mv, area):
                continue
            cost = evaluate(mv)
            if cost < best[1]:
                best = (mv, cost)
    # S1's intra path runs for every MB (shares the SAD unit)
    dec.intra = intra.decide_mb(src, rec, mbx, mby, qp, left_dec, top_dec)
    dec.cost_intra = intra_cost_p(dec.intra, lam)
    dec.cost_p = best[1]
    sk = (skq[0] >> 2, skq[1] >> 2)
    skip_ok = skq[0] % 4 == 0 and skq[1] % 4 == 0 and in_area(sk, area) and \
        (not p.even_only or (sk[0] % 2 == 0 and sk[1] % 2 == 0)) and (not p.even_x or sk[0] % 2 == 0)
    if p.forced_skip and skip_ok and sk in seen and seen[sk][0] <= SKIP_SAD_THR[qp]:
        dec.kind, mv, dec.forced_skip = bs.P16, sk, True
    elif dec.cost_intra < dec.cost_p:
        dec.kind, mv = dec.intra.kind, None
    else:
        dec.kind, mv = bs.P16, best[0]
    if mv is not None:
        dec.mv = (4 * mv[0], 4 * mv[1])
        dec.is_skip_mv = dec.mv == tuple(skq)
    if stats is not None:
        k = "skipmv" if dec.kind == bs.P16 and dec.is_skip_mv else dec.kind
        stats[k] = stats.get(k, 0) + 1
    return dec


# ---------------------------------------------------------------- S2 model for P16

def chroma_pred(ref, comp, mbx, mby, mvq):
    """8.4.2.2.2 chroma sample interpolation (4:2:0: chroma MV = luma MV in
    1/8 chroma pel) with edge clamping (8.4.2.2.2 xIntC/yIntC clipping).
    Even integer luma MVs give xFracC = yFracC = 0 (a plain copy)."""
    pl = ref.u if comp == 0 else ref.v
    W, H = pl.w, pl.h
    g = lambda x, y: pl.get(min(max(x, 0), W - 1), min(max(y, 0), H - 1))
    xf_, yf_ = mvq[0] & 7, mvq[1] & 7
    out = []
    for y in range(8):
        for x in range(8):
            xi, yi = 8 * mbx + x + (mvq[0] >> 3), 8 * mby + y + (mvq[1] >> 3)
            A, B, C, D = g(xi, yi), g(xi + 1, yi), g(xi, yi + 1), g(xi + 1, yi + 1)
            out.append(((8 - xf_) * (8 - yf_) * A + xf_ * (8 - yf_) * B + (8 - xf_) * yf_ * C
                        + xf_ * yf_ * D + 32) >> 6)
    return out


def encode_p_mb_s2(src, ref, rec, mbx, mby, mvq, qp):
    """Inter prediction (integer luma MV, any chroma eighth-pel) + xform
    (inter rounding) for one P16 MB; writes rec; returns a bitstream.MB."""
    x0, y0 = 16 * mbx, 16 * mby
    mx, my = q2i(mvq)
    W, H = ref.y.w, ref.y.h
    ly = lambda x, y: ref.y.get(min(max(x, 0), W - 1), min(max(y, 0), H - 1))
    pred = [ly(x0 + x + mx, y0 + y + my) for y in range(16) for x in range(16)]
    blocks = {}
    for b in range(16):
        bx, by = intra.blk_xy(b)
        blocks[b] = (src.y.block(x0 + 4 * bx, y0 + 4 * by), intra.sub(pred, 16, bx, by, 16))
    cpred = [chroma_pred(ref, k, mbx, mby, mvq) for k in range(2)]
    for k, sp in enumerate((src.u, src.v)):
        for cb in range(4):
            blocks[16 + 4 * k + cb] = (sp.block(8 * mbx + 4 * (cb & 1), 8 * mby + 4 * (cb >> 1)),
                                       intra.sub(cpred[k], 8, cb & 1, cb >> 1, 8))
    out = xf.encode_mb(blocks, qp, False, True)
    mb = bs.MB(bs.P16, mv=tuple(mvq))
    for b in range(16):
        bx, by = intra.blk_xy(b)
        mb.luma[b] = intra.scan(out[b]["levels"])
        for i in range(16):
            rec.y.put(x0 + 4 * bx + (i & 3), y0 + 4 * by + (i >> 2), out[b]["recon"][i])
    for k, rp in enumerate((rec.u, rec.v)):
        mb.cdc[k] = list(out[xf.CB_DC_BLK + k]["levels"])
        for cb in range(4):
            o = out[16 + 4 * k + cb]
            mb.cac[k][cb] = intra.scan(o["levels"])
            for i in range(16):
                rp.put(8 * mbx + 4 * (cb & 1) + (i & 3), 8 * mby + 4 * (cb >> 1) + (i >> 2), o["recon"][i])
    return mb


def encode_p_frame(src, ref, qp, mvctx, colmv, p=MeParams(), stats=None):
    """One P picture: S1 (decide_p_mb, window cache filled just in time from
    ref) + S2 model. ref: intra.Pic (reconstruction of the previous
    picture). Returns (bitstream.MB records, reconstruction Pic, decisions)."""
    mbw, mbh = src.mbw, src.mbh
    rec = intra.Pic(mbw, mbh)
    win, win_begin = refstore.window_from_picture(ref, mbw, mbh)
    mvctx.start_frame()
    mbs, decs = [], {}
    for mby in range(mbh):
        for mbx in range(mbw):
            n = mby * mbw + mbx
            nbs = mvctx.begin(mbx, mby)
            col = colmv.read(n)
            win_begin(mbx, mby)
            d = decide_p_mb(src, rec, win, mbx, mby, qp, nbs, col,
                            decs.get((mbx - 1, mby)), decs.get((mbx, mby - 1)), p, stats)
            win.end()
            decs[(mbx, mby)] = d
            inter = d.kind == bs.P16
            mvctx.end(inter, d.mv)
            colmv.write(n, inter, d.mv)
            if inter:
                mbs.append(encode_p_mb_s2(src, ref, rec, mbx, mby, d.mv, qp))
            else:
                mbs.append(intra.mb_record(intra.encode_mb_s2(src, rec, mbx, mby, d.intra, qp)))
    return mbs, rec, decs


def encode_i_frame(src, qp, mvctx, colmv):
    """intra.encode_frame plus the MV-context bookkeeping of an I picture."""
    outs, rec = intra.encode_frame(src, qp)
    mvctx.start_frame()
    for n in range(src.mbw * src.mbh):
        mvctx.begin(n % src.mbw, n // src.mbw)
        mvctx.end(False)
        colmv.read(n)
        colmv.write(n, False)
    return [intra.mb_record(o) for o in outs], rec


# ---------------------------------------------------------------- self-test

def _shift(pic, dx, dy, r, noise=0):
    """pic content moved by (dx, dy) (edge-replicated), plus noise."""
    out = intra.Pic(pic.mbw, pic.mbh)
    for pl, ol, s in ((pic.y, out.y, 1), (pic.u, out.u, 2), (pic.v, out.v, 2)):
        for y in range(pl.h):
            for x in range(pl.w):
                v = pl.get(min(max(x - dx // s, 0), pl.w - 1), min(max(y - dy // s, 0), pl.h - 1))
                ol.put(x, y, intra.clip1(v + (r.randint(-noise, noise) if noise else 0)))
    return out


def _to_recon_frame(pic):
    import recon
    f = recon.Frame(pic.mbw, pic.mbh)
    f.y.p, f.u.p, f.v.p = list(pic.y.p), list(pic.u.p), list(pic.v.p)
    return f


def _selftest():
    import random
    import recon
    r = random.Random(11)
    assert [se_len(v) for v in (0, 1, -1, 2, -2, 3)] == [1, 3, 3, 5, 5, 5]
    assert [to_even(v) for v in (0, 1, -1, 2, -3, 5)] == [0, 0, 0, 2, -2, 4]
    p = MeParams()
    area = search_area(0, 0, 3, 2, p)
    assert area == (0, 32, 0, 16)
    A = mvpred.nb(True, True, (12, -4))       # (3, -1) pel -> even (2, 0)
    cs = candidates((0, 0), (12, -4), (A, mvpred.NA, mvpred.NA), (True, (-40, 8)), area, p)
    assert cs == [(0, 0), (2, 0), (0, 2)], cs    # col (-10, 2) pel clipped to x >= 0
    assert [len(x) for x in refine_passes(p)] == [8]
    assert [len(x) for x in refine_passes(MeParams(False, 16))] == [8, 8]
    assert [len(x) for x in refine_passes(MeParams(False, 24))] == [24]
    assert refine_passes(MeParams(False, pattern="r2r1")) == refine_passes(MeParams(False, 16))
    assert refine_passes(MeParams(False, pattern="full2")) == refine_passes(MeParams(False, 24))
    assert all(len(set(ps)) == len(ps) and (0, 0) not in ps for pt in PATTERNS.values() for ps in pt)

    # 3x2 MB sequence: I picture, then two P pictures of moved content
    mbw, mbh, qp = 3, 2, 28
    src0 = intra.synth_picture(r, mbw, mbh)
    mvctx, colmv = mvpred.MvContext(mbw, mbh), mvpred.ColMvStore(mbw * mbh)
    fps = [bs.FrameParams(mbw, mbh, "I", True, 0, 0, qp)]
    mbs0, rec = encode_i_frame(src0, qp, mvctx, colmv)
    pics = [(fps[0], mbs0, rec)]
    src = src0
    stats = {}
    for f, (dx, dy) in enumerate(((4, 2), (2, 0)), start=1):
        src = _shift(src, dx, dy, r, noise=1)
        fp = bs.FrameParams(mbw, mbh, "P", False, f, 0, qp)
        mbs, rec_new, decs = encode_p_frame(src, rec, qp, mvctx, colmv, p, stats)
        # every MV even, inside range and picture; mvd/skip flag consistent
        for n, d in decs.items():
            if d.kind == bs.P16:
                mx, my = q2i(d.mv)
                assert mx % 2 == 0 and my % 2 == 0 and in_area((mx, my), search_area(*n, mbw, mbh, p))
                assert d.slots <= 6 + 8
        # decoder-side model (recon.py) of the written stream == encoder reconstruction
        info = []
        bs.slice_rbsp(fp, mbs, mbinfo=info)
        dec_rec = recon.recon_picture(fp, mbs, ref=_to_recon_frame(rec), mbinfo=info)
        assert dec_rec.yuv() == rec_new.yuv(), "recon mismatch in P picture %d" % f
        pics.append((fp, mbs, rec_new))
        rec = rec_new
    # phase-2 mode: odd MVs (bilinear chroma), 16-point refinement
    p2 = MeParams(even_only=False, refine_pts=16)
    src = _shift(src, -2, 2, r)
    fp = bs.FrameParams(mbw, mbh, "P", False, 3, 0, qp)
    mbs, rec_new, decs = encode_p_frame(src, rec, qp, mvctx, colmv, p2, stats)
    info = []
    bs.slice_rbsp(fp, mbs, mbinfo=info)
    assert recon.recon_picture(fp, mbs, ref=_to_recon_frame(rec), mbinfo=info).yuv() == rec_new.yuv()
    print("me self-test ok; P-MB decisions:", stats)


if __name__ == "__main__":
    _selftest()
