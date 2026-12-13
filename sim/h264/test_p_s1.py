"""Bench of the S1 P path rtl/h264/p/p_s1.v (Phase 6b Track P, P2-P4;
harness tb/p_s1_tb.v: p_s1 = p_mvpred + p_me + p_pdec + p_mc, with the real
window cache p_refwin, s1_sad64 and the refmem.py memory model) against
sim/h264/models/me.py (encode_p_frame / decide_p_mb).

Model sequences (pseq.p_sequence, IDR every 10, I pictures included) run
through the hardware picture by picture: the reference picture of every P
picture is written to REF[(f + 1) mod 2] (poison elsewhere), p_refwin
refills from it just in time, the bench loads each MB's source rows,
supplies s1_intra's costs (the model's intra.decide_mb cost4 / cost16 /
i16mode) after a random delay, and takes the record with random
back-pressure. The MV context (p_mvpred, co-located store) evolves from the
hardware's own decisions, so one wrong decision would derail every later
MB. Checked per MB, bit-exact: inter / intra, MV, mvd, is_skip_mv
(rec_skip), forced skip; for inter MBs the prediction buffer (luma 16x16 at
the MV, Cb/Cr 8x8 at MV / 2, me.encode_p_mb_s2's prediction). Reported:
cycles per P MB (mb_go -> record), decision mix.

    sim/h264/run.py p_s1
    sim/h264/run_variant.py p_s1 DEC_BUG=1     # broken variants must fail

Odd integer MVs (task Q2, docs/todo-q2-odd-mv.md): PS1_ODD=<pattern> with
the harness at ODD=1 RING=<n>: the model runs MeParams(even_only=False,
pattern=...), the chroma prediction is bilinear (me.chroma_pred), and odd
pans are added to the sequences.

    PS1_ODD=r1 sim/h264/run_variant.py p_s1 ODD=1 RING=1 --expect-pass
    PS1_ODD=r1 sim/h264/run_variant.py p_s1 ODD=1 RING=1 MC_BUG=3   # MC_BUG 1..4, ME_BUG 6, WIN_BUG 7 must fail
    sim/h264/run_variant.py p_s1 COARSE=1 --expect-pass    # coarse search (p_coarse + p_me COARSE)
    sim/h264/run_variant.py p_s1 COARSE=1 CO_BUG=1         # 1, 2 must fail
    PS1_ODD=r1 sim/h264/run_variant.py p_s1 ODD=1 RING=1 COARSE=1 --expect-pass   # both
"""
import os
import random
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, RisingEdge, ReadOnly

sys.path.insert(0, str(Path(__file__).resolve().parent / "models"))
import bitstream as bs  # noqa: E402
import me  # noqa: E402
import pseq  # noqa: E402
import refstore  # noqa: E402
from refmem import RefMem  # noqa: E402

SEED = int(os.environ.get("PS1_SEED", "1"))
ODD = pseq.odd_of(cocotb.top, "PS1_ODD")   # "" (v1) or the me.PATTERNS name of the harness's ODD / RING; PS1_ODD cross-checks


def s(v, bits=12):
    v = int(v) & ((1 << bits) - 1)
    return v - (1 << bits) if v >> (bits - 1) else v


def pack(vals, bits=8):
    w = 0
    for i, v in enumerate(vals):
        w |= (v & ((1 << bits) - 1)) << (bits * i)
    return w


def pred_rows(ref, mbx, mby, mvq):
    """Expected prediction-buffer rows: 16 luma, then 8 x {Cr, Cb}."""
    mx, my = mvq[0] // 4, mvq[1] // 4
    rows = [pack([ref.y.get(16 * mbx + mx + x, 16 * mby + my + y) for x in range(16)]) for y in range(16)]
    cb, cr = me.chroma_pred(ref, 0, mbx, mby, mvq), me.chroma_pred(ref, 1, mbx, mby, mvq)
    rows += [pack(cb[8 * l:8 * l + 8] + cr[8 * l:8 * l + 8]) for l in range(8)]
    return rows


class Bench:
    def __init__(self, dut, r, ic_delay=(0, 120), p_ready=0.7):
        self.dut, self.r = dut, r
        self.ic_delay, self.p_ready = ic_delay, p_ready
        self.errors = []
        self.cycles = []
        self.mix = {}
        self.n_mb = 0
        self.p, self.cst = pseq.coarse_of(dut, odd=ODD)      # COARSE = 1: p_coarse's state lives from the reset on

    def fail(self, msg):
        if len(self.errors) < 20:
            self.dut._log.error(msg)
        self.errors.append(msg)

    async def reset(self, mem_kw=None):
        d = self.dut
        cocotb.start_soon(Clock(d.clk, 10, unit="ns").start())
        for x in (d.frm_start, d.frm_p, d.win_start, d.mb_width, d.mb_height, d.qp, d.ref_base, d.cur_we,
                  d.cur_row, d.cur_data, d.mb_go, d.mb_x, d.mb_y, d.ic_valid, d.ic_cost4, d.ic_cost16,
                  d.ic_i16mode, d.d_ready, d.pb_rd, d.pb_slot, d.pb_row, d.pb_free):
            x.value = 0
        d.rst.value = 1
        self.mem = RefMem(d, 1 << 21, seed=self.r.randrange(1 << 30), **(mem_kw or {}))
        self.mem.start()
        for _ in range(4):
            await FallingEdge(d.clk)
        d.rst.value = 0

    async def intra_costs(self, dec):
        d = self.dut
        for _ in range(self.r.randint(*self.ic_delay)):
            await FallingEdge(d.clk)
        d.ic_valid.value = 1
        d.ic_cost4.value, d.ic_cost16.value = dec.intra.cost4, dec.intra.cost16
        d.ic_i16mode.value = dec.intra.i16mode
        await FallingEdge(d.clk)
        d.ic_valid.value = 0

    async def picture(self, f, pic):
        d, r = self.dut, self.r
        mbw, mbh = pic["mbw"], pic["mbh"]
        isp = pic["type"] == "P"
        d.mb_width.value, d.mb_height.value, d.qp.value = mbw, mbh, pic["qp"]
        d.frm_start.value, d.frm_p.value = 1, int(isp)
        if isp:
            am = refstore.AddrMap(mbw, mbh, base=0x1000)
            ref_base, _ = am.bases(f)
            self.mem.mem.poison()
            for k in range(mbw * mbh):
                self.mem.mem.write(am.mb_addr(ref_base, k % mbw, k // mbw),
                                   refstore.pack_mb(pic["ref"], k % mbw, k // mbw))
            d.ref_base.value = ref_base
            d.win_start.value = 1
        await FallingEdge(d.clk)
        d.frm_start.value = d.win_start.value = 0
        for k in range(mbw * mbh):
            mbx, mby = k % mbw, k // mbw
            for row in range(16):
                d.cur_we.value, d.cur_row.value = 1, row
                d.cur_data.value = pack(pic["src"].y.row(16 * mbx, 16 * mby + row, 16))
                await FallingEdge(d.clk)
            d.cur_we.value = 0
            d.mb_go.value, d.mb_x.value, d.mb_y.value = 1, mbx, mby
            dec = pic["mbs"][k]["dec"] if isp else None
            if isp:
                cocotb.start_soon(self.intra_costs(dec))
            await FallingEdge(d.clk)
            d.mb_go.value = 0
            cyc = 1
            while True:                 # sampled before the edge: transfer at the next rising edge
                rdy = int(r.random() < self.p_ready)
                d.d_ready.value = rdy
                await ReadOnly()
                cyc += 1
                if int(d.d_valid.value) and rdy:
                    break
                assert cyc < 5000, "no record"
                await FallingEdge(d.clk)
            got = dict(inter=int(d.d_inter.value), mv=(s(d.d_mvx.value), s(d.d_mvy.value)),
                       mvd=(s(d.d_mvdx.value), s(d.d_mvdy.value)), skip=int(d.d_skip.value),
                       forced=int(d.d_forced.value))
            slot = int(d.d_slot.value)
            await FallingEdge(d.clk)
            d.d_ready.value = 0
            self.n_mb += 1
            if not isp:
                if got["inter"]:
                    self.fail("I picture MB (%d, %d) inter" % (mbx, mby))
                continue
            self.cycles.append(cyc)
            inter = dec.kind == bs.P16
            want = dict(inter=int(inter), mv=tuple(dec.mv) if inter else (0, 0),
                        mvd=tuple(dec.mvd) if inter else got["mvd"], skip=int(inter and dec.is_skip_mv),
                        forced=int(dec.forced_skip))
            kind = "forced" if dec.forced_skip else ("skipmv" if inter and dec.is_skip_mv else
                                                     "P16" if inter else dec.kind)
            self.mix[kind] = self.mix.get(kind, 0) + 1
            if inter and (dec.mv[0] & 4 or dec.mv[1] & 4):
                k2 = "odd_" + "xy"[0:1] * bool(dec.mv[0] & 4) + "y" * bool(dec.mv[1] & 4)
                self.mix[k2] = self.mix.get(k2, 0) + 1
            if got != want:
                self.fail("picture %d MB (%d, %d): got %s, want %s" % (f, mbx, mby, got, want))
            if inter:
                exp = pred_rows(pic["ref"], mbx, mby, dec.mv)
                for row in range(24):
                    d.pb_rd.value, d.pb_slot.value, d.pb_row.value = 1, slot, row
                    await FallingEdge(d.clk)
                    d.pb_rd.value = 0
                    await ReadOnly()
                    if int(d.pb_data.value) != exp[row]:
                        self.fail("picture %d MB (%d, %d): prediction row %d wrong" % (f, mbx, mby, row))
                        break
                    await FallingEdge(d.clk)
                d.pb_free.value = 1
                await FallingEdge(d.clk)
                d.pb_free.value = 0
        if isp:
            while int(d.win_busy.value):
                await FallingEdge(d.clk)

    def report(self, name):
        c = sorted(self.cycles)
        self.dut._log.info("%s: %d MBs (%d in P pictures), cycles/P-MB mb_go -> record: mean %.1f, median %d, "
                           "max %d; mix %s", name, self.n_mb, len(c), sum(c) / max(1, len(c)),
                           c[len(c) // 2] if c else 0, max(c or [0]), self.mix)
        assert not self.mem.errors, self.mem.errors[:3]
        assert int(self.dut.n_err.value) == 0, "protocol / RTL errors %d" % int(self.dut.n_err.value)
        assert not self.errors, self.errors[:3]


CASES = [
    # (kind, kw, mbw, mbh, n, qp)
    ("static", {}, 2, 2, 4, 26),
    ("noisy_static", {"noise": 3}, 3, 2, 4, 12),
    ("pan", {"v": (2, -2)}, 4, 3, 4, 26),
    ("pan", {"v": (-4, 2)}, 3, 3, 3, 40),
    ("object", {}, 4, 3, 4, 30),
    ("cuts", {}, 2, 2, 6, 34),
    ("pan", {"v": (2, 2)}, 1, 3, 3, 22),
    ("noise", {}, 2, 1, 3, 51),
    ("static", {}, 3, 1, 12, 20),       # IDR at picture 10, a P picture after it
] + ([
    ("pan", {"v": (1, 0)}, 4, 3, 4, 26),
    ("pan", {"v": (3, 1)}, 5, 3, 4, 20),
    ("pan", {"v": (-5, 3)}, 5, 4, 4, 32),
    ("pan", {"v": (0, -1)}, 3, 3, 4, 14),
    ("object", {"v": (1, 3), "objects": 3}, 5, 4, 4, 28),
    ("pan", {"v": (1, 1)}, 4, 3, 4, 24),        # both chroma fractions
    ("pan", {"v": (-1, -1)}, 4, 4, 4, 30),
] if ODD else [])


@cocotb.test()
async def t1_sequences(dut):
    """Model sequences, random intra-cost delay, record back-pressure,
    default memory model: decisions, records and predictions bit-exact."""
    r = random.Random(SEED)
    b = Bench(dut, r)
    await b.reset()
    for kind, kw, mbw, mbh, n, qp in CASES:
        pics = pseq.p_sequence(kind, random.Random(r.randrange(1 << 30)), mbw, mbh, n, qp, kw, with_i=True,
                               p=b.p, coarse=b.cst)
        for f, pic in enumerate(pics):
            await b.picture(f, pic)
    b.report("sequences")


@cocotb.test()
async def t3_coarse(dut):
    """COARSE = 1 only: a pan by a probe MV (pseq.probe_pan), 6x4 MBs, I + 4
    P. The MB whose probe is the pan MV finds it in the first P picture;
    later pictures get it as the gmv candidate, also in the MBs before that
    one. A wrong probe sequence, vote or wiring changes the records."""
    r = random.Random(SEED + 2)
    b = Bench(dut, r)
    if not b.cst:
        dut._log.info("COARSE = 0: nothing to do")
        return
    await b.reset()
    v, n = pseq.probe_pan(6, 4, every=bool(ODD))
    pics = pseq.p_sequence("pan", random.Random(r.randrange(1 << 30)), 6, 4, 5, 26, {"v": v}, with_i=True,
                           p=b.p, coarse=b.cst)
    hits = pseq.coarse_mvs([[m["dec"] for m in pic["mbs"]] for pic in pics if pic["type"] == "P"], v)
    early = [sum(1 for m in pic["mbs"][:n] if m["dec"].kind == bs.P16 and tuple(m["dec"].mv) == (-4 * v[0], -4 * v[1]))
             for pic in pics if pic["type"] == "P"]
    dut._log.info("coarse: pan %s, probe at MB %d; MBs with the pan MV per P picture %s (before MB %d: %s)",
                  v, n, hits, n, early)
    assert hits[0] >= 1 and max(early[1:]) >= 1, "the sequence does not exercise the coarse search"
    for f, pic in enumerate(pics):
        await b.picture(f, pic)
    b.report("coarse")


@cocotb.test()
async def t2_cycles(dut):
    """Cycles per P MB with the intra costs ready at once, no back-pressure
    and a fast memory (window always resident): the P path's own time."""
    r = random.Random(SEED + 1)
    b = Bench(dut, r, ic_delay=(0, 0), p_ready=1.0)
    await b.reset(dict(lat=(4, 8), gap=0.0, req_ready=1.0))
    for kind, kw in (("pan", {"v": (3, 1) if ODD else (2, 2)}), ("object", {"objects": 3})):
        pics = pseq.p_sequence(kind, random.Random(r.randrange(1 << 30)), 6, 4, 3, 28, kw, with_i=True,
                               p=b.p, coarse=b.cst)
        for f, pic in enumerate(pics):
            await b.picture(f, pic)
    b.report("cycles")
