"""S2 transform loop (rtl/h264/s2/s2_xform.v) against the model
sim/h264/models/xform.py (Phase 6b R2).

Stimulus: MBs of type I4x4 (luma blocks with their own DC), I16x16 (luma
DC through the Hadamard path) and P (inter rounding), chroma always via the
2x2 DC path; random, extreme (+-255 residuals, patterns that maximise one
coefficient), flat and all-zero residual blocks; every QP 0..51. Blocks of
an MB in random order, consecutive MBs optionally interleaved (within the
input contract). Random input gaps and random ready back-pressure on both
outputs. Every level row, TotalCoeff and reconstructed block is compared
with the model; the protocol checkers inside the DUT (sim_n_err) must
report 0 and every MB's blocks must come out (liveness checkers bound each
block slot).

One coroutine per test: inputs are driven on the falling edge, DUT outputs
sampled after the inputs settle, and transfers counted at the next rising
edge from what was driven and sampled.
"""
import os
import random
import sys
from collections import deque
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly

sys.path.insert(0, str(Path(__file__).resolve().parent / "models"))
import xform as xf  # noqa: E402

I4, I16, P = "I4", "I16", "P"
SEED = int(os.environ.get("S2_SEED", "1"))
SCALE = float(os.environ.get("S2_SCALE", "1"))     # stimulus amount multiplier

# signs of the forward transform rows, for coefficient-maximising residuals
CF = [[1, 1, 1, 1], [2, 1, -1, -2], [1, -1, -1, 1], [1, -2, 2, -1]]


def sgn(v):
    return 1 if v >= 0 else -1


def block_content(r, kind):
    """(src, pred) raster lists for one 4x4 block."""
    if kind == "zero":
        p = [r.randint(0, 255) for _ in range(16)]
        return list(p), p
    if kind == "noise":
        return [r.randint(0, 255) for _ in range(16)], [r.randint(0, 255) for _ in range(16)]
    if kind == "small":
        p = [r.randint(10, 245) for _ in range(16)]
        return [v + r.randint(-8, 8) for v in p], p
    if kind == "flat":
        a, b = r.randint(0, 255), r.randint(0, 255)
        return [a] * 16, [b] * 16
    if kind == "extreme":       # residual +-255 everywhere
        s = [r.choice((1, -1)) for _ in range(16)]
    elif kind == "dcmax":       # all +255 or all -255
        s = [r.choice((1, -1))] * 16
    elif kind == "coefmax":     # maximises |W(u, v)|
        u, v = r.randrange(4), r.randrange(4)
        k = r.choice((1, -1))
        s = [k * sgn(CF[u][i // 4]) * sgn(CF[v][i % 4]) for i in range(16)]
    else:
        raise ValueError(kind)
    return [255 if x > 0 else 0 for x in s], [0 if x > 0 else 255 for x in s]


KINDS = ["noise", "small", "flat", "zero", "extreme", "dcmax", "coefmax"]


class Mb:
    def __init__(self, r, kind, qp, content=None):
        self.kind, self.qp = kind, qp
        self.blocks = {}
        mbk = content or r.choice(KINDS + ["mixed"] * 3)
        for b in range(24):
            self.blocks[b] = block_content(r, r.choice(KINDS) if mbk == "mixed" else mbk)
        self.out = xf.encode_mb(self.blocks, qp, kind == I16, kind == P)
        order = list(range(24))
        r.shuffle(order)
        self.order = order


def kind_of(b):
    return 0 if b < 16 else 1 if b < 20 else 2


def merge(mbs, r, overlap):
    """Input sequence of (mb, blk). With overlap, consecutive MBs interleave,
    but no block of MB n+1 precedes a block of the same kind of MB n."""
    if not overlap:
        return [(m, b) for m in mbs for b in m.order]
    seq = []
    pend = [deque(m.order) for m in mbs]
    lo = 0
    while lo < len(mbs):
        while lo < len(mbs) and not pend[lo]:
            lo += 1
        if lo == len(mbs):
            break
        choices = [lo]
        if lo + 1 < len(mbs) and pend[lo + 1]:
            k = kind_of(pend[lo + 1][0])
            if not any(kind_of(b) == k for b in pend[lo]):
                choices.append(lo + 1)
        i = r.choice(choices)
        seq.append((mbs[i], pend[i].popleft()))
    return seq


def pack(vals, bits):
    w = 0
    for i, v in enumerate(vals):
        w |= (v & ((1 << bits) - 1)) << (bits * i)
    return w


def unpack_s(w, bits, n):
    out = []
    for i in range(n):
        v = (w >> (bits * i)) & ((1 << bits) - 1)
        out.append(v - (1 << bits) if v >> (bits - 1) else v)
    return out


class Run:
    def __init__(self, dut, r, p_in=0.85, p_co=0.7, p_ro=0.7):
        self.dut, self.r = dut, r
        self.p_in, self.p_co, self.p_ro = p_in, p_co, p_ro
        self.cyc = 0
        self.blocks_checked = 0
        self.rows_checked = 0
        self.qps = set()

    async def reset(self):
        d = self.dut
        cocotb.start_soon(Clock(d.clk, 10, unit="ns").start())
        d.in_valid.value = 0
        for s in (d.in_src, d.in_pred, d.in_blk, d.in_qp, d.in_i16, d.in_inter):
            s.value = 0
        d.co_ready.value = 0
        d.ro_ready.value = 0
        d.rst.value = 1
        for _ in range(4):
            await FallingEdge(d.clk)
        d.rst.value = 0

    async def run(self, mbs, overlap=False, timeout=20000, trace=None):
        d, r = self.dut, self.r
        seq = merge(mbs, r, overlap)
        beats = deque()
        co_exp = {b: deque() for b in range(27)}
        ro_exp = {b: deque() for b in range(24)}
        for mb in mbs:
            self.qps.add(mb.qp)
            for b, o in sorted(mb.out.items()):
                rows = 1 if b >= 25 else 4
                n = 4
                co_exp[b].append((mb, [o["levels"][n * y:n * y + n] for y in range(rows)], o["tc"]))
                if o["recon"] is not None:
                    ro_exp[b].append((mb, o["recon"]))
        # DC levels in the model come in the same MB order per index
        for m, b in seq:
            src, pred = m.blocks[b]
            for y in range(4):
                beats.append(dict(src=pack(src[4 * y:4 * y + 4], 8), pred=pack(pred[4 * y:4 * y + 4], 8),
                                  blk=b, qp=m.qp, i16=int(m.kind == I16 and b < 16), inter=int(m.kind == P)))
        co_row = {b: 0 for b in range(27)}
        n_left = sum(len(q) for q in co_exp.values()) + sum(len(q) for q in ro_exp.values())
        cur = None              # beat on the input bus
        s_in = s_co = s_ro = None
        idle = 0
        while True:
            await FallingEdge(d.clk)
            self.cyc += 1
            progressed = False
            # ---- transfers of the last rising edge
            if s_in:
                if trace is not None:
                    trace.append(("in", self.cyc, cur))
                cur = None
                progressed = True
            if s_co:
                data, blk, row, last, tc = s_co
                assert co_exp[blk], f"unexpected coefficient row for block {blk}"
                mb, rows, etc = co_exp[blk][0]
                want_last = row == len(rows) - 1
                assert row == co_row[blk], f"blk {blk}: row {row}, expected {co_row[blk]}"
                assert data == rows[row], (f"blk {blk} row {row} ({mb.kind} QP {mb.qp}): levels {data}, "
                                           f"model {rows[row]}")
                assert last == want_last, f"blk {blk} row {row}: last {last}"
                self.rows_checked += 1
                if last:
                    assert tc == etc, f"blk {blk} ({mb.kind} QP {mb.qp}): TotalCoeff {tc}, model {etc}"
                    co_exp[blk].popleft()
                    co_row[blk] = 0
                    n_left -= 1
                else:
                    co_row[blk] += 1
                progressed = True
            if s_ro:
                data, blk = s_ro
                assert ro_exp[blk], f"unexpected recon for block {blk}"
                mb, want = ro_exp[blk].popleft()
                assert data == want, f"blk {blk} ({mb.kind} QP {mb.qp}): recon {data}, model {want}"
                if trace is not None:
                    trace.append(("ro", self.cyc, blk))
                self.blocks_checked += 1
                n_left -= 1
                progressed = True
            if not beats and cur is None and n_left == 0:
                break
            idle = 0 if progressed else idle + 1
            if idle >= timeout:
                self.dump()
            assert idle < timeout, f"no progress for {timeout} cycles ({n_left} outputs pending)"
            # ---- drive
            if cur is None and beats and r.random() < self.p_in:
                cur = beats.popleft()
            if cur is not None:
                d.in_valid.value = 1
                d.in_src.value = cur["src"]
                d.in_pred.value = cur["pred"]
                d.in_blk.value = cur["blk"]
                d.in_qp.value = cur["qp"]
                d.in_i16.value = cur["i16"]
                d.in_inter.value = cur["inter"]
            else:
                d.in_valid.value = 0
            co_rdy = int(r.random() < self.p_co)
            ro_rdy = int(r.random() < self.p_ro)
            d.co_ready.value = co_rdy
            d.ro_ready.value = ro_rdy
            await ReadOnly()
            s_in = cur is not None and int(d.in_ready.value)
            s_co = None
            if co_rdy and int(d.co_valid.value):
                s_co = (unpack_s(int(d.co_data.value), 16, 4), int(d.co_blk.value), int(d.co_row.value),
                        int(d.co_last.value), int(d.co_tc.value))
            s_ro = None
            if ro_rdy and int(d.ro_valid.value):
                w = int(d.ro_data.value)
                s_ro = ([(w >> (8 * i)) & 255 for i in range(16)], int(d.ro_blk.value))
        await FallingEdge(d.clk)
        await FallingEdge(d.clk)
        n_err = int(d.sim_n_err.value)
        assert n_err == 0, f"protocol checkers report {n_err} errors"

    def dump(self):
        d = self.dut
        names = ["in_ready", "slot_busy", "busy", "owner", "rq", "cf_valid", "cf_tag", "co_issued", "co_rd_cnt",
                 "u_ldc.st", "u_ldc.coll_full", "u_cdc_b.st", "u_cdc_b.coll_full", "u_cdc_r.st",
                 "u_cdc_r.coll_full", "u_inv.rd_act", "u_inv.complete", "u_inv.sdcsep", "u_inv.rf_issued",
                 "ro_rd_cnt", "u_inv.dcok", "u_fwd.in_rows", "u_fwd.cf_rd_cnt", "u_fwd.in_row"]
        for nm in names:
            h = d
            for part in nm.split("."):
                h = getattr(h, part)
            try:
                v = hex(int(h.value))
            except ValueError:
                v = str(h.value)
            d._log.info("  %s = %s", nm, v)

    def report(self, name):
        self.dut._log.info("%s: %d blocks reconstructed, %d level rows checked, QPs %d-%d (%d), "
                           "%d cycles, max slot latency %d, checker errors %d", name, self.blocks_checked,
                           self.rows_checked, min(self.qps), max(self.qps), len(self.qps), self.cyc,
                           int(self.dut.sim_max_lat.value), int(self.dut.sim_n_err.value))


def n(k):
    return max(1, int(k * SCALE))


@cocotb.test()
async def t1_smoke(dut):
    """A few I4x4 MBs at QP 28, no gaps, no back-pressure."""
    r = random.Random(SEED)
    run = Run(dut, r, 1.0, 1.0, 1.0)
    await run.reset()
    await run.run([Mb(r, I4, 28) for _ in range(3)])
    run.report("smoke")


@cocotb.test()
async def t2_ac_all_qp(dut):
    """I4x4 and P MBs (luma with own DC, chroma DC path), every QP 0..51,
    random content, random gaps and back-pressure."""
    r = random.Random(SEED + 1)
    run = Run(dut, r)
    await run.reset()
    mbs = []
    for qp in range(52):
        for _ in range(n(1)):
            mbs += [Mb(r, I4, qp), Mb(r, P, qp)]
    await run.run(mbs)
    run.report("ac_all_qp")


@cocotb.test()
async def t3_i16_all_qp(dut):
    """I16x16 MBs (luma DC Hadamard path) at every QP 0..51."""
    r = random.Random(SEED + 2)
    run = Run(dut, r)
    await run.reset()
    mbs = [Mb(r, I16, qp) for qp in range(52) for _ in range(n(2))]
    await run.run(mbs)
    run.report("i16_all_qp")


@cocotb.test()
async def t4_extremes(dut):
    """Directed extremes: +-255 residuals, flat +-255 (DC clamp at low QP),
    coefficient-maximising patterns, all-zero blocks, at QP 0-5, 24-29, 46-51."""
    r = random.Random(SEED + 3)
    run = Run(dut, r)
    await run.reset()
    mbs = []
    for qp in list(range(6)) + list(range(24, 30)) + list(range(46, 52)):
        for content in ("extreme", "dcmax", "coefmax", "zero"):
            for kind in (I4, I16, P):
                mbs.append(Mb(r, kind, qp, content))
    await run.run(mbs, overlap=True)
    run.report("extremes")


@cocotb.test()
async def t5_mixed_overlap(dut):
    """Random MB types and QPs, consecutive MBs interleaved, heavy back-pressure."""
    r = random.Random(SEED + 4)
    run = Run(dut, r, p_in=0.9, p_co=0.35, p_ro=0.35)
    await run.reset()
    mbs = [Mb(r, r.choice((I4, I16, P)), r.randrange(52)) for _ in range(n(120))]
    await run.run(mbs, overlap=True)
    run.report("mixed_overlap")


@cocotb.test()
async def t6_latency_throughput(dut):
    """No gaps, no back-pressure: loop latency L of a single I4x4-style block
    and sustained input rate (rows/cycle) per MB type."""
    r = random.Random(SEED + 5)
    run = Run(dut, r, 1.0, 1.0, 1.0)
    await run.reset()
    # L: one luma block of an I4x4 MB per run (the DUT drains between them)
    lat = set()
    for qp in (0, 28, 51):
        mb = Mb(r, I4, qp)
        mb.order = [5]
        mb.out = {5: mb.out[5]}
        # only block 5 is sent; its levels/recon are as in the full MB
        tr = []
        await run.run([mb], trace=tr)
        t_last = [c for k, c, _ in tr if k == "in"][-1]
        t_ro = [c for k, c, _ in tr if k == "ro"][0]
        lat.add(t_ro - t_last)
    dut._log.info("loop latency L (edge accepting row 3 -> edge transferring the recon block): %s cycles",
                  sorted(lat))
    wave = sorted(range(16), key=lambda b: (sum(xf.blk_xy(b)), xf.blk_xy(b)[1])) + list(range(16, 24))
    for kind, order in ((I4, "random"), (I16, "random"), (P, "random"),
                        (I4, "wavefront"), (I16, "wavefront"), (P, "wavefront")):
        tr = []
        mbs = [Mb(r, kind, r.randrange(52)) for _ in range(n(30))]
        if order == "wavefront":        # luma by anti-diagonal (spec D1), then Cb, Cr
            for m in mbs:
                m.order = list(wave)
        await run.run(mbs, trace=tr)
        ins = [c for k, c, _ in tr if k == "in"]
        ros = [c for k, c, _ in tr if k == "ro"]
        rate = (len(ins) - 1) / (ins[-1] - ins[0])
        dut._log.info("%s, %s block order: %d MBs, %d rows in %d cycles = %.3f rows/cycle (%.1f cycles/MB); "
                      "last recon %d cycles after the last row in", kind, order, len(mbs), len(ins),
                      ins[-1] - ins[0], rate, (ins[-1] - ins[0]) / len(mbs), ros[-1] - ins[-1])
    run.report("latency_throughput")
