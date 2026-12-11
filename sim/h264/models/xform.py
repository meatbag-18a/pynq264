"""Reference model of the S2 transform loop (Phase 6b R2, docs/h264-core.md S2).

Bit-exact model for rtl/h264/s2/: forward 4x4 integer transform, encoder
quantisation, decoder-side scaling (dequantisation), inverse transform and
reconstruction, plus the Intra 16x16 luma DC (4x4 Hadamard) and chroma DC
(2x2) paths.

Decoder side (normative; this is what conformance depends on), written from
the standard with flat scaling matrices (weightScale = 16), 8-bit 4:2:0:
  * 8.5.12.1 scaling: LevelScale4x4 = 16 * v(qP % 6, position); for qP >= 24
    d = (c * LS) << (qP/6 - 4), else (c * LS + 2^(3 - qP/6)) >> (4 - qP/6);
  * 8.5.10 luma DC: f = H c H; qP >= 36: (f * LS(qP%6,0,0)) << (qP/6 - 6),
    else (f * LS + 2^(5 - qP/6)) >> (6 - qP/6);
  * 8.5.11 chroma DC (ChromaArrayType 1): f = [1 1;1 -1] c [1 1;1 -1],
    dcC = ((f * LS(qPc%6,0,0)) << (qPc/6)) >> 5;
  * 8.5.12.2 inverse transform, r = (h + 32) >> 6; 8.5.14 u = Clip1(p + r);
  * QPc from Table 8-15 (chroma_qp_index_offset = 0).
The whole qP range 0..51 is covered literally (qP/6 = 8 for QP 48-51, the
case the old core lacked: HH-7).

Encoder side (not normative; the usual choices, as x264/JM):
  * W = Cf X Cf^T; quantisation |Z| = (|W| * MF + f) >> qbits,
    qbits = 15 + QP/6, f = 2^qbits/3 (intra) or 2^qbits/6 (inter), integer;
  * luma DC: Y = (H W_D H + 1) >> 1 (arithmetic), |Z| = (|Y| MF0 + 2f) >> (qbits+1);
  * chroma DC: Y = H2 W_D H2, |Z| = (|Y| MF0 + 2f) >> (qbits+1);
  * every level is clamped to +-LEVEL_MAX = 2063, the largest magnitude Baseline
    CAVLC can code in any position (level_prefix <= 15: levelCode <= 30 +
    4095 with suffixLength 0). Without it the I16 DC at QP <= 5 and the
    chroma DC at QP <= 2 can exceed what the bitstream can carry.

Layout conventions (shared with the RTL and its bench):
  * a 4x4 block is a raster list of 16, index x + 4*y (row y, column x);
  * luma blocks are indexed by luma4x4BlkIdx 0..15, Cb blocks 16..19, Cr
    20..23 (chroma4x4BlkIdx + 16 / + 20);
  * the luma DC matrix is raster by block position: element x + 4*y belongs
    to the block at (x, y) in 4x4-block units (blk_xy below);
  * chroma DC is raster 2x2, element b belongs to chroma4x4BlkIdx b.
"""

MF = [[13107, 5243, 8066], [11916, 4660, 7490], [10082, 4194, 6554],
      [9362, 3647, 5825], [8192, 3355, 5243], [7282, 2893, 4559]]
V = [[10, 16, 13], [11, 18, 14], [13, 20, 16], [14, 23, 18], [16, 25, 20], [18, 29, 23]]
QPC = list(range(30)) + [29, 30, 31, 32, 32, 33, 34, 34, 35, 35, 36, 36, 37, 37, 37, 38, 38,
                         38, 39, 39, 39, 39]
LEVEL_MAX = 2063

LUMA_DC_BLK, CB_DC_BLK, CR_DC_BLK = 24, 25, 26


def blk_xy(b):
    """luma4x4BlkIdx -> (x, y) in 4x4-block units (6.4.3)."""
    return ((b >> 2) & 1) * 2 + (b & 1), (b >> 3) * 2 + ((b >> 1) & 1)


def pos_class(i):
    """raster index -> 0 (x, y both even), 1 (both odd), 2 (otherwise)."""
    x, y = i & 3, i >> 2
    if x % 2 == 0 and y % 2 == 0:
        return 0
    if x % 2 and y % 2:
        return 1
    return 2


def clip1(v):
    return 0 if v < 0 else 255 if v > 255 else v


def qp_of(blk, qpy):
    """effective qP of a block: QPy for luma, QPc (Table 8-15) for chroma."""
    return QPC[qpy] if blk >= 16 else qpy


# ---------------------------------------------------------------- encoder side

def fwd4x4(x):
    """W = Cf X Cf^T, raster in, raster out."""
    def t(a, b, c, d):
        return a + b + c + d, 2 * a + b - c - 2 * d, a - b - c + d, a - 2 * b + 2 * c - d
    rows = [t(*x[4 * y:4 * y + 4]) for y in range(4)]
    w = [0] * 16
    for c in range(4):
        col = t(rows[0][c], rows[1][c], rows[2][c], rows[3][c])
        for y in range(4):
            w[4 * y + c] = col[y]
    return w


def rounding(qbits, inter):
    return (1 << qbits) // (6 if inter else 3)


def _q(w, mf, qbits, f):
    z = (abs(w) * mf + f) >> qbits
    z = min(z, LEVEL_MAX)
    return -z if w < 0 else z


def quant4x4(w, qp, inter, skip_dc=False):
    qbits = 15 + qp // 6
    f = rounding(qbits, inter)
    z = [_q(w[i], MF[qp % 6][pos_class(i)], qbits, f) for i in range(16)]
    if skip_dc:
        z[0] = 0
    return z


def hadamard4(m):
    """H m H for a raster 4x4 (H symmetric, rows 1 1 1 1 / 1 1 -1 -1 / 1 -1 -1 1 / 1 -1 1 -1)."""
    H = [[1, 1, 1, 1], [1, 1, -1, -1], [1, -1, -1, 1], [1, -1, 1, -1]]
    t = [[sum(H[i][k] * m[4 * k + j] for k in range(4)) for j in range(4)] for i in range(4)]
    return [sum(t[i][k] * H[k][j] for k in range(4)) for i in range(4) for j in range(4)]


def luma_dc_fwd(wdc):
    return [(v + 1) >> 1 for v in hadamard4(wdc)]


def quant_dc(y, qp, inter, n):
    qbits = 15 + qp // 6
    f2 = 2 * rounding(qbits, inter)
    return [_q(y[i], MF[qp % 6][0], qbits + 1, f2) for i in range(n)]


def hadamard2(c):
    c0, c1, c2, c3 = c
    return [c0 + c1 + c2 + c3, c0 - c1 + c2 - c3, c0 + c1 - c2 - c3, c0 - c1 - c2 + c3]


# ---------------------------------------------------------------- decoder side

class RangeStats:
    """Largest magnitudes seen in the decode path (8.5.12: conforming streams
    keep d, f, g, h within 16 bits signed)."""

    def __init__(self):
        self.max = {}
        self.over16 = 0

    def see(self, name, vals):
        m = max(abs(v) for v in vals)
        if m > self.max.get(name, 0):
            self.max[name] = m
        if any(v < -32768 or v > 32767 for v in vals):
            self.over16 += 1


STATS = RangeStats()


def dequant4x4(c, qp):
    """8.5.12.1, flat scaling, raster c -> raster d."""
    q6, m = qp // 6, qp % 6
    d = []
    for i in range(16):
        ls = 16 * V[m][pos_class(i)]
        if qp >= 24:
            d.append((c[i] * ls) << (q6 - 4))
        else:
            d.append((c[i] * ls + (1 << (3 - q6))) >> (4 - q6))
    return d


def luma_dc_dequant(c, qp):
    """8.5.10: raster levels c -> dcY (raster by block position)."""
    f = hadamard4(c)
    q6, ls = qp // 6, 16 * V[qp % 6][0]
    if qp >= 36:
        return [(v * ls) << (q6 - 6) for v in f]
    return [(v * ls + (1 << (5 - q6))) >> (6 - q6) for v in f]


def chroma_dc_dequant(c, qpc):
    """8.5.11.2 (ChromaArrayType 1): raster 2x2 levels -> dcC by chroma4x4BlkIdx."""
    ls = 16 * V[qpc % 6][0]
    return [((v * ls) << (qpc // 6)) >> 5 for v in hadamard2(c)]


def idct4x4(d):
    """8.5.12.2: raster d -> raster residual r."""
    def t(a0, a1, a2, a3):
        e0, e1 = a0 + a2, a0 - a2
        e2, e3 = (a1 >> 1) - a3, a1 + (a3 >> 1)
        return e0 + e3, e1 + e2, e1 - e2, e0 - e3
    STATS.see("d", d)
    f = []
    for y in range(4):
        f += t(*d[4 * y:4 * y + 4])
    STATS.see("f", f)
    h = [0] * 16
    for x in range(4):
        col = t(f[x], f[4 + x], f[8 + x], f[12 + x])
        for y in range(4):
            h[4 * y + x] = col[y]
    STATS.see("h", h)
    return [(v + 32) >> 6 for v in h]


def recon4x4(pred, r):
    return [clip1(p + v) for p, v in zip(pred, r)]


# ---------------------------------------------------------------- block / MB level

def ac_block(src, pred, qp, inter):
    """A 4x4 block with its own DC (I4x4, inter luma): levels, tc, recon."""
    x = [s - p for s, p in zip(src, pred)]
    z = quant4x4(fwd4x4(x), qp, inter)
    rec = recon4x4(pred, idct4x4(dequant4x4(z, qp)))
    return z, sum(1 for v in z if v), rec


def encode_mb(blocks, qpy, i16, inter):
    """Model of S2 for one MB.

    blocks: dict blk -> (src16, pred16) for some of the 24 blocks (all 16
    luma blocks if i16; the 4 blocks of a chroma component if any of them).
    Returns dict out_blk -> dict(levels=raster list, tc=int, recon=raster or
    None). out_blk 0..23 are the 4x4 blocks (for I16 luma and chroma, the
    AC levels with levels[0] = 0), 24 the luma DC (raster by block position,
    16), 25/26 the Cb/Cr DC (raster 2x2, 4)."""
    out = {}
    w = {}
    for b, (src, pred) in blocks.items():
        w[b] = fwd4x4([s - p for s, p in zip(src, pred)])
    # luma
    luma = [b for b in blocks if b < 16]
    if i16:
        assert sorted(luma) == list(range(16)), "I16 needs all 16 luma blocks"
        wdc = [0] * 16
        for b in range(16):
            bx, by = blk_xy(b)
            wdc[bx + 4 * by] = w[b][0]
        zdc = quant_dc(luma_dc_fwd(wdc), qpy, inter, 16)
        out[LUMA_DC_BLK] = dict(levels=zdc, tc=sum(1 for v in zdc if v), recon=None)
        dcy = luma_dc_dequant(zdc, qpy)
    for b in luma:
        src, pred = blocks[b]
        if i16:
            z = quant4x4(w[b], qpy, inter, skip_dc=True)
            bx, by = blk_xy(b)
            d = dequant4x4(z, qpy)
            d[0] = dcy[bx + 4 * by]
        else:
            z = quant4x4(w[b], qpy, inter)
            d = dequant4x4(z, qpy)
        out[b] = dict(levels=z, tc=sum(1 for v in z if v), recon=recon4x4(pred, idct4x4(d)))
    # chroma: DC always separate
    qpc = QPC[qpy]
    for comp, base in ((0, 16), (1, 20)):
        cb = [b for b in blocks if base <= b < base + 4]
        if not cb:
            continue
        assert sorted(cb) == list(range(base, base + 4)), "chroma needs all 4 blocks of a component"
        zdc = quant_dc(hadamard2([w[base + k][0] for k in range(4)]), qpc, inter, 4)
        out[CB_DC_BLK + comp] = dict(levels=zdc, tc=sum(1 for v in zdc if v), recon=None)
        dcc = chroma_dc_dequant(zdc, qpc)
        for k in range(4):
            b = base + k
            src, pred = blocks[b]
            z = quant4x4(w[b], qpc, inter, skip_dc=True)
            d = dequant4x4(z, qpc)
            d[0] = dcc[k]
            out[b] = dict(levels=z, tc=sum(1 for v in z if v), recon=recon4x4(pred, idct4x4(d)))
    return out


# ---------------------------------------------------------------- self-test

def _selftest():
    import random
    r = random.Random(1)
    # the shortcut forms the RTL uses agree with the literal formulas
    for qp in range(52):
        q6, m = qp // 6, qp % 6
        for c in range(-2100, 2100, 7):
            for i in range(16):
                assert dequant4x4([c] * 16, qp)[i] == (c * V[m][pos_class(i)]) << q6
            x = c * 16 * V[m][0]
            lit = luma_dc_dequant([c] + [0] * 15, qp)[0]
            short = (c * V[m][0]) << (q6 - 2) if q6 >= 2 else (c * V[m][0] + (1 << (1 - q6))) >> (2 - q6)
            assert lit == short, (qp, c)
            lit = chroma_dc_dequant([c, 0, 0, 0], qp)[0]
            assert lit == ((c * V[m][0]) << q6) >> 1, (qp, c)
            del x
    # round trip: flat residual at QP 0 comes back closely
    src = [r.randint(0, 255) for _ in range(16)]
    pred = [r.randint(0, 255) for _ in range(16)]
    z, tc, rec = ac_block(src, pred, 0, False)
    assert max(abs(a - b) for a, b in zip(rec, src)) <= 1, (rec, src)
    print("xform model self-test ok")


if __name__ == "__main__":
    _selftest()
