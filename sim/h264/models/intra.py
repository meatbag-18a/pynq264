"""Intra prediction and intra mode decision model (Phase 6b R3, docs/h264-core.md).

Prediction (normative, written from the standard, 8-bit 4:2:0, one slice
per picture, so a neighbour is available iff it is inside the picture;
constrained_intra_pred_flag = 0):
  * Intra 4x4 V / H / DC (8.3.1.2.1-3): V needs the top row, H the left
    column; DC is (top + left + 4) >> 3, (top + 2) >> 2, (left + 2) >> 2 or
    128 with both / only top / only left / none available;
  * Intra 16x16 V / H / DC / plane (8.3.3.1-4): DC (sum32 + 16) >> 5 or
    (sum16 + 8) >> 4 or 128; plane needs top, left and top-left;
  * chroma DC / H / V / plane (8.3.4.1-4, ChromaArrayType 1), DC per 4x4
    chroma block: blocks 0 and 3 use top + left (or whichever exists),
    block 1 prefers top, block 2 prefers left;
  * predIntra4x4PredMode (8.3.1.1): min(left, top); a neighbour MB that is
    not available makes it 2 (DC); a neighbour that is not I4x4 counts as 2.

Mode decision (not normative; this is what S1 implements, bit-exactly):
  * distortion SAD on SOURCE pixels (spec D3/D4): the top neighbours of a
    block on the MB's top edge (and the top row / top-left of I16 and
    chroma) are the reconstructed row above (exact: that row is finished
    when S1 reaches the MB); every other neighbour (inside the MB, and the
    left MB's last column) is the source;
  * cost = 16 * SAD + LAMBDA16[QP] * bits (lambda in 1/16 units),
    LAMBDA16[QP] = round(16 * sqrt(0.85 * 2^((QP - 12) / 3))): the usual
    lambda_mode = 0.85 * 2^((QP-12)/3) (JM, x264) is for SSD; with SAD the
    matching lambda is its square root (JM's lambda_motion, x264's
    lambda_tab). Q4 fixed point keeps it non-zero and monotonic at low QP;
  * bit estimates, mode signalling only (the residual is unknown in S1):
      I4x4 block: 1 if mode == predIntra4x4PredMode else 4;
      I4x4 MB: + 1 (mb_type I_NxN = ue(0));
      I16x16: ue(1 + mode) = mb_type with CBP 0 (3, 3, 5, 5 bits for V/H/DC/plane);
      chroma: ue(mode) (1, 3, 3, 5 bits for DC/H/V/plane), added to both
      I4x4 and I16 alike, so it is decided on its own;
  * the I4x4 decision runs over the blocks in luma4x4BlkIdx order, each
    block's predicted mode from the modes already chosen (left/top inside
    the MB, the left MB's final modes, the top MB's modes from the context
    store); modes whose neighbours are unavailable are not candidates;
  * ties: the lowest cost wins; among equal costs the lowest mode number
    (I4x4 / I16: 0 V, 1 H, 2 DC, 3 plane; chroma: 0 DC, 1 H, 2 V, 3 plane);
    I16 is chosen iff cost16 < cost4 (I4x4 on a tie).

encode_frame() then runs the S2 model: prediction from the RECONSTRUCTED
neighbours with the chosen modes, xform.encode_mb for the residual, and
returns bitstream.py MB records plus the reconstruction (and, for the
benches, every prediction block).
"""
import math
import random
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import xform as xf  # noqa: E402

I4, I16 = "I4", "I16"
V_, H_, DC_, PL_ = 0, 1, 2, 3            # luma mode numbers (I4x4 V/H/DC, I16 V/H/DC/plane)
C_DC, C_H, C_V, C_PL = 0, 1, 2, 3        # chroma mode numbers

LAMBDA16 = [int(math.floor(16 * math.sqrt(0.85 * 2 ** ((qp - 12) / 3.0)) + 0.5)) for qp in range(52)]

ZIGZAG = [0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15]


def ue_len(v):
    return 2 * (v + 1).bit_length() - 1


def clip1(v):
    return 0 if v < 0 else 255 if v > 255 else v


def blk_xy(b):
    return xf.blk_xy(b)


def xy_blk(x, y):
    return 8 * (y >> 1) + 4 * (x >> 1) + 2 * (y & 1) + (x & 1)


def scan(raster):
    return [raster[ZIGZAG[i]] for i in range(16)]


# ---------------------------------------------------------------- planes

class Plane:
    def __init__(self, w, h, data=None):
        self.w, self.h = w, h
        self.p = list(data) if data is not None else [0] * (w * h)

    def get(self, x, y):
        return self.p[y * self.w + x]

    def put(self, x, y, v):
        self.p[y * self.w + x] = v

    def block(self, x0, y0, n=4, m=None):
        m = m or n
        return [self.p[(y0 + j) * self.w + x0 + i] for j in range(m) for i in range(n)]

    def row(self, x0, y, n):
        return [self.p[y * self.w + x0 + i] for i in range(n)]

    def col(self, x, y0, n):
        return [self.p[(y0 + j) * self.w + x] for j in range(n)]


class Pic:
    """Y, Cb, Cr planes of an mbw x mbh MB picture."""

    def __init__(self, mbw, mbh, y=None, u=None, v=None):
        self.mbw, self.mbh = mbw, mbh
        self.y = Plane(16 * mbw, 16 * mbh, y)
        self.u = Plane(8 * mbw, 8 * mbh, u)
        self.v = Plane(8 * mbw, 8 * mbh, v)

    def yuv(self):
        return bytes(self.y.p) + bytes(self.u.p) + bytes(self.v.p)


# ---------------------------------------------------------------- prediction (8.3)

def _dc(top, left, n):
    """DC of n top and/or n left samples (None = unavailable)."""
    sh = n.bit_length() - 1                     # log2(n)
    if top is not None and left is not None:
        return (sum(top) + sum(left) + n) >> (sh + 1)
    if top is not None:
        return (sum(top) + (n >> 1)) >> sh
    if left is not None:
        return (sum(left) + (n >> 1)) >> sh
    return 128


def pred4(mode, top, left):
    """Intra 4x4 V/H/DC: top/left lists of 4 or None -> raster 16."""
    if mode == V_:
        assert top is not None, "I4x4 V without top"
        return [top[x] for y in range(4) for x in range(4)]
    if mode == H_:
        assert left is not None, "I4x4 H without left"
        return [left[y] for y in range(4) for x in range(4)]
    assert mode == DC_
    return [_dc(top, left, 4)] * 16


def pred16(mode, top, left, tl):
    """Intra 16x16: top/left lists of 16 or None, tl int or None -> raster 256."""
    if mode == V_:
        assert top is not None
        return [top[x] for y in range(16) for x in range(16)]
    if mode == H_:
        assert left is not None
        return [left[y] for y in range(16) for x in range(16)]
    if mode == DC_:
        return [_dc(top, left, 16)] * 256
    assert mode == PL_ and top is not None and left is not None and tl is not None
    t = lambda x: tl if x < 0 else top[x]
    l = lambda y: tl if y < 0 else left[y]
    H = sum((x + 1) * (t(8 + x) - t(6 - x)) for x in range(8))
    Vv = sum((y + 1) * (l(8 + y) - l(6 - y)) for y in range(8))
    a = 16 * (left[15] + top[15])
    b = (5 * H + 32) >> 6
    c = (5 * Vv + 32) >> 6
    return [clip1((a + b * (x - 7) + c * (y - 7) + 16) >> 5) for y in range(16) for x in range(16)]


def predc(mode, top, left, tl):
    """Chroma 8x8 (4:2:0): top/left lists of 8 or None -> raster 64."""
    if mode == C_DC:
        out = [0] * 64
        for cb in range(4):
            bx, by = cb & 1, cb >> 1
            t = top[4 * bx:4 * bx + 4] if top is not None else None
            l = left[4 * by:4 * by + 4] if left is not None else None
            if cb in (0, 3):
                v = _dc(t, l, 4)
            elif cb == 1:                       # 8.3.4.2: top first
                v = _dc(t, None, 4) if t is not None else _dc(None, l, 4)
            else:                               # 8.3.4.3: left first
                v = _dc(None, l, 4) if l is not None else _dc(t, None, 4)
            for y in range(4):
                for x in range(4):
                    out[8 * (4 * by + y) + 4 * bx + x] = v
        return out
    if mode == C_H:
        assert left is not None
        return [left[y] for y in range(8) for x in range(8)]
    if mode == C_V:
        assert top is not None
        return [top[x] for y in range(8) for x in range(8)]
    assert mode == C_PL and top is not None and left is not None and tl is not None
    t = lambda x: tl if x < 0 else top[x]
    l = lambda y: tl if y < 0 else left[y]
    H = sum((x + 1) * (t(4 + x) - t(2 - x)) for x in range(4))
    Vv = sum((y + 1) * (l(4 + y) - l(2 - y)) for y in range(4))
    a = 16 * (left[7] + top[7])
    b = (34 * H + 32) >> 6
    c = (34 * Vv + 32) >> 6
    return [clip1((a + b * (x - 3) + c * (y - 3) + 16) >> 5) for y in range(8) for x in range(8)]


def i4_modes_ok(top_ok, left_ok):
    return [m for m, ok in ((V_, top_ok), (H_, left_ok), (DC_, True)) if ok]


def i16_modes_ok(top_ok, left_ok):
    return [m for m, ok in ((V_, top_ok), (H_, left_ok), (DC_, True), (PL_, top_ok and left_ok)) if ok]


def c_modes_ok(top_ok, left_ok):
    return [m for m, ok in ((C_DC, True), (C_H, left_ok), (C_V, top_ok), (C_PL, top_ok and left_ok)) if ok]


def sub(block, n, bx, by, w):
    """4x4 block (bx, by) of an n-wide raster prediction."""
    return [block[(4 * by + j) * w + 4 * bx + i] for j in range(4) for i in range(4)]


def sad(a, b):
    return sum(abs(x - y) for x, y in zip(a, b))


# ---------------------------------------------------------------- decision (S1)

class Decision:
    def __init__(self, kind, i4modes, i16mode, cmode, cost4=None, cost16=None, costc=None):
        self.kind, self.i4modes, self.i16mode, self.cmode = kind, list(i4modes), i16mode, cmode
        self.cost4, self.cost16, self.costc = cost4, cost16, costc

    def __repr__(self):
        return f"Decision({self.kind}, i4={self.i4modes}, i16={self.i16mode}, c={self.cmode})"


def pred_mode(left_mode, top_mode):
    """8.3.1.1 with neighbour modes already resolved: None = MB not available,
    2 for a non-I4x4 neighbour MB."""
    if left_mode is None or top_mode is None:
        return DC_
    return min(left_mode, top_mode)


def neighbour_modes(mbx, mby, b, cur, left_mb, top_mb):
    """(left, top) Intra4x4PredMode of block b's neighbours. cur: modes of
    the current MB chosen so far (by blkIdx); left_mb/top_mb: Decision of
    the left/top MB or None if outside the picture."""
    x, y = blk_xy(b)
    out = []
    for nx, ny, nmb in ((x - 1, y, left_mb), (x, y - 1, top_mb)):
        if nx >= 0 and ny >= 0:
            out.append(cur[xy_blk(nx, ny)])
        elif nmb is None:
            out.append(None)
        else:
            out.append(nmb.i4modes[xy_blk(nx & 3, ny & 3)] if nmb.kind == I4 else DC_)
    return out


def decide_mb(src, rec, mbx, mby, qp, left_mb, top_mb, stats=None):
    """S1's decision for MB (mbx, mby) on source pixels (module docstring).
    src/rec: Pic; rec must hold the reconstruction of every MB above."""
    lam = LAMBDA16[qp]
    x0, y0 = 16 * mbx, 16 * mby
    top_av, left_av = mby > 0, mbx > 0
    # ---- chroma
    ctop = (rec.u.row(8 * mbx, 8 * mby - 1, 8), rec.v.row(8 * mbx, 8 * mby - 1, 8)) if top_av else (None, None)
    cleft = (src.u.col(8 * mbx - 1, 8 * mby, 8), src.v.col(8 * mbx - 1, 8 * mby, 8)) if left_av else (None, None)
    ctl = ((rec.u.get(8 * mbx - 1, 8 * mby - 1), rec.v.get(8 * mbx - 1, 8 * mby - 1))
           if top_av and left_av else (None, None))
    csrc = (src.u.block(8 * mbx, 8 * mby, 8), src.v.block(8 * mbx, 8 * mby, 8))
    best_c = None
    for m in c_modes_ok(top_av, left_av):
        s = sum(sad(predc(m, ctop[k], cleft[k], ctl[k]), csrc[k]) for k in range(2))
        c = 16 * s + lam * ue_len(m)
        if best_c is None or c < best_c[0]:
            best_c = (c, m)
    # ---- I16
    top = rec.y.row(x0, y0 - 1, 16) if top_av else None
    left = src.y.col(x0 - 1, y0, 16) if left_av else None
    tl = rec.y.get(x0 - 1, y0 - 1) if top_av and left_av else None
    ysrc = src.y.block(x0, y0, 16)
    best16 = None
    for m in i16_modes_ok(top_av, left_av):
        c = 16 * sad(pred16(m, top, left, tl), ysrc) + lam * ue_len(1 + m)
        if best16 is None or c < best16[0]:
            best16 = (c, m)
    # ---- I4x4
    modes = [None] * 16
    cost4 = lam * 1
    for b in range(16):
        bx, by = blk_xy(b)
        X, Y = x0 + 4 * bx, y0 + 4 * by
        t_ok = by > 0 or top_av
        l_ok = bx > 0 or left_av
        if not t_ok:
            t = None
        elif by == 0:
            t = rec.y.row(X, Y - 1, 4)
        else:
            t = src.y.row(X, Y - 1, 4)
        l = src.y.col(X - 1, Y, 4) if l_ok else None
        pm = pred_mode(*neighbour_modes(mbx, mby, b, modes, left_mb, top_mb))
        s = src.y.block(X, Y)
        best = None
        for m in i4_modes_ok(t_ok, l_ok):
            c = 16 * sad(pred4(m, t, l), s) + lam * (1 if m == pm else 4)
            if best is None or c < best[0]:
                best = (c, m)
        modes[b] = best[1]
        cost4 += best[0]
    kind = I16 if best16[0] < cost4 else I4
    if stats is not None:
        stats[kind] = stats.get(kind, 0) + 1
    return Decision(kind, modes if kind == I4 else [DC_] * 16, best16[1], best_c[1],
                    cost4, best16[0], best_c[0])


# ---------------------------------------------------------------- S2 model: encode with given decisions

class MbOut:
    """What the S2 model produced for one MB (for the benches)."""

    def __init__(self, mbx, mby, dec, qp):
        self.mbx, self.mby, self.dec, self.qp = mbx, mby, dec, qp
        self.pred = {}          # blk 0..23 -> raster 16 prediction (from reconstruction)
        self.src = {}           # blk -> raster 16 source
        self.out = {}           # xform.encode_mb outputs by out-blk (0..26)


def encode_mb_s2(src, rec, mbx, mby, dec, qp):
    """Prediction from the reconstruction + xform for one MB; writes rec."""
    x0, y0 = 16 * mbx, 16 * mby
    top_av, left_av = mby > 0, mbx > 0
    mo = MbOut(mbx, mby, dec, qp)
    if dec.kind == I16:
        top = rec.y.row(x0, y0 - 1, 16) if top_av else None
        left = rec.y.col(x0 - 1, y0, 16) if left_av else None
        tl = rec.y.get(x0 - 1, y0 - 1) if top_av and left_av else None
        assert dec.i16mode in i16_modes_ok(top_av, left_av), (mbx, mby, dec)
        p = pred16(dec.i16mode, top, left, tl)
        blocks = {}
        for b in range(16):
            bx, by = blk_xy(b)
            mo.pred[b] = sub(p, 16, bx, by, 16)
            mo.src[b] = src.y.block(x0 + 4 * bx, y0 + 4 * by)
            blocks[b] = (mo.src[b], mo.pred[b])
        out = xf.encode_mb(blocks, qp, True, False)
        mo.out.update(out)
        for b in range(16):
            bx, by = blk_xy(b)
            for i in range(16):
                rec.y.put(x0 + 4 * bx + (i & 3), y0 + 4 * by + (i >> 2), out[b]["recon"][i])
    else:
        for b in range(16):                     # decoding order; any dependency order gives the same
            bx, by = blk_xy(b)
            X, Y = x0 + 4 * bx, y0 + 4 * by
            t_ok, l_ok = by > 0 or top_av, bx > 0 or left_av
            t = rec.y.row(X, Y - 1, 4) if t_ok else None
            l = rec.y.col(X - 1, Y, 4) if l_ok else None
            assert dec.i4modes[b] in i4_modes_ok(t_ok, l_ok), (mbx, mby, b, dec)
            mo.pred[b] = pred4(dec.i4modes[b], t, l)
            mo.src[b] = src.y.block(X, Y)
            o = xf.encode_mb({b: (mo.src[b], mo.pred[b])}, qp, False, False)[b]
            mo.out[b] = o
            for i in range(16):
                rec.y.put(X + (i & 3), Y + (i >> 2), o["recon"][i])
    # chroma
    assert dec.cmode in c_modes_ok(top_av, left_av), (mbx, mby, dec)
    blocks = {}
    for k, (sp, rp) in enumerate(((src.u, rec.u), (src.v, rec.v))):
        cx, cy = 8 * mbx, 8 * mby
        top = rp.row(cx, cy - 1, 8) if top_av else None
        left = rp.col(cx - 1, cy, 8) if left_av else None
        tl = rp.get(cx - 1, cy - 1) if top_av and left_av else None
        p = predc(dec.cmode, top, left, tl)
        for cb in range(4):
            b = 16 + 4 * k + cb
            mo.pred[b] = sub(p, 8, cb & 1, cb >> 1, 8)
            mo.src[b] = sp.block(cx + 4 * (cb & 1), cy + 4 * (cb >> 1))
            blocks[b] = (mo.src[b], mo.pred[b])
    out = xf.encode_mb(blocks, qp, False, False)
    mo.out.update(out)
    for k, rp in enumerate((rec.u, rec.v)):
        for cb in range(4):
            b = 16 + 4 * k + cb
            for i in range(16):
                rp.put(8 * mbx + 4 * (cb & 1) + (i & 3), 8 * mby + 4 * (cb >> 1) + (i >> 2), out[b]["recon"][i])
    return mo


def mb_record(mo):
    """bitstream.MB record from an MbOut (levels to scan order)."""
    import bitstream as bs
    d = mo.dec
    mb = bs.MB(bs.I4 if d.kind == I4 else bs.I16)
    mb.i4modes = list(d.i4modes)
    mb.i16mode = d.i16mode
    mb.cmode = d.cmode
    for b in range(16):
        mb.luma[b] = scan(mo.out[b]["levels"])
    if d.kind == I16:
        mb.dc = scan(mo.out[xf.LUMA_DC_BLK]["levels"])
    for c in range(2):
        mb.cdc[c] = list(mo.out[xf.CB_DC_BLK + c]["levels"])
        for k in range(4):
            mb.cac[c][k] = scan(mo.out[16 + 4 * c + k]["levels"])
    return mb


def random_decision(r, mbx, mby):
    """A random legal decision (every mode at every position, for coverage)."""
    top_av, left_av = mby > 0, mbx > 0
    if r.random() < 0.5:
        modes = []
        for b in range(16):
            bx, by = blk_xy(b)
            modes.append(r.choice(i4_modes_ok(by > 0 or top_av, bx > 0 or left_av)))
        return Decision(I4, modes, DC_, r.choice(c_modes_ok(top_av, left_av)))
    return Decision(I16, [DC_] * 16, r.choice(i16_modes_ok(top_av, left_av)),
                    r.choice(c_modes_ok(top_av, left_av)))


def encode_frame(src, qp, chooser="model", rng=None, stats=None):
    """Encode one I picture. chooser: 'model' (decide_mb), 'random'
    (random_decision with rng) or a callable (mbx, mby) -> Decision.
    Returns (list of MbOut in raster order, reconstruction Pic)."""
    rec = Pic(src.mbw, src.mbh)
    outs = []
    decs = {}
    for mby in range(src.mbh):
        for mbx in range(src.mbw):
            if chooser == "model":
                d = decide_mb(src, rec, mbx, mby, qp, decs.get((mbx - 1, mby)), decs.get((mbx, mby - 1)), stats)
            elif chooser == "random":
                d = random_decision(rng, mbx, mby)
            else:
                d = chooser(mbx, mby)
            decs[(mbx, mby)] = d
            outs.append(encode_mb_s2(src, rec, mbx, mby, d, qp))
    return outs, rec


# ---------------------------------------------------------------- test content

def synth_picture(r, mbw, mbh, kind="mixed"):
    """Source content with structure (gradients, edges, flat areas, texture,
    noise) so that every mode wins somewhere; kind "gradient": smooth ramps
    only (plane prediction wins)."""
    W, H = 16 * mbw, 16 * mbh

    def plane(w, h, s):
        p = [0] * (w * h)
        ax, ay, c0 = r.uniform(-3, 3) / s, r.uniform(-3, 3) / s, r.randint(40, 215)
        regions = []
        for _ in range(max(1, (w * h) // (64 * s * s))):
            regions.append((r.randrange(w), r.randrange(h), r.randint(2, 24) // s + 1, r.randint(2, 24) // s + 1,
                            r.choice(("flat", "vstripe", "hstripe", "noise", "grad", "edge")), r.randint(0, 255)))
        for y in range(h):
            for x in range(w):
                v = c0 + ax * x + ay * y
                for (rx, ry, rw, rh, k, c) in regions:
                    if rx <= x < rx + rw and ry <= y < ry + rh:
                        if k == "flat":
                            v = c
                        elif k == "vstripe":
                            v = c if (x // 2) % 2 else 255 - c
                        elif k == "hstripe":
                            v = c if (y // 2) % 2 else 255 - c
                        elif k == "noise":
                            v = r.randint(0, 255)
                        elif k == "grad":
                            v = c + 6 * (x - rx) - 4 * (y - ry)
                        else:
                            v = c if x - rx < rw // 2 else 255 - c
                if kind == "noisy" or r.random() < 0.05:
                    v += r.randint(-12, 12)
                p[y * w + x] = clip1(int(v))
        return p
    if kind == "gradient":
        # smooth 2-D ramps (no texture or noise): I16 / chroma plane prediction wins
        # (exercises the plane lanes with both slopes nonzero)
        def ramp(w, h, s):
            ax = r.choice((-1, 1)) * r.uniform(0.5, 3.5) / s
            ay = r.choice((-1, 1)) * r.uniform(0.5, 3.5) / s
            c0 = r.randint(60, 195) - ax * w / 2 - ay * h / 2
            return [clip1(int(round(c0 + ax * x + ay * y))) for y in range(h) for x in range(w)]
        return Pic(mbw, mbh, ramp(W, H, 1), ramp(W // 2, H // 2, 2), ramp(W // 2, H // 2, 2))
    if kind == "noise":
        return Pic(mbw, mbh, [r.randint(0, 255) for _ in range(W * H)],
                   [r.randint(0, 255) for _ in range(W * H // 4)], [r.randint(0, 255) for _ in range(W * H // 4)])
    if kind == "flat":
        return Pic(mbw, mbh, [r.randint(0, 255)] * (W * H), [r.randint(0, 255)] * (W * H // 4),
                   [r.randint(0, 255)] * (W * H // 4))
    return Pic(mbw, mbh, plane(W, H, 1), plane(W // 2, H // 2, 2), plane(W // 2, H // 2, 2))


def _selftest():
    # DC rules
    assert pred4(DC_, None, None) == [128] * 16
    assert pred4(DC_, [1, 2, 3, 4], None)[0] == (10 + 2) >> 2
    assert pred4(DC_, None, [4, 4, 4, 5])[0] == (17 + 2) >> 2
    assert pred4(DC_, [1, 2, 3, 4], [4, 4, 4, 5])[0] == (27 + 4) >> 3
    p = predc(C_DC, [0] * 4 + [100] * 4, None, None)
    assert p[0] == 0 and p[4] == 100 and p[32] == 0 and p[36] == 100
    p = predc(C_DC, None, [0] * 4 + [100] * 4, None)
    assert p[0] == 0 and p[4] == 0 and p[32] == 100 and p[36] == 100
    p = predc(C_DC, [10] * 4 + [20] * 4, [30] * 4 + [40] * 4, None)
    assert (p[0], p[4], p[32], p[36]) == (20, 20, 40, 30)
    assert all(v >= 1 for v in LAMBDA16) and LAMBDA16 == sorted(LAMBDA16)
    print("intra model self-test ok; LAMBDA16 =", LAMBDA16)


if __name__ == "__main__":
    _selftest()
