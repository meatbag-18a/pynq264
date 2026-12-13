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

Coarse search (study for PLAN.md "Later TODOs (quality)", task Q1;
docs/todo-q1-coarse-me.md): MeParams.gmv / ring / probe / psad / dec4 /
full add candidates after the co-located one (see coarse_candidates). All
off by default, which is the search above, unchanged. The per-sequence
state (CoarseState) hangs on the ColMvStore object.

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
    # coarse search (study, docs/todo-q1-coarse-me.md); all off = the search above
    gmv: object = False             # dominant non-zero MV of the previous P picture (1 candidate):
                                    # True / "hist" = histogram maximum, "vote" = majority vote
    ring: tuple = ()                # fixed offsets (integer pel) around ring_centre (1 candidate each)
    ring_centre: str = "mvp"        # "mvp" or "zero"
    probe: int = 0                  # rotating full-range probes per MB (1 candidate each)
    probe_all: bool = False         # probes on every integer MV (65 x 33, for odd-MV mode) instead of the even ones
    vote_sat: int = 0               # the vote's count saturates at this value (0: no limit)
    probe_step1: bool = False       # the probe counters step by (1, 1) instead of (10, 5) / (23, 5)
    zc: bool = False                # slot sharing, no extra evaluation (needs gmv, probe = 1): gmv takes
                                    # the co-located slot when the MB has no co-located MV (rounded, clipped
                                    # and de-duplicated there; if it survives, the first ring point is not
                                    # evaluated); the probe takes the place of the last ring point and is
                                    # dropped (not clipped) outside the area
    zc_slots: tuple = ()            # zc: (ring index the probe takes, ring index dropped for gmv);
                                    # () = ZC_SLOTS of the pattern, else (last, first)
    late: bool = False              # probe / psad candidates are evaluated after the refinement (they
                                    # can win, but the ring is never centred on one)
    psad: int = 0                   # rotating probes with a partial SAD (4 rows per read); best -> 1 candidate
    psad_q: tuple = (1,)            # row groups (rows 4q..4q+3) of the partial SAD: one window read each
    dec4: bool = False              # 4:1 decimated full pre-search (step 4); best -> 1 candidate
    full: bool = False              # oracle: full-SAD search of every even MV; best -> 1 candidate

    @property
    def coarse(self):
        return bool(self.gmv or self.ring or self.probe or self.psad or self.dec4 or self.full or self.zc)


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


def candidates(skip, mvp, nbs, col, area, p, extra=()):
    """Ordered, de-duplicated integer-pel candidates. skip/mvp: quarter-pel;
    nbs: (a, b, c) mvpred.Nb; col: (inter, mv quarter-pel) or None.
    extra: coarse-search candidates (integer pel), appended after the
    others, rounded and clipped the same way but NOT de-duplicated (a
    repeated MV costs a slot and changes nothing: strictly lower wins)."""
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
    for x, y in extra:
        if p.even_only:
            x, y = to_even(x), to_even(y)
        out.append((min(max(x, area[0]), area[1]), min(max(y, area[2]), area[3])))
    return out


# ---------------------------------------------------------------- coarse search (study)

PROBE_NX, PROBE_NY = 33, 17         # even MVs of +-32 x +-16; coprime, so the pair of counters visits all 561
PROBE_AX, PROBE_AY = 10, 5          # counter increments (coprime with 33 and 17)


class CoarseState:
    """Per-sequence state of the coarse-search options.

    gmv: the dominant non-zero MV (integer pel) of the last finished P
      picture, None if it had none. Kept over I pictures. Two estimators:
      "hist": a histogram of the P16 MVs and a running maximum: an
        increment that makes a bin strictly larger than the largest so far
        makes that MV the dominant one (no scan at the end of the picture);
      "vote": the Boyer-Moore majority vote, two registers and no memory:
        an MV equal to the held one counts up; another counts down, or
        replaces it when the count is 0. It is the majority MV if one
        exists, else some frequent recent MV.
    probe counters (px, py): MV (2 px - 32, 2 py - 16); advance by
      (PROBE_AX, PROBE_AY) mod (33, 17) per probe, free running over the
      P MBs of the sequence.
    """

    def __init__(self):
        self.gmv = None
        self.hist = {}
        self.run_best = None
        self.run_max = 0
        self.vote = None
        self.vote_n = 0
        self.vote_sat = 0
        self.px = self.py = 0
        self.mbn = 0                        # P MBs so far (zc: alternating slots)
        self.ref_y = self.src_y = None      # numpy luma of the current P picture (pre-search options)
        self.ref_d = self.src_d = None      # 4x4 means (dec4)

    def start_p(self, src, ref, p):
        self.hist, self.run_best, self.run_max = {}, None, 0
        self.vote, self.vote_n = None, 0
        self.vote_sat = p.vote_sat
        if p.psad or p.dec4 or p.full:
            import numpy as np
            self.ref_y = np.array(ref.y.p, dtype=np.int32).reshape(ref.y.h, ref.y.w)
            self.src_y = np.array(src.y.p, dtype=np.int32).reshape(src.y.h, src.y.w)
            if p.dec4:
                dec = lambda a: (a.reshape(a.shape[0] // 4, 4, a.shape[1] // 4, 4).sum(axis=(1, 3)) + 8) >> 4
                self.ref_d, self.src_d = dec(self.ref_y), dec(self.src_y)

    def note_mv(self, mvq):
        """An inter MB's final MV (quarter-pel), in coding order."""
        mv = (mvq[0] >> 2, mvq[1] >> 2)
        if mv == (0, 0):
            return
        n = self.hist[mv] = self.hist.get(mv, 0) + 1
        if n > self.run_max:
            self.run_max, self.run_best = n, mv
        if self.vote_n == 0:
            self.vote, self.vote_n = mv, 1
        elif mv == self.vote:
            if not self.vote_sat or self.vote_n < self.vote_sat:
                self.vote_n += 1
        else:
            self.vote_n -= 1

    def end_p(self, p):
        self.gmv = self.vote if p.gmv == "vote" else self.run_best

    def next_probe(self, every=False, step1=False):
        if every:                   # all integer MVs: counters mod 65 and 33 (coprime), steps 23 and 5 (or 1 and 1)
            mv = (self.px - 32, self.py - 16)
            self.px = (self.px + (1 if step1 else 23)) % 65
            self.py = (self.py + (1 if step1 else 5)) % 33
            return mv
        mv = (2 * self.px - 32, 2 * self.py - 16)
        self.px = (self.px + (1 if step1 else PROBE_AX)) % PROBE_NX
        self.py = (self.py + (1 if step1 else PROBE_AY)) % PROBE_NY
        return mv


# The scheme built in the RTL (p_me / p_s1 COARSE = 1, p_coarse.v). With odd
# MVs (ODD_MV = 1) also probe_all=True (p_coarse ALL = 1).
COARSE_RTL = dict(zc=True, gmv="vote", probe=1, vote_sat=63, probe_step1=True)
COARSE_V1 = dict(gmv="vote", probe=1, late=True)        # the first built scheme (two extra evaluations)


def coarse_state(colmv):
    st = getattr(colmv, "coarse", None)
    if st is None:
        st = colmv.coarse = CoarseState()
    return st


def clip_mv(mv, area, p):
    x, y = mv
    if p.even_only:
        x, y = to_even(x), to_even(y)
    return min(max(x, area[0]), area[1]), min(max(y, area[2]), area[3])


def coarse_candidates(st, src, mbx, mby, mvp, area, p, dec, col_inter=False):
    """The extra candidates of one MB (integer pel, before even/clip), in
    the order gmv, ring, probes, psad, dec4, full: (early, late) lists.
    Early ones follow the co-located candidate; late ones (probe / psad
    with p.late) are evaluated after the refinement. dec.pre_reads counts
    the window reads of the pre-search options (1 SAD-unit cycle each)."""
    out, late = [], []
    x0, y0 = 16 * mbx, 16 * mby
    if p.zc:
        if st.gmv is not None and not col_inter:
            out.append(st.gmv)
        late.append(st.next_probe(p.probe_all, p.probe_step1))
        return out, late
    if p.gmv and st.gmv is not None:
        out.append(st.gmv)
    if p.ring:
        cx, cy = (mvp[0] >> 2, mvp[1] >> 2) if p.ring_centre == "mvp" else (0, 0)
        out += [(cx + dx, cy + dy) for dx, dy in p.ring]
    for _ in range(p.probe):
        (late if p.late else out).append(st.next_probe(p.probe_all))
    if p.psad:
        best = None
        for _ in range(p.psad):
            mv = clip_mv(st.next_probe(), area, p)
            sad = 0
            for q in p.psad_q:
                a = st.src_y[y0 + 4 * q:y0 + 4 * q + 4, x0:x0 + 16]
                b = st.ref_y[y0 + mv[1] + 4 * q:y0 + mv[1] + 4 * q + 4, x0 + mv[0]:x0 + mv[0] + 16]
                sad += int(abs(a - b).sum())
                dec.pre_reads += 1
            if best is None or sad < best[1]:
                best = (mv, sad)
        (late if p.late else out).append(best[0])
    if p.dec4:
        # 4x4-mean pictures, MVs that are multiples of 4, zero first (it wins ties), then raster
        a = st.src_d[4 * mby:4 * mby + 4, 4 * mbx:4 * mbx + 4]
        best = None
        pts = [(0, 0)] + [(dx, dy) for dy in range(-p.range_y, p.range_y + 1, 4)
                          for dx in range(-p.range_x, p.range_x + 1, 4) if (dx, dy) != (0, 0)]
        for mv in pts:
            if not in_area(mv, area):
                continue
            b = st.ref_d[4 * mby + mv[1] // 4:4 * mby + mv[1] // 4 + 4, 4 * mbx + mv[0] // 4:4 * mbx + mv[0] // 4 + 4]
            sad = int(abs(a - b).sum())
            dec.pre_dec += 1
            if best is None or sad < best[1]:
                best = (mv, sad)
        out.append(best[0])
    if p.full:
        a = st.src_y[y0:y0 + 16, x0:x0 + 16]
        best = None
        for dy in range(area[2], area[3] + 1, 2):
            for dx in range(area[0], area[1] + 1, 2):
                sad = int(abs(a - st.ref_y[y0 + dy:y0 + dy + 16, x0 + dx:x0 + dx + 16]).sum())
                if best is None or sad < best[1]:
                    best = ((dx, dy), sad)
        out.append(best[0])
    return out, late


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


# zc (slot sharing): the two ring points given up, as indices into the
# pattern: (the probe's slot, the point dropped when gmv is evaluated) in
# even P MBs, swapped in odd ones. Default: the last and the first point.
# The crosses give up +-1 points and keep their +-2 points (the reach):
# c1c2 (0, 1) and (0, -1), r1c2 (1, 1) and (-1, -1).
ZC_SLOTS = {"c1c2": (6, 1), "r1c2": (10, 1)}


def zc_slots(p, n, mbn):
    """(probe slot, slot dropped for gmv) of the mbn-th P MB: the two slots
    swap from MB to MB, so no ring point is missing in every MB. A 4-tuple
    in p.zc_slots gives the even and the odd MBs' pairs (study)."""
    sl = p.zc_slots or ZC_SLOTS.get(p.pattern, (n - 1, 0))
    if len(sl) == 4:
        return sl[2:] if mbn % 2 else sl[:2]
    return (sl[1], sl[0]) if mbn % 2 else sl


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
    pre_reads: int = 0              # coarse pre-search: partial-SAD window reads (1 cycle each)
    pre_dec: int = 0                # coarse pre-search: decimated positions (dec4)
    xc_early: tuple = ()            # coarse candidates after the co-located one (integer pel, raw)
    xc_late: tuple = ()             # ... evaluated after the refinement
    xc_alt: int = 0                 # zc: the probe / gmv slots are swapped in this MB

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


def decide_p_mb(src, rec, win, mbx, mby, qp, nbs, col, left_dec, top_dec, p=MeParams(), stats=None,
                coarse=None):
    """S1 for one MB of a P picture. nbs = (a, b, c, d) from MvContext;
    col: ColMvStore entry; left_dec/top_dec: decisions of the left/top MB
    (PDecision or intra.Decision) or None outside the picture. coarse:
    CoarseState, needed iff p.coarse."""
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

    extra, late = coarse_candidates(coarse, src, mbx, mby, mvp, area, p, dec,
                                    bool(p.use_col and col is not None and col[0])) if p.coarse else ((), ())
    dec.xc_early, dec.xc_late = tuple(extra), tuple(late)
    gmv_used = False
    if p.zc:        # gmv in the co-located slot: rounded, clipped and de-duplicated like it
        cands = candidates(skq, mvp, (a, b, c), (True, (4 * extra[0][0], 4 * extra[0][1])) if extra else col, area, p)
        gmv_used = bool(extra) and len(cands) > len(candidates(skq, mvp, (a, b, c), None, area, p))
    else:
        cands = candidates(skq, mvp, (a, b, c), col, area, p, extra)
    for mv in cands:
        cost = evaluate(mv)
        if best is None or cost < best[1]:
            best = (mv, cost)
    for k, pattern in enumerate(refine_passes(p)):
        centre = best[0]
        pts = [(centre[0] + dx, centre[1] + dy) for dx, dy in pattern]
        if p.zc and k == 0:     # the probe in a ring slot; one more point is dropped if gmv was evaluated
            dec.xc_alt = coarse.mbn % 2
            ps, gs = zc_slots(p, len(pts), coarse.mbn)
            coarse.mbn += 1
            pts[ps] = late[0]
            if gmv_used:
                del pts[gs]
        for mv in pts:
            if not in_area(mv, area):
                continue
            cost = evaluate(mv)
            if cost < best[1]:
                best = (mv, cost)
    for mv in (() if p.zc else late):
        mv = clip_mv(mv, area, p)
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
    coarse = None
    if p.coarse:
        coarse = coarse_state(colmv)
        coarse.start_p(src, ref, p)
    for mby in range(mbh):
        for mbx in range(mbw):
            n = mby * mbw + mbx
            nbs = mvctx.begin(mbx, mby)
            col = colmv.read(n)
            win_begin(mbx, mby)
            d = decide_p_mb(src, rec, win, mbx, mby, qp, nbs, col,
                            decs.get((mbx - 1, mby)), decs.get((mbx, mby - 1)), p, stats, coarse)
            win.end()
            decs[(mbx, mby)] = d
            inter = d.kind == bs.P16
            mvctx.end(inter, d.mv)
            colmv.write(n, inter, d.mv)
            if inter:
                if coarse:
                    coarse.note_mv(d.mv)
                mbs.append(encode_p_mb_s2(src, ref, rec, mbx, mby, d.mv, qp))
            else:
                mbs.append(intra.mb_record(intra.encode_mb_s2(src, rec, mbx, mby, d.intra, qp)))
    if coarse:
        coarse.end_p(p)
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
    # coarse-search options (study): the stream still decodes to the reconstruction, and
    # the probe counters visit every even MV of the range exactly once per 561 probes
    cs = CoarseState()
    assert len({cs.next_probe() for _ in range(PROBE_NX * PROBE_NY)}) == PROBE_NX * PROBE_NY
    assert candidates((0, 0), (0, 0), (mvpred.NA,) * 3, None, area, p, [(-7, 5), (40, 2), (0, 0)]) == \
        [(0, 0), (0, 4), (32, 2), (0, 0)]
    pc = MeParams(gmv=True, ring=((8, 0), (0, 8)), probe=2, psad=4, dec4=True, full=True)
    for f, (dx, dy) in enumerate(((10, 6), (10, 6), (10, 6)), start=4):
        src = _shift(src, dx, dy, r)
        fp = bs.FrameParams(mbw, mbh, "P", False, f, 0, qp)
        if f == 6:
            pc = MeParams(gmv="vote", probe=1, late=True)
        mbs, rec_new, decs = encode_p_frame(src, rec, qp, mvctx, colmv, pc, stats)
        for n, d in decs.items():
            assert all(in_area(e[0], search_area(*n, mbw, mbh, pc)) for e in d.evals)
        info = []
        bs.slice_rbsp(fp, mbs, mbinfo=info)
        assert recon.recon_picture(fp, mbs, ref=_to_recon_frame(rec), mbinfo=info).yuv() == rec_new.yuv()
        rec = rec_new
    print("me self-test ok; P-MB decisions:", stats)


if __name__ == "__main__":
    _selftest()
