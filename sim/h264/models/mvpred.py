"""MV prediction for P_L0_16x16 and the P_Skip MV (Phase 6b Track P, P2).

First stab. Its mvp/skip MV drive the mvd and skip flag of the streams of
check_pframes.py, which ffmpeg decodes exactly with every rule hit (the
same rules in bitstream.Picture.mvp/skip_mv are also checked via
check_streams.py, R1). Written from the standard, for the only partition
the core emits (one 16x16 partition, one reference, refIdxL0 = 0):

  8.4.1.3.2 neighbours: A = left MB, B = top MB, C = top-right MB,
    D = top-left MB (for mbPartIdx 0 of a 16x16 partition the neighbouring
    4x4 blocks lie in exactly these MBs, 6.4.11.7). If C is not available
    (outside the picture, or not yet decoded), D is used in its place.
    A neighbour that is not available, or intra, or (B slices only) does
    not use L0, gets mvLXN = (0, 0) and refIdxLXN = -1. With one slice per
    picture "available" means "inside the picture and already decoded".
  8.4.1.3   16x16 has no directional special case (those are 16x8/8x16);
    8.4.1.3.1 median: if B and C (after the C->D substitution) are both
    not available and A is available, B = C = A (mv and refIdx). Then, if
    exactly one of refIdxA/B/C equals refIdxL0 (= 0), mvp = that MV;
    otherwise mvp = component-wise median of mvA, mvB, mvC.
  8.4.1.1   P_Skip: mvL0 = (0, 0) if A or B is not available, or refIdxA
    == 0 and mvA == (0, 0), or refIdxB == 0 and mvB == (0, 0); otherwise
    mvL0 = the 8.4.1.3 prediction for a 16x16 partition with refIdxL0 0.
    ("not available" here is MB availability: an intra A or B is
    available, with refIdx -1, and does not force the zero MV.)

With num_ref_idx_l0_active = 1, refIdx is 0 for every inter MB (P_L0_16x16
and P_Skip alike) and -1 for intra/unavailable, so the per-MB context the
hardware keeps is just {inter, mv}; availability is geometry only.

MVs are in quarter-pel units, as in the bitstream.

`MvContext` mirrors the hardware's neighbour storage: A in registers (MB
n-1's final decision), B/C/D from the S1 context store of the row above
through a 3-entry shift register (entry c+1 is read at the start of MB c;
entry c is overwritten with MB c's own result at its end, so D must be
held in a register, not re-read). `ColMvStore` is the co-located MV store
for the ME candidate (single buffer, read before write per MB address).

    python3 sim/h264/models/mvpred.py     # self-test (seconds)
"""
from collections import namedtuple

Nb = namedtuple("Nb", "avail ref mv")       # avail: bool; ref: 0 or -1; mv: (x, y) quarter-pel
NA = Nb(False, -1, (0, 0))                  # not available
INTRA = Nb(True, -1, (0, 0))                # available, intra (or no L0 prediction)


def nb(avail, inter=False, mv=(0, 0)):
    """Neighbour as 8.4.1.3.2 hands it to 8.4.1.3.1."""
    if not avail:
        return NA
    if not inter:
        return INTRA
    return Nb(True, 0, (int(mv[0]), int(mv[1])))


def median3(a, b, c):
    return max(min(a, b), min(max(a, b), c))


def mvp16(a, b, c, d, rules=None):
    """8.4.1.3 for P_L0_16x16 (refIdxL0 = 0). a, b, c, d: Nb.
    rules (set or None) collects which branches were taken (coverage)."""
    def note(r):
        if rules is not None:
            rules.add(r)
    if not c.avail:                         # 8.4.1.3.2: C -> D
        c = d
        note("C->D")
    if not b.avail and not c.avail and a.avail:
        b = c = a                           # 8.4.1.3.1, first paragraph
        note("BC->A")
    match = [i for i, n in enumerate((a, b, c)) if n.ref == 0]
    if len(match) == 1:
        note("single-" + "ABC"[match[0]])
        return (a, b, c)[match[0]].mv
    note("median" if match else "median-none")
    return (median3(a.mv[0], b.mv[0], c.mv[0]), median3(a.mv[1], b.mv[1], c.mv[1]))


def skip_mv(a, b, c, d, rules=None):
    """8.4.1.1 mvL0 of a P_Skip MB."""
    if not a.avail or not b.avail:
        if rules is not None:
            rules.add("skip0-unavail")
        return (0, 0)
    if (a.ref == 0 and a.mv == (0, 0)) or (b.ref == 0 and b.mv == (0, 0)):
        if rules is not None:
            rules.add("skip0-zero")
        return (0, 0)
    if rules is not None:
        rules.add("skip-mvp")
    return mvp16(a, b, c, d, rules)


class MvContext:
    """Neighbour MV context for one picture, in the hardware's shape.

    Per MB, in raster order:  a, b, c, d = ctx.begin(mbx, mby)
                              ...decide...
                              ctx.end(inter, mv)
    The row store is not cleared between pictures (availability masks the
    stale row-above entries of MB row 0), as in hardware."""

    def __init__(self, mbw, mbh):
        self.mbw, self.mbh = mbw, mbh
        self.row = [(False, (0, 0))] * mbw  # row above: (inter, mv) per MB column
        self.left = (False, (0, 0))
        self.regB = self.regD = None
        self.pos = None
        self.expect = (0, 0)

    def start_frame(self):
        self.expect = (0, 0)
        self.pos = None

    def begin(self, mbx, mby):
        assert (mbx, mby) == self.expect, ("raster order", (mbx, mby), self.expect)
        assert self.pos is None, "end() missing"
        self.pos = (mbx, mby)
        if mbx == 0:                        # row start: B read directly, D unavailable
            self.regB = self.row[0]
            self.regD = None
        else:                               # shift: D <- B, B <- previous C
            self.regD, self.regB = self.regB, self.regC
        self.regC = self.row[mbx + 1] if mbx + 1 < self.mbw else None
        top = mby > 0
        a = nb(mbx > 0, *self.left) if mbx > 0 else NA
        b = nb(top, *self.regB) if top else NA
        c = nb(top and mbx + 1 < self.mbw, *self.regC) if top and self.regC is not None else NA
        d = nb(top and mbx > 0, *self.regD) if top and self.regD is not None else NA
        return a, b, c, d

    def end(self, inter, mv=(0, 0)):
        mbx, mby = self.pos
        e = (bool(inter), tuple(mv) if inter else (0, 0))
        self.row[mbx] = e                   # entry mbx already consumed into regB/regD
        self.left = e
        self.pos = None
        self.expect = (mbx + 1, mby) if mbx + 1 < self.mbw else (0, mby + 1)


class ColMvStore:
    """Co-located MV of the previous picture, one entry per MB address.

    Single buffer: MB n reads entry n (previous picture) at S1 start and
    writes its own result at S1 end; no later MB of the picture reads n.
    Every picture writes every entry (I pictures write 'intra'), so after
    an I picture no co-located candidate exists."""

    def __init__(self, nmb):
        self.e = [(False, (0, 0))] * nmb
        self.read_ok = set()

    def read(self, n):
        self.read_ok.add(n)
        return self.e[n]                    # (inter, mv) quarter-pel

    def write(self, n, inter, mv=(0, 0)):
        assert n in self.read_ok, "read-before-write per MB"
        self.read_ok.discard(n)
        self.e[n] = (bool(inter), tuple(mv) if inter else (0, 0))


# ---------------------------------------------------------------- self-test

def _selftest():
    import random
    import sys
    from pathlib import Path
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import bitstream as bs

    # hand cases (quarter-pel)
    A, B, C, D = nb(True, True, (4, 8)), nb(True, True, (12, -4)), nb(True, True, (-8, 0)), nb(True, True, (40, 40))
    assert mvp16(A, B, C, D) == (4, 0)                      # median
    assert mvp16(A, INTRA, INTRA, D) == (4, 8)              # only A has refIdx 0
    assert mvp16(INTRA, B, NA, D) == (12, 0)                # C->D, median(0, 12, 40) / (0, -4, 40)
    assert mvp16(A, NA, NA, NA) == (4, 8)                   # B, C unavailable: B = C = A
    assert mvp16(INTRA, NA, NA, NA) == (0, 0)
    assert mvp16(NA, B, C, D) == (0, 0)                     # A unavailable counts as (0, 0), refIdx -1
    assert skip_mv(NA, B, C, D) == (0, 0)
    assert skip_mv(A, NA, C, D) == (0, 0)
    assert skip_mv(nb(True, True, (0, 0)), B, C, D) == (0, 0)
    assert skip_mv(INTRA, B, C, D) == mvp16(INTRA, B, C, D)    # intra A is available
    assert skip_mv(A, B, C, D) == (4, 0)

    # random pictures: MvContext + mvp16/skip_mv == bitstream.Picture
    r = random.Random(7)
    rules = set()
    for trial in range(300):
        mbw, mbh = r.randint(1, 5), r.randint(1, 4)
        pic = bs.Picture(mbw, mbh)
        ctx = MvContext(mbw, mbh)
        ctx.start_frame()
        for mby in range(mbh):
            for mbx in range(mbw):
                a, b, c, d = ctx.begin(mbx, mby)
                assert mvp16(a, b, c, d, rules) == pic.mvp(mbx, mby), (trial, mbx, mby)
                assert skip_mv(a, b, c, d, rules) == pic.skip_mv(mbx, mby), (trial, mbx, mby)
                inter = r.random() < 0.75
                mv = (4 * r.choice((0, 0, 1, -1, r.randint(-32, 32))), 4 * r.choice((0, 0, 1, -1, r.randint(-16, 16))))
                ctx.end(inter, mv)
                pic.ctx[(mbx, mby)] = bs.Ctx(kind=bs.P16 if inter else bs.I4, mv=mv if inter else (0, 0),
                                             ref=0 if inter else -1)
    need = {"C->D", "BC->A", "median", "skip0-unavail", "skip0-zero", "skip-mvp"}
    assert need <= rules, need - rules
    assert any(x.startswith("single") for x in rules)

    cs = ColMvStore(4)
    assert cs.read(2) == (False, (0, 0))
    cs.write(2, True, (8, -4))
    assert cs.read(2) == (True, (8, -4))
    print("mvpred self-test ok; rules covered:", sorted(rules))


if __name__ == "__main__":
    _selftest()
