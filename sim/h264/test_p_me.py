"""Bench of the ME unit rtl/h264/p/p_me.v (Phase 6b Track P, P3; harness
tb/me_tb.v: p_me + s1_sad64) against sim/h264/models/me.py.

Model sequences (pseq.p_sequence: synthetic content of check_pframes, the
model encoder, IDR every 10, even MVs, 8 refinement points) give per MB of
every P picture the p_mvpred outputs and the model decision. The bench
loads the source MB, drives the MV inputs, starts the ME and serves the
window reads from the reference picture with p_refwin's fixed latency
(7). Checked per MB, bit-exact: the evaluated (MV, SAD, cost) list in
SAD-unit order (= me.decide_p_mb's evals), the best MV and cost, skip_ok
and the skip MV's SAD. Reported: cycles per MB (go -> done) against the
sketch's ~68 (30 + 38) for the ME phases, and evaluations per MB.

    sim/h264/run.py p_me
    sim/h264/run_variant.py p_me BUG=1      # 1..3 must fail

Odd integer MVs (task Q2, docs/todo-q2-odd-mv.md): ME_ODD=<pattern> with the
harness at ODD=1 RING=<1 r1, 2 c1c2, 3 r1c2>; the model runs
MeParams(even_only=False, pattern=...), and the bench returns the window
rows in row-bank order with ly_rot, as p_refwin with ODDX = 1 does.

    ME_ODD=r1 sim/h264/run_variant.py p_me ODD=1 RING=1 --expect-pass
    ME_ODD=r1 sim/h264/run_variant.py p_me ODD=1 RING=1 BUG=6    # 1..3, 5, 6 must fail

    sim/h264/run_variant.py p_me COARSE=1 --expect-pass     # coarse search (gmv candidate, late probe)
    sim/h264/run_variant.py p_me COARSE=1 BUG=7             # must fail

COARSE = 1 (toplevel parameter; docs/todo-q1-coarse-me.md): the model runs
with me.COARSE_RTL and the bench drives p_me's gmv_* / prb_* inputs with the
model's values of each MB (p_coarse.v is checked in the p_s1 bench).
Both: ME_ODD=r1 sim/h264/run_variant.py p_me ODD=1 RING=1 COARSE=1 --expect-pass
(the model then probes every integer MV, MeParams.probe_all).
"""
import os
import random
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, RisingEdge, ReadOnly

sys.path.insert(0, str(Path(__file__).resolve().parent / "models"))
import pseq  # noqa: E402

SEED = int(os.environ.get("ME_SEED", "1"))
ODD = pseq.odd_of(cocotb.top, "ME_ODD")    # "" (v1) or the me.PATTERNS name of the harness's ODD / RING; ME_ODD cross-checks
import me  # noqa: E402
LAT = 7
M12 = (1 << 12) - 1


def s(v, bits):
    v = int(v) & ((1 << bits) - 1)
    return v - (1 << bits) if v >> (bits - 1) else v


def pack(vals, bits):
    w = 0
    for i, v in enumerate(vals):
        w |= (v & ((1 << bits) - 1)) << (bits * i)
    return w


class Window:
    """p_refwin's luma port: request sampled at edge e, data valid after
    edge e + 6 (LAT = 7)."""

    def __init__(self, dut, bench):
        self.dut, self.b = dut, bench
        self.ref = None
        self.q = []
        self.cyc = 0
        self.reads = 0

    async def run(self):
        """After each falling edge: drive the due response, then sample the
        request presented for the coming rising edge e; its data is driven
        after the falling edge 7 cycles later (valid between e + 6 and
        e + 7, as p_refwin's registered output)."""
        d = self.dut
        d.ly_valid.value = 0
        while True:
            await FallingEdge(d.clk)
            self.cyc += 1
            if self.q and self.q[0][0] == self.cyc:
                _, data, t, rot = self.q.pop(0)
                d.ly_valid.value, d.ly_data.value, d.ly_tag_out.value, d.ly_rot.value = 1, data, t, rot
            else:
                d.ly_valid.value = 0
            await ReadOnly()
            if int(d.ly_req.value):
                x, y, t = int(d.ly_x.value), int(d.ly_y.value), int(d.ly_tag.value)
                pl = self.ref.y
                if not (0 <= x <= pl.w - 16 and 0 <= y <= pl.h - 4):
                    self.b.fail("window read outside the picture: (%d, %d)" % (x, y))
                    data = 0
                else:
                    # row-bank order: row j is the line with line mod 4 = j (block row (j - y) mod 4)
                    data = sum(pl.get(x + i % 16, y + ((i // 16 - y) & 3)) << (8 * i)
                               for i in range(64))
                self.q.append((self.cyc + LAT, data, t, y & 3))
                self.reads += 1


class Bench:
    def __init__(self, dut, r):
        self.dut, self.r = dut, r
        self.errors = []
        self.n_mb = 0
        self.cycles = []
        self.evals = []
        self.p, self.cst = pseq.coarse_of(dut, odd=ODD)     # cst: COARSE = 1

    def fail(self, msg):
        if len(self.errors) < 20:
            self.dut._log.error(msg)
        self.errors.append(msg)

    async def reset(self):
        d = self.dut
        cocotb.start_soon(Clock(d.clk, 10, unit="ns").start())
        for x in (d.cur_we, d.cur_row, d.cur_data, d.go, d.mb_x, d.mb_y, d.mvp_x, d.mvp_y, d.skip_x, d.skip_y,
                  d.nb_inter, d.nb_mvx, d.nb_mvy, d.col_inter, d.col_mvx, d.col_mvy, d.qp, d.mb_width,
                  d.mb_height, d.ly_data, d.ly_tag_out, d.ly_rot, d.gmv_valid, d.gmv_x, d.gmv_y, d.prb_x, d.prb_y, d.prb_alt):
            x.value = 0
        d.rst.value = 1
        self.win = Window(d, self)
        cocotb.start_soon(self.win.run())
        for _ in range(3):
            await FallingEdge(d.clk)
        d.rst.value = 0

    async def picture(self, pic):
        d = self.dut
        self.win.ref = pic["ref"]
        d.mb_width.value, d.mb_height.value, d.qp.value = pic["mbw"], pic["mbh"], pic["qp"]
        for m in pic["mbs"]:
            mbx, mby, dec = m["mbx"], m["mby"], m["dec"]
            for row in range(16):
                d.cur_we.value, d.cur_row.value = 1, row
                d.cur_data.value = pack(pic["src"].y.row(16 * mbx, 16 * mby + row, 16), 8)
                await FallingEdge(d.clk)
            d.cur_we.value = 0
            a, b, c, _ = m["nbs"]
            d.mb_x.value, d.mb_y.value = mbx, mby
            d.mvp_x.value, d.mvp_y.value = m["mvp"][0] & M12, m["mvp"][1] & M12
            d.skip_x.value, d.skip_y.value = m["skip"][0] & M12, m["skip"][1] & M12
            d.nb_inter.value = sum(int(n.ref == 0) << k for k, n in enumerate((a, b, c)))
            d.nb_mvx.value = pack([n.mv[0] if n.ref == 0 else 0 for n in (a, b, c)], 12)
            d.nb_mvy.value = pack([n.mv[1] if n.ref == 0 else 0 for n in (a, b, c)], 12)
            col = m["col"]
            d.col_inter.value = int(col[0])
            d.col_mvx.value, d.col_mvy.value = col[1][0] & M12, col[1][1] & M12
            if self.cst:
                # gmv is used only without a co-located MV; with one, a valid gmv must be ignored
                d.gmv_valid.value = 1 if dec.xc_early else (self.r.getrandbits(1) if col[0] else 0)
                gx, gy = dec.xc_early[0] if dec.xc_early else (self.r.randrange(-32, 33), self.r.randrange(-16, 17))
                d.gmv_x.value, d.gmv_y.value = gx & 255, gy & 255
                d.prb_x.value, d.prb_y.value = dec.xc_late[0][0] & 255, dec.xc_late[0][1] & 255
                d.prb_alt.value = dec.xc_alt
            d.go.value = 1
            await FallingEdge(d.clk)
            d.go.value = 0
            if self.cst:            # gmv is sampled at go only; the probe holds until done (p_coarse)
                d.gmv_valid.value = self.r.getrandbits(1)
                d.gmv_x.value, d.gmv_y.value = self.r.getrandbits(8), self.r.getrandbits(8)
            evs, cyc = [], 1
            while True:
                await RisingEdge(d.clk)
                await ReadOnly()
                cyc += 1
                if int(d.ev_valid.value):
                    evs.append(((s(d.ev_mvx.value, 8), s(d.ev_mvy.value, 8)), int(d.ev_sad.value),
                                int(d.ev_cost.value)))
                if int(d.done.value):
                    break
                if cyc > 2000:
                    self.fail("ME of MB (%d, %d) never done" % (mbx, mby))
                    return
            await FallingEdge(d.clk)
            self.n_mb += 1
            self.cycles.append(cyc)
            self.evals.append(len(evs))
            want = [(tuple(mv), sad, cost) for mv, sad, cost in dec.evals]
            if evs != want:
                self.fail("MB (%d, %d): evals %s, want %s" % (mbx, mby, evs[:4], want[:4]))
                continue
            bmv, bcost = pseq.best_of(dec.evals)
            got = ((s(d.best_mvx.value, 12), s(d.best_mvy.value, 12)), int(d.best_cost.value))
            if got != ((4 * bmv[0], 4 * bmv[1]), bcost) or bcost != dec.cost_p:
                self.fail("MB (%d, %d): best %s, want %s" % (mbx, mby, got, (bmv, bcost)))
            sok = pseq.skip_ok(dec.skip_mv, mbx, mby, pic["mbw"], pic["mbh"], self.p)
            if int(d.skip_ok.value) != int(sok) or (sok and int(d.skip_sad.value) != dec.evals[0][1]):
                self.fail("MB (%d, %d): skip_ok %d sad %d, want %d %s" % (
                    mbx, mby, int(d.skip_ok.value), int(d.skip_sad.value), sok, dec.evals[0]))
            if int(d.n_evals.value) != len(want):
                self.fail("MB (%d, %d): n_evals %d" % (mbx, mby, int(d.n_evals.value)))

    def report(self, name):
        c = sorted(self.cycles)
        hist = {}
        for e in self.evals:
            hist[e] = hist.get(e, 0) + 1
        self.dut._log.info("%s: %d MBs, cycles/MB go->done: mean %.1f, median %d, max %d; evals/MB %s",
                           name, self.n_mb, sum(c) / max(1, len(c)), c[len(c) // 2] if c else 0, max(c or [0]),
                           dict(sorted(hist.items())))
        assert not self.errors, self.errors[:3]


CASES = [
    # (kind, kw, mbw, mbh, n, qp)
    ("static", {}, 2, 2, 4, 26),
    ("noisy_static", {"noise": 3}, 3, 2, 4, 12),
    ("pan", {"v": (2, -2)}, 4, 3, 5, 26),
    ("pan", {"v": (-4, 2)}, 4, 3, 4, 40),
    ("pan", {"v": (3, 1)}, 3, 2, 4, 0),
    ("pan", {"v": (10, 6)}, 5, 1, 4, 30),
    ("pan", {"v": (36, 0)}, 4, 3, 3, 20),
    ("object", {}, 4, 3, 5, 26),
    ("noise", {}, 2, 2, 3, 51),
    ("cuts", {}, 3, 3, 6, 34),
    ("pan", {"v": (-2, -2)}, 1, 3, 4, 22),
]


@cocotb.test()
async def t1_sequences(dut):
    """Model sequences (static, noisy, even/odd/fast/out-of-range pans, objects,
    noise, cuts), 1x3 .. 5x1 .. 4x3 MBs, QP 0..51: bit-exact evals and result."""
    r = random.Random(SEED)
    b = Bench(dut, r)
    await b.reset()
    for kind, kw, mbw, mbh, n, qp in CASES:
        for pic in pseq.p_sequence(kind, random.Random(r.randrange(1 << 30)), mbw, mbh, n, qp, kw, p=b.p,
                                   coarse=b.cst):
            await b.picture(pic)
    b.report("sequences")


@cocotb.test()
async def t2_qcif(dut):
    """176x144, pan (2, 2) and moving objects, 3 P pictures each: cycles/MB."""
    r = random.Random(SEED + 1)
    b = Bench(dut, r)
    await b.reset()
    for kind, kw in (("pan", {"v": (3, 1) if ODD else (2, 2)}), ("object", {"objects": 3})):
        for pic in pseq.p_sequence(kind, random.Random(r.randrange(1 << 30)), 11, 9, 3, 28, kw, p=b.p,
                                   coarse=b.cst):
            await b.picture(pic)
    b.report("qcif")


def search_model(src, ref, mbx, mby, qp, mvp, skip, nbs, col, p=None, early=(), late=(), alt=0):
    """me.decide_p_mb's search (candidates, ring, cost) for arbitrary
    inputs: evals [(mv, sad, cost)] in SAD-unit order. early / late: the
    coarse candidates (integer pel)."""
    import me
    import refstore
    p = p or me.MeParams()
    win, begin = refstore.window_from_picture(ref, src.mbw, src.mbh)
    for n in range(mby * src.mbw + mbx):
        begin(n % src.mbw, n // src.mbw)
        win.end()
    begin(mbx, mby)
    lam = me.LAMBDA16[qp]
    area = me.search_area(mbx, mby, src.mbw, src.mbh, p)
    evals, best = [], None
    gmv_used = False
    if p.zc:
        cands = me.candidates(skip, mvp, nbs, (True, (4 * early[0][0], 4 * early[0][1])) if early else col, area, p)
        gmv_used = bool(early) and len(cands) > len(me.candidates(skip, mvp, nbs, None, area, p))
    else:
        cands = me.candidates(skip, mvp, nbs, col, area, p, early)
    for mv in cands:
        sad = me.sad16(src, win, mbx, mby, mv)
        cost = 16 * sad + lam * me.mv_bits(mv, skip, mvp)
        evals.append((mv, sad, cost))
        if best is None or cost < best[1]:
            best = (mv, cost)
    for pattern in me.refine_passes(p):
        c = best[0]
        pts = [(c[0] + dx, c[1] + dy) for dx, dy in pattern]
        if p.zc:
            ps, gs = me.zc_slots(p, len(pts), alt)
            pts[ps] = late[0]
            if gmv_used:
                del pts[gs]
        for mv in pts:
            if me.in_area(mv, area):
                sad = me.sad16(src, win, mbx, mby, mv)
                cost = 16 * sad + lam * me.mv_bits(mv, skip, mvp)
                evals.append((mv, sad, cost))
                if cost < best[1]:
                    best = (mv, cost)
    for mv in (() if p.zc else late):
        mv = me.clip_mv(mv, area, p)
        sad = me.sad16(src, win, mbx, mby, mv)
        evals.append((mv, sad, lam * me.mv_bits(mv, skip, mvp) + 16 * sad))
    return evals


@cocotb.test()
async def t3_ties(dut):
    """Exact cost ties: a period-2 checkerboard (every even MV has the same
    SAD) and mvp = skip MV = (1, 0) pel, so candidates (0, 0) (from the
    rounded skip MV / mvp / zero) and (2, 0) (from A = (3, 0) pel) cost the
    same; the first evaluated must win, which moves the refinement ring."""
    import intra
    import mvpred
    r = random.Random(SEED + 2)
    b = Bench(dut, r)
    await b.reset()
    mbw, mbh = 4, 3
    for k, (va, vb, noise) in enumerate(((40, 200, 0), (90, 91, 0), (0, 255, 0))):
        def plane(w, h, a=va, bb=vb):
            return [a if (x + y) % 2 == 0 else bb for y in range(h) for x in range(w)]
        ref = intra.Pic(mbw, mbh, plane(16 * mbw, 16 * mbh), plane(8 * mbw, 8 * mbh), plane(8 * mbw, 8 * mbh))
        src = ref
        for mbx, mby, a_mv in ((1, 1, (12, 0)), (2, 1, (0, 12)), (1, 1, (-12, 0))):
            A = mvpred.nb(True, True, a_mv)
            mvp = skip = (4 * (a_mv[0] > 0) - 4 * (a_mv[0] < 0), 4 * (a_mv[1] > 0) - 4 * (a_mv[1] < 0))
            nbs = (A, mvpred.NA, mvpred.NA)
            qp = 26
            # coarse: the gmv candidate repeats A's MV (not de-duplicated), the probe ties too
            import me
            rnd = (lambda v: v) if ODD else me.to_even
            # coarse: gmv repeats A's MV (de-duplicated: k = 0), is absent (1) or new (2: no first ring
            # point); the probe is outside the area (0: dropped) or inside and ties
            early = ((rnd(a_mv[0] // 4) + 4 * (k == 2), rnd(a_mv[1] // 4)),) if b.cst and k != 1 else ()
            late = (((-30, 14), (6, -8), (-12, 14))[k],) if b.cst else ()
            alt = (mbx + k) % 2
            evals = search_model(src, ref, mbx, mby, qp, mvp, skip, nbs, None, b.p, early, late, alt)
            dec = type("D", (), {})()
            dec.evals, dec.skip_mv = evals, skip
            dec.xc_early, dec.xc_late, dec.xc_alt = early, late, alt
            dec.cost_p = pseq.best_of(evals)[1]
            pic = dict(ref=ref, src=src, mbw=mbw, mbh=mbh, qp=qp,
                       mbs=[dict(mbx=mbx, mby=mby, nbs=(A, mvpred.NA, mvpred.NA, mvpred.NA), col=(False, (0, 0)),
                                 mvp=mvp, skip=skip, dec=dec)])
            await b.picture(pic)
            # ODD: nothing is rounded, so the candidates are (1, 0), (0, 0), (3, 0): (1, 0) and
            # (3, 0) have the same SAD (the period is 2) but not the same bits; the tie is in the ring
            if not ODD:
                assert len({c for _, _, c in evals[:2]}) == 1, ("no tie constructed", evals[:3])
            else:
                cs = [c for _, _, c in evals]
                assert len(set(cs)) < len(cs), ("no tie constructed", evals)
    b.report("ties")
