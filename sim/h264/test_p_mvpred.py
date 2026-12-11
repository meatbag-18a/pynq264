"""Bench of rtl/h264/p/p_mvpred.v (Phase 6b Track P, P2) against
sim/h264/models/mvpred.py: MvContext (A register, row store, B/C/D shift
register) + mvp16 / skip_mv, and ColMvStore.

Sequences of pictures (I pictures: every MB intra; P pictures: forced random
decisions as in check_pframes.py --group rules: intra / skip MV / P16 with
zero, mvp, skip or random MVs) at mb_width 1..8, random gaps between
mb_start, pred_valid and res_valid. Every MB: mvp, skip MV, the raw A/B/C
neighbours and the co-located entry must equal the model. Coverage: the
mvpred rule branches and the decoder-side labels of check_pframes.REQUIRED
(except the slice-level ones), all must be hit.

    sim/h264/run.py p_mvpred
    sim/h264/run_variant.py p_mvpred BUG=1     # 1..5 must fail
"""
import os
import random
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, RisingEdge, ReadOnly

sys.path.insert(0, str(Path(__file__).resolve().parent / "models"))
import check_pframes as cp  # noqa: E402
import mvpred  # noqa: E402

SEED = int(os.environ.get("MVP_SEED", "1"))
MVW = 12


def s(v, bits=MVW):
    v = int(v) & ((1 << bits) - 1)
    return v - (1 << bits) if v >> (bits - 1) else v


def field(sig, k, bits=MVW):
    return s((int(sig.value) >> (bits * k)) & ((1 << bits) - 1), bits)


class Bench:
    def __init__(self, dut, r):
        self.dut, self.r = dut, r
        self.rules, self.cov = set(), {}
        self.n_mb = self.n_bad = 0

    async def reset(self):
        d = self.dut
        cocotb.start_soon(Clock(d.clk, 10, unit="ns").start())
        for x in (d.mb_start, d.mb_x, d.mb_y, d.res_valid, d.res_inter, d.res_mvx, d.res_mvy, d.mb_width):
            x.value = 0
        d.rst.value = 1
        for _ in range(3):
            await FallingEdge(d.clk)
        d.rst.value = 0

    async def idle(self, p):
        while self.r.random() > p:
            await FallingEdge(self.dut.clk)

    async def picture(self, mbw, mbh, ctx, col, chooser):
        """One picture; chooser(mbx, mby, mvp, sk) as check_pframes, or None (I picture)."""
        d, r = self.dut, self.r
        d.mb_width.value = mbw
        ctx.start_frame()
        for mby in range(mbh):
            for mbx in range(mbw):
                n = mby * mbw + mbx
                nbs = ctx.begin(mbx, mby)
                a, b, c, dd = nbs
                mvp = mvpred.mvp16(a, b, c, dd, self.rules)
                sk = mvpred.skip_mv(a, b, c, dd, self.rules)
                ce = col.read(n)
                await self.idle(0.6)
                d.mb_start.value = 1
                d.mb_x.value = mbx
                d.mb_y.value = mby
                await FallingEdge(d.clk)
                d.mb_start.value = 0
                lat = 1
                while True:
                    await RisingEdge(d.clk)
                    await ReadOnly()
                    if int(d.pred_valid.value):
                        break
                    lat += 1
                    assert lat < 20, "no pred_valid"
                assert lat == 4, ("latency", lat)
                got = dict(mvp=(s(d.mvp_x.value), s(d.mvp_y.value)), skip=(s(d.skip_x.value), s(d.skip_y.value)),
                           nb=[(int(d.nb_inter.value) >> k & 1, (field(d.nb_mvx, k), field(d.nb_mvy, k)))
                               for k in range(3)],
                           col=(int(d.col_inter.value), (s(d.col_mvx.value), s(d.col_mvy.value))))
                exp = dict(mvp=tuple(mvp), skip=tuple(sk),
                           nb=[(int(x.ref == 0), tuple(x.mv) if x.ref == 0 else (0, 0)) for x in (a, b, c)],
                           col=(int(ce[0]), tuple(ce[1]) if ce[0] else (0, 0)))
                self.n_mb += 1
                if got != exp:
                    self.n_bad += 1
                    if self.n_bad <= 10:
                        d._log.error("MB (%d, %d) of %dx%d: got %s, want %s", mbx, mby, mbw, mbh, got, exp)
                await FallingEdge(d.clk)
                # decision
                ch = chooser(mbx, mby, mvp, sk) if chooser else ("intra",)
                if ch[0] == "intra":
                    inter, mv = False, (0, 0)
                elif ch[0] == "skip":
                    inter, mv = True, tuple(sk)
                    cp.coverage(self.cov, nbs, cp.PSKIP, mbx, mby, mbw, mbh)
                else:
                    inter, mv = True, tuple(ch[1])
                    cp.coverage(self.cov, nbs, cp.P16, mbx, mby, mbw, mbh)
                await self.idle(0.5)
                d.res_valid.value = 1
                d.res_inter.value = int(inter)
                d.res_mvx.value = mv[0] & ((1 << MVW) - 1)
                d.res_mvy.value = mv[1] & ((1 << MVW) - 1)
                await FallingEdge(d.clk)
                d.res_valid.value = 0
                ctx.end(inter, mv)
                col.write(n, inter, mv)

    def report(self):
        d = self.dut
        need = [k for k in cp.REQUIRED if not k.startswith("slice/")]
        miss = [k for k in need if k not in self.cov]
        d._log.info("%d MBs, %d mismatches, protocol errors %d", self.n_mb, self.n_bad, int(d.n_err.value))
        d._log.info("mvpred rules hit: %s", sorted(self.rules))
        d._log.info("decoder-side labels hit %d of %d; min count %d", len(need) - len(miss), len(need),
                    min(self.cov.get(k, 0) for k in need))
        assert self.n_bad == 0, "mismatches"
        assert int(d.n_err.value) == 0, "protocol errors"
        want = {"C->D", "BC->A", "median", "median-none", "single-A", "single-B", "single-C",
                "skip0-unavail", "skip0-zero", "skip-mvp"}
        assert want <= self.rules, want - self.rules
        assert not miss, miss


def sparse_chooser(r):
    """Mostly intra or skip, P16 only with non-zero MVs: makes the rare
    single-match P_Skip cases (one inter neighbour among A, B, C')."""
    def ch(mbx, mby, mvp, sk):
        x = r.random()
        if x < 0.45:
            return ("intra",)
        if x < 0.7:
            return ("skip",)
        return ("p16", (4 * r.choice((-3, -1, 1, 2, 5)), 4 * r.choice((-2, 1, 3))))
    return ch


@cocotb.test()
async def t1_sequences(dut):
    """Picture sequences (I, then P pictures with forced decisions), all
    widths 1..8, every rule branch and REQUIRED label hit."""
    r = random.Random(SEED)
    b = Bench(dut, r)
    await b.reset()
    mixes = [(0.2, 0.3), (0.4, 0.3), (0.05, 0.6), (0.1, 0.1)]
    geoms = [(1, 1), (1, 4), (5, 1), (2, 2), (3, 3), (8, 2), (4, 5), (7, 4), (6, 6), (8, 3)]
    col = mvpred.ColMvStore(64)     # one store across geometries, as in hardware
    for i, (mbw, mbh) in enumerate(geoms):
        ctx = mvpred.MvContext(mbw, mbh)
        nframes = 8 if mbw * mbh > 20 else 12
        for f in range(nframes):
            ch = None if f == 0 or (f == 3 and i % 2) else \
                sparse_chooser(r) if (i + f) % 5 == 4 else cp.forced_chooser(r, mixes[(i + f) % 4])
            await b.picture(mbw, mbh, ctx, col, ch)
    b.report()
