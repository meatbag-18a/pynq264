"""Decoder-side reconstruction of bitstream.py MB records (Phase 6b R1).

What an H.264 decoder outputs for a picture coded by bitstream.slice_data()
with the loop filter disabled: written from the standard (8.3 intra
prediction, 8.4 inter prediction for integer luma MVs, 8.5 scaling and
transform, flat scaling matrices). check_streams.py compares it with
ffmpeg's decode of the hand-built streams, pixel for pixel, so the syntax
writer is checked for meaning, not only for parsability.

Limits: Intra4x4 modes V/H/DC only (the core's set), luma MVs at integer
positions (chroma at any eighth-pel position), chroma_qp_index_offset 0.
"""
from bitstream import ZIGZAG, I4, I16, P16, PSKIP, blk_xy, Picture

V = [[10, 16, 13], [11, 18, 14], [13, 20, 16], [14, 23, 18], [16, 25, 20], [18, 29, 23]]
QPC = list(range(30)) + [29, 30, 31, 32, 32, 33, 34, 34, 35, 35, 36, 36, 37, 37, 37, 38, 38,
                         38, 39, 39, 39, 39]


def clip1(v):
    return 0 if v < 0 else 255 if v > 255 else v


def vclass(r):
    x, y = r & 3, r >> 2
    return 0 if x % 2 == 0 and y % 2 == 0 else 1 if x % 2 and y % 2 else 2


def unscan(levels):
    """scan-order levels (16) -> raster 4x4 (index x + 4y)."""
    c = [0] * 16
    for i, v in enumerate(levels):
        c[ZIGZAG[i]] = v
    return c


def dequant(c, qp, dc=None):
    """8.5.12.1 (flat): raster c -> raster d; dc replaces d[0] if given."""
    q6, m = qp // 6, qp % 6
    d = [(c[r] * V[m][vclass(r)]) << q6 for r in range(16)]
    if dc is not None:
        d[0] = dc
    return d


def idct(d):
    """8.5.12.2: raster d -> raster residual r."""
    def t1(a0, a1, a2, a3):
        e0, e1 = a0 + a2, a0 - a2
        e2, e3 = (a1 >> 1) - a3, a1 + (a3 >> 1)
        return e0 + e3, e1 + e2, e1 - e2, e0 - e3
    f = [0] * 16
    for y in range(4):                              # rows first
        f[4 * y:4 * y + 4] = t1(*d[4 * y:4 * y + 4])
    h = [0] * 16
    for x in range(4):
        col = t1(f[x], f[4 + x], f[8 + x], f[12 + x])
        for y in range(4):
            h[4 * y + x] = col[y]
    return [(v + 32) >> 6 for v in h]


def luma_dc(levels, qp):
    """8.5.10: 16 DC levels (scan order) -> dcY, raster 4x4 (block x + 4*y)."""
    c = unscan(levels)
    H = [[1, 1, 1, 1], [1, 1, -1, -1], [1, -1, -1, 1], [1, -1, 1, -1]]
    t = [[sum(H[i][k] * c[4 * k + j] for k in range(4)) for j in range(4)] for i in range(4)]
    f = [[sum(t[i][k] * H[k][j] for k in range(4)) for j in range(4)] for i in range(4)]
    q6, ls = qp // 6, 16 * V[qp % 6][0]
    out = [0] * 16
    for i in range(4):
        for j in range(4):
            if qp >= 36:
                out[4 * i + j] = (f[i][j] * ls) << (q6 - 6)
            else:
                out[4 * i + j] = (f[i][j] * ls + (1 << (5 - q6))) >> (6 - q6)
    return out


def chroma_dc(levels, qpc):
    """8.5.11 (4:2:0): 4 DC levels (raster 2x2) -> dcC per chroma4x4BlkIdx."""
    c0, c1, c2, c3 = levels
    f = [c0 + c1 + c2 + c3, c0 - c1 + c2 - c3, c0 + c1 - c2 - c3, c0 - c1 - c2 + c3]
    return [((v * 16 * V[qpc % 6][0]) << (qpc // 6)) >> 5 for v in f]


class Plane:
    def __init__(self, w, h, fill=0):
        self.w, self.h = w, h
        self.p = [fill] * (w * h)

    def __getitem__(self, xy):
        return self.p[xy[1] * self.w + xy[0]]

    def __setitem__(self, xy, v):
        self.p[xy[1] * self.w + xy[0]] = v

    def clamped(self, x, y):
        x = 0 if x < 0 else self.w - 1 if x >= self.w else x
        y = 0 if y < 0 else self.h - 1 if y >= self.h else y
        return self.p[y * self.w + x]


class Frame:
    def __init__(self, mbw, mbh):
        self.mbw, self.mbh = mbw, mbh
        self.y = Plane(16 * mbw, 16 * mbh)
        self.u = Plane(8 * mbw, 8 * mbh)
        self.v = Plane(8 * mbw, 8 * mbh)

    def yuv(self):
        return bytes(self.y.p) + bytes(self.u.p) + bytes(self.v.p)


def _dc_pred(top, left):
    if top is not None and left is not None:
        return (sum(top) + sum(left) + len(top)) // (2 * len(top))
    if top is not None:
        return (sum(top) + len(top) // 2) // len(top)
    if left is not None:
        return (sum(left) + len(left) // 2) // len(left)
    return 128


def _edges(pl, x0, y0, w, h, top_ok, left_ok):
    top = [pl[x0 + i, y0 - 1] for i in range(w)] if top_ok else None
    left = [pl[x0 - 1, y0 + j] for j in range(h)] if left_ok else None
    return top, left


def pred_plane(pl, x0, y0, n, top_ok, left_ok, mode, chroma):
    """16x16 luma (n=16) or 8x8 chroma (n=8) intra prediction -> list[n*n]."""
    top, left = _edges(pl, x0, y0, n, n, top_ok, left_ok)
    if chroma:
        mode = {0: 2, 1: 1, 2: 0, 3: 3}[mode]       # chroma DC/H/V/plane -> luma numbering
    if mode == 0:
        assert top is not None, "V without top"
        return [top[x] for y in range(n) for x in range(n)]
    if mode == 1:
        assert left is not None, "H without left"
        return [left[y] for y in range(n) for x in range(n)]
    if mode == 3:
        assert top is not None and left is not None, "plane without neighbours"
        p = lambda x, y: pl[x0 + x, y0 + y]
        half = n // 2
        H = sum((i + 1) * (p(half + i, -1) - p(half - 2 - i, -1)) for i in range(half))
        Vv = sum((i + 1) * (p(-1, half + i) - p(-1, half - 2 - i)) for i in range(half))
        a = 16 * (p(-1, n - 1) + p(n - 1, -1))
        k = 5 if n == 16 else 34
        sh = 6
        b, c = (k * H + 32) >> sh, (k * Vv + 32) >> sh
        return [clip1((a + b * (x - half + 1) + c * (y - half + 1) + 16) >> 5)
                for y in range(n) for x in range(n)]
    # DC
    if not chroma:
        v = _dc_pred(top, left)
        return [v] * (n * n)
    out = [0] * 64
    for by in range(2):
        for bx in range(2):
            t = top[4 * bx:4 * bx + 4] if top is not None else None
            l = left[4 * by:4 * by + 4] if left is not None else None
            if bx == 1 and by == 0:                 # top preferred
                v = _dc_pred(t, None) if t is not None else _dc_pred(None, l)
            elif bx == 0 and by == 1:               # left preferred
                v = _dc_pred(None, l) if l is not None else _dc_pred(t, None)
            else:
                v = _dc_pred(t, l)
            for y in range(4):
                for x in range(4):
                    out[(4 * by + y) * 8 + 4 * bx + x] = v
    return out


def recon_picture(fp, mbs, ref=None, mbinfo=None):
    """Decode-side reconstruction of one picture. mbinfo: the list filled by
    bitstream.slice_data (coded types); recomputed if None."""
    if mbinfo is None:
        import bitstream
        mbinfo = []
        bitstream.slice_data(bitstream.BitWriter(), fp, mbs, mbinfo=mbinfo)
    fr = Frame(fp.mbw, fp.mbh)
    qp = fp.qp
    for addr, (mb, (coded, _)) in enumerate(zip(mbs, mbinfo)):
        mbx, mby = addr % fp.mbw, addr // fp.mbw
        x0, y0 = 16 * mbx, 16 * mby
        if coded == PSKIP or coded == P16:
            assert ref is not None
            mvx, mvy = mb.mv
            assert mvx % 4 == 0 and mvy % 4 == 0, "integer luma MVs only"
            pred = [ref.y.clamped(x0 + x + mvx // 4, y0 + y + mvy // 4) for y in range(16) for x in range(16)]
            cpred = []
            for src in (ref.u, ref.v):
                cp = []
                xf, yf = mvx & 7, mvy & 7
                for y in range(8):
                    for x in range(8):
                        xi, yi = 8 * mbx + x + (mvx >> 3), 8 * mby + y + (mvy >> 3)
                        A, B = src.clamped(xi, yi), src.clamped(xi + 1, yi)
                        C, D = src.clamped(xi, yi + 1), src.clamped(xi + 1, yi + 1)
                        cp.append(((8 - xf) * (8 - yf) * A + xf * (8 - yf) * B + (8 - xf) * yf * C
                                   + xf * yf * D + 32) >> 6)
                cpred.append(cp)
        cbp = 0 if coded == PSKIP else mb.cbp()
        if coded != PSKIP and (cbp or mb.kind == I16):
            qp = (qp + mb.qp_delta + 52) % 52
        qpc = QPC[qp]
        top_ok, left_ok = mby > 0, mbx > 0
        # ---- luma
        if mb.kind == I16 and coded != PSKIP:
            pred = pred_plane(fr.y, x0, y0, 16, top_ok, left_ok, mb.i16mode, False)
            dcy = luma_dc(mb.dc, qp)
        for b in range(16):
            bx, by = blk_xy(b)
            if mb.kind == I4 and coded != PSKIP:
                top, left = _edges(fr.y, x0 + 4 * bx, y0 + 4 * by, 4, 4,
                                   by > 0 or top_ok, bx > 0 or left_ok)
                m = mb.i4modes[b]
                assert m in (0, 1, 2), "recon models Intra4x4 V/H/DC only"
                if m == 0:
                    assert top is not None
                    bp = [top[x] for y in range(4) for x in range(4)]
                elif m == 1:
                    assert left is not None
                    bp = [left[y] for y in range(4) for x in range(4)]
                else:
                    bp = [_dc_pred(top, left)] * 16
            else:
                bp = [pred[(4 * by + y) * 16 + 4 * bx + x] for y in range(4) for x in range(4)]
            if coded == PSKIP:
                r = [0] * 16
            elif mb.kind == I16:
                lv = mb.luma[b] if cbp & 15 else [0] * 16
                r = idct(dequant(unscan([0] + lv[1:]), qp, dc=dcy[bx + 4 * by]))
            elif cbp >> (b >> 2) & 1:
                r = idct(dequant(unscan(mb.luma[b]), qp))
            else:
                r = [0] * 16
            for y in range(4):
                for x in range(4):
                    fr.y[x0 + 4 * bx + x, y0 + 4 * by + y] = clip1(bp[4 * y + x] + r[4 * y + x])
        # ---- chroma
        for c, pl in enumerate((fr.u, fr.v)):
            if coded in (PSKIP, P16):
                cp = cpred[c]
            else:
                cp = pred_plane(pl, 8 * mbx, 8 * mby, 8, top_ok, left_ok, mb.cmode, True)
            if coded != PSKIP and cbp >> 4:
                dcc = chroma_dc(mb.cdc[c], qpc)
            else:
                dcc = [0] * 4
            for b in range(4):
                bx, by = b & 1, b >> 1
                if coded != PSKIP and cbp >> 4:
                    ac = mb.cac[c][b] if cbp >> 4 == 2 else [0] * 16
                    r = idct(dequant(unscan([0] + ac[1:]), qpc, dc=dcc[b]))
                else:
                    r = [0] * 16
                for y in range(4):
                    for x in range(4):
                        X, Y = 8 * mbx + 4 * bx + x, 8 * mby + 4 * by + y
                        pl[X, Y] = clip1(cp[(4 * by + y) * 8 + 4 * bx + x] + r[4 * y + x])
    return fr
