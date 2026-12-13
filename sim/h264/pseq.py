"""Model P-picture sequences for the Track P RTL benches (Phase 6b, P3/P4).

p_sequence() encodes synthetic content (check_pframes.content) with the
model encoder (me.encode_i_frame / encode_p_frame, IDR every 10) and
returns, for every P picture, what S1 sees per MB: the p_mvpred outputs
(A/B/C/D neighbours, mvp, skip MV, co-located entry) and the model's
decision (me.PDecision with the evaluated (mv, sad, cost) list in SAD-unit
order, intra decision and costs), plus the source and reference pictures.
"""
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "models"))
import check_pframes as cp  # noqa: E402
import me  # noqa: E402
import mvpred  # noqa: E402

IDR_INTERVAL = 10


class RecCol(mvpred.ColMvStore):
    def read(self, n):
        e = super().read(n)
        self.log.append(e)
        return e


RING_PATTERN = {1: "r1", 2: "c1c2", 3: "r1c2"}      # p_me RING -> me.PATTERNS name


def odd_of(top, env, odd="ODD", ring="RING"):
    """me.PATTERNS name of the DUT's odd-MV search ("" = the even v1 search),
    from its toplevel parameters (cocotb.top, available when the test module
    is imported). The environment variable `env`, if set, must agree."""
    o = int(getattr(top, odd).value)
    pat = RING_PATTERN[int(getattr(top, ring).value)] if o else ""
    e = os.environ.get(env)
    if e is not None and e != pat:
        raise ValueError(f"{env}={e!r} but the DUT has {odd}={o} -> pattern {pat!r}")
    return pat


def coarse_of(dut, name="COARSE", odd=""):
    """(MeParams, CoarseState) of a DUT: the state is None unless the
    toplevel parameter `name` is 1 (the coarse search built in the RTL,
    me.COARSE_RTL); odd: the me.PATTERNS name of an odd-MV DUT (the probe
    then covers every integer MV). The state must live as long as the DUT
    runs without a reset: pass it to every p_sequence call."""
    import dataclasses
    try:
        on = int(getattr(dut, name).value)
    except AttributeError:
        on = 0
    p = me.MeParams(even_only=False, pattern=odd) if odd else me.MeParams()
    if not on:
        return p, None
    return dataclasses.replace(p, probe_all=bool(odd), **me.COARSE_RTL), me.CoarseState()


def probe_pan(mbw, mbh, min_len=8, every=False):
    """A pan the coarse search finds and the plain search does not, for a
    DUT just out of reset: (v, n) with the content moving by v per picture,
    so that the probe of the n-th P MB after the reset (MB n of the first P
    picture) is exactly the MV -v, inside that MB's search area, n in the
    middle of the picture (MBs before it get the MV only as the gmv
    candidate of later pictures)."""
    st, p = me.CoarseState(), me.MeParams()
    for n in range(mbw * mbh):
        mv = st.next_probe(every, me.COARSE_RTL.get("probe_step1", False))       # every: the odd-MV DUT's probe (all integer MVs)
        if n >= mbw + 1 and max(abs(mv[0]), abs(mv[1])) >= min_len and \
                me.in_area(mv, me.search_area(n % mbw, n // mbw, mbw, mbh, p)) and \
                (not every or me.in_area(mv, me.search_area(1, 0, mbw, mbh, p))):    # usable in the top row too
            return (-mv[0], -mv[1]), n
    raise ValueError("no probe pan for %dx%d" % (mbw, mbh))


def coarse_mvs(decs_of_pictures, v):
    """Number of P16 decisions with the MV -v per P picture (lists of PDecision)."""
    want = (-4 * v[0], -4 * v[1])
    return [sum(1 for d in decs if d.kind == "P16" and tuple(d.mv) == want) for decs in decs_of_pictures]


def p_sequence(kind, r, mbw, mbh, n, qp, kw=None, p=None, with_i=False, coarse=None):
    """-> list of dict(type="P", src, ref, rec, qp, mbs=[dict(mbx, mby, nbs, col, mvp, skip, dec)])
    for the P pictures of an n-picture sequence; with_i: also
    dict(type="I", src, rec, qp, mbw, mbh) for the I pictures, in order.
    coarse: the me.CoarseState to continue (coarse-search options)."""
    p = p or me.MeParams()
    mvctx, colmv = cp.RecMvContext(mbw, mbh), RecCol(mbw * mbh)
    if coarse is not None:
        colmv.coarse = coarse
    out, ref = [], None
    for i, src in enumerate(cp.content(kind, r, mbw, mbh, n, **(kw or {}))):
        colmv.log = []
        if i % IDR_INTERVAL == 0:
            _, ref = me.encode_i_frame(src, qp, mvctx, colmv)
            if with_i:
                out.append(dict(type="I", src=src, rec=ref, qp=qp, mbw=mbw, mbh=mbh))
            continue
        _, rec, decs = me.encode_p_frame(src, ref, qp, mvctx, colmv, p)
        mbs = []
        for k in range(mbw * mbh):
            mbx, mby = k % mbw, k // mbw
            d = decs[(mbx, mby)]
            mbs.append(dict(mbx=mbx, mby=mby, nbs=mvctx.log[k], col=colmv.log[k], mvp=d.mvp, skip=d.skip_mv,
                            dec=d))
        out.append(dict(type="P", src=src, ref=ref, rec=rec, qp=qp, mbs=mbs, mbw=mbw, mbh=mbh))
        ref = rec
    return out


def best_of(evals):
    """(mv, cost) of the first eval with the minimum cost (strict <)."""
    best = None
    for mv, sad, cost in evals:
        if best is None or cost < best[1]:
            best = (mv, cost)
    return best


def skip_ok(skq, mbx, mby, mbw, mbh, p=None):
    p = p or me.MeParams()
    sk = (skq[0] >> 2, skq[1] >> 2)
    area = me.search_area(mbx, mby, mbw, mbh, p)
    return skq[0] % 4 == 0 and skq[1] % 4 == 0 and me.in_area(sk, area) and \
        (not p.even_only or (sk[0] % 2 == 0 and sk[1] % 2 == 0))
