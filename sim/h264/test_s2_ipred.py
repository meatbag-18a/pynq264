"""S2 intra predictor + wavefront scheduler (rtl/h264/s2/s2_ipred.v) driving
the S2 transform loop (s2_xform), against the models
sim/h264/models/intra.py + xform.py (Phase 6b R3). Harness:
sim/h264/tb/ipred_tb.v (with a context-store memory model).

Whole small pictures go through MB by MB: MB records (modes from the model's
decision or random legal modes) and source pixels in, with random gaps;
levels and reconstruction out, with random back-pressure. Checked:
  * every row s2_xform accepts: source and prediction == the model's
    (prediction from the model's reconstruction);
  * every level row / TotalCoeff (co_*) and reconstructed block (rec_*,
    with its MB position) == the model;
  * dependencies: no block is issued (row 0 accepted by s2_xform) before
    the reconstruction of every block its prediction reads has left on
    rec_* (I4x4: left and top 4x4 blocks, the left MB's x = 3 column, the
    bottom row of the MB above; I16 / chroma: the left MB's right column
    and the MB above's bottom row);
  * the protocol checkers (vr_check on every port, liveness, internal
    invariants) report 0 errors;
  * end to end: the RTL's levels are written as a stream (bitstream.py),
    ffmpeg decodes it with no message, and the decoded picture == the
    RTL's reconstruction.
Also measured (no gaps, no back-pressure): the latency the predictor adds
to the loop and cycles per MB for I4x4 and I16 MBs.
"""
import os
import random
import subprocess
import sys
import tempfile
from collections import deque
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly

sys.path.insert(0, str(Path(__file__).resolve().parent / "models"))
import bitstream as bs  # noqa: E402
import intra  # noqa: E402
import xform as xf  # noqa: E402

SEED = int(os.environ.get("IP_SEED", "1"))
SCALE = float(os.environ.get("IP_SCALE", "1"))


def n(k):
    return max(1, int(k * SCALE))


def pack(vals, bits):
    w = 0
    for i, v in enumerate(vals):
        w |= (v & ((1 << bits) - 1)) << (bits * i)
    return w


def unpack_s(w, bits, cnt):
    out = []
    for i in range(cnt):
        v = (w >> (bits * i)) & ((1 << bits) - 1)
        out.append(v - (1 << bits) if v >> (bits - 1) else v)
    return out


class Job:
    """One picture: source, model outputs, MB records."""

    def __init__(self, r, mbw, mbh, qp, chooser, content="mixed", src=None):
        self.mbw, self.mbh, self.qp = mbw, mbh, qp
        self.src = src or intra.synth_picture(r, mbw, mbh, content)
        self.outs, self.rec = intra.encode_frame(self.src, qp, chooser, rng=r)
        self.chooser = chooser
        self.rtl_rec = intra.Pic(mbw, mbh)
        self.rtl_levels = {}        # (mb index, out blk) -> raster levels


def luma_xy(b):
    return xf.blk_xy(b)


def deps(job, m, b):
    """(mb index in job, blk) whose reconstruction block b of MB m reads."""
    mo = job.outs[m]
    mbx, mby, w = mo.mbx, mo.mby, job.mbw
    out = []
    if b < 16:
        if mo.dec.kind == intra.I4:
            x, y = luma_xy(b)
            if x > 0:
                out.append((m, intra.xy_blk(x - 1, y)))
            elif mbx > 0:
                out.append((m - 1, intra.xy_blk(3, y)))
            if y > 0:
                out.append((m, intra.xy_blk(x, y - 1)))
            elif mby > 0:
                out.append((m - w, intra.xy_blk(x, 3)))
        else:
            if mbx > 0:
                out += [(m - 1, intra.xy_blk(3, y)) for y in range(4)]
            if mby > 0:
                out += [(m - w, intra.xy_blk(x, 3)) for x in range(4)]
            if mbx > 0 and mby > 0:
                out.append((m - w - 1, 15))
    else:
        base = 16 if b < 20 else 20
        if mbx > 0:
            out += [(m - 1, base + 1), (m - 1, base + 3)]
        if mby > 0:
            out += [(m - w, base + 2), (m - w, base + 3)]
        if mbx > 0 and mby > 0:
            out.append((m - w - 1, base + 3))
    return out


class Bench:
    def __init__(self, dut, r, p_mb=0.8, p_sp=0.85, p_co=0.7, p_rec=0.7):
        self.dut, self.r = dut, r
        self.p_mb, self.p_sp, self.p_co, self.p_rec = p_mb, p_sp, p_co, p_rec
        self.cyc = 0
        self.n_rows = self.n_blocks = self.n_lvl = self.n_mbs = 0
        self.slack = {}             # issue - last dependency recon (cycles) -> count
        self.s1 = hasattr(dut, "frm_valid")     # integration harness: S1 makes the MB records
        self.n_dec = 0

    async def reset(self):
        d = self.dut
        cocotb.start_soon(Clock(d.clk, 10, unit="ns").start())
        ins = ([d.frm_valid, d.frm_mbw, d.frm_mbh, d.frm_qp, d.sp1_valid, d.sp1_data] if self.s1 else
               [d.mb_valid, d.mb_x, d.mb_y, d.mb_i16, d.mb_i4modes, d.mb_i16mode, d.mb_cmode, d.mb_qp])
        for s in ins + [d.sp_valid, d.sp_data, d.co_ready, d.rec_ready]:
            s.value = 0
        d.rst.value = 1
        for _ in range(4):
            await FallingEdge(d.clk)
        d.rst.value = 0

    async def run(self, jobs, timeout=3000, trace=None):
        d, r = self.dut, self.r
        mbq, spq = deque(), deque()
        frmq, sp1q, dec_exp = deque(), deque(), deque()
        x_exp = {b: deque() for b in range(24)}       # (gid, rows src, rows pred)
        co_exp = {b: deque() for b in range(27)}
        rec_exp = {b: deque() for b in range(24)}
        gid_of = {}                                   # gid -> (job, m)
        gid = 0
        for job in jobs:
            frmq.append((job.mbw, job.mbh, job.qp))
            for m, mo in enumerate(job.outs):
                gid_of[gid] = (job, m)
                dec = mo.dec
                mbq.append(dict(x=mo.mbx, y=mo.mby, i16=int(dec.kind == intra.I16),
                                modes=pack(dec.i4modes, 2), i16m=dec.i16mode, cm=dec.cmode, qp=job.qp))
                dec_exp.append((gid, dec))
                X, Y = 16 * mo.mbx, 16 * mo.mby
                for row in range(16):
                    sp1q.append(pack(job.src.y.row(X, Y + row, 16), 8))
                for row in range(8):
                    sp1q.append(pack(job.src.u.row(8 * mo.mbx, 8 * mo.mby + row, 8)
                                     + job.src.v.row(8 * mo.mbx, 8 * mo.mby + row, 8), 8))
                for row in range(16):
                    for bx in range(4):
                        spq.append(pack(job.src.y.row(X + 4 * bx, Y + row, 4), 8))
                for pl in (job.src.u, job.src.v):
                    for row in range(8):
                        for bx in range(2):
                            spq.append(pack(pl.row(8 * mo.mbx + 4 * bx, 8 * mo.mby + row, 4), 8))
                for b in range(24):
                    s, p = mo.src[b], mo.pred[b]
                    x_exp[b].append((gid, [pack(s[4 * k:4 * k + 4], 8) for k in range(4)],
                                     [pack(p[4 * k:4 * k + 4], 8) for k in range(4)]))
                    rec_exp[b].append((gid, mo.out[b]["recon"], mo.mbx, mo.mby))
                for b, o in sorted(mo.out.items()):
                    rows = 1 if b >= 25 else 4
                    co_exp[b].append((gid, [o["levels"][4 * k:4 * k + 4] for k in range(rows)], o["tc"]))
                gid += 1
        n_left = sum(len(q) for q in co_exp.values()) + sum(len(q) for q in rec_exp.values())
        x_row = {b: 0 for b in range(24)}
        co_row = {b: 0 for b in range(27)}
        rec_t = {}                                    # (gid, blk) -> cycle of the recon transfer
        if self.s1:
            mbq.clear()
        else:
            frmq.clear()
            sp1q.clear()
            dec_exp.clear()
        cur_mb = cur_sp = cur_frm = cur_sp1 = None
        s_mb = s_sp = s_co = s_rec = s_x = s_frm = s_sp1 = s_dec = None
        idle = 0
        while True:
            await FallingEdge(d.clk)
            self.cyc += 1
            prog = False
            if s_mb:
                cur_mb = None
                prog = True
            if s_sp:
                cur_sp = None
                prog = True
            if s_frm:
                cur_frm = None
                prog = True
            if s_sp1:
                cur_sp1 = None
                prog = True
            if s_dec:
                assert dec_exp, "unexpected MB record from S1"
                g, want = dec_exp.popleft()
                job, m = gid_of[g]
                mo = job.outs[m]
                x, y, i16, modes, i16m, cm, c4, c16, cc = s_dec
                got = (x, y, "I16" if i16 else "I4", [(modes >> (2 * b)) & 3 for b in range(16)], i16m, cm)
                exp = (mo.mbx, mo.mby, want.kind, want.i4modes, want.i16mode, want.cmode)
                assert (c4, c16, cc) == (want.cost4, want.cost16, want.costc), \
                    (f"MB {m} ({mo.mbx},{mo.mby}) QP {job.qp}: S1 costs I4 {c4} I16 {c16} chroma {cc}, "
                     f"model {want.cost4} {want.cost16} {want.costc}")
                assert got == exp, f"MB {m} QP {job.qp}: S1 record {got}, model {exp}"
                self.n_dec += 1
                if trace is not None:
                    trace.append(("mb", self.cyc, g, -1))
                prog = True
            if s_x:
                src, pred, blk = s_x
                assert x_exp[blk], f"unexpected s2_xform input row for block {blk}"
                g, srows, prows = x_exp[blk][0]
                job, m = gid_of[g]
                k = x_row[blk]
                if k == 0:
                    tdep = [rec_t.get((g - m + dm, db)) for dm, db in deps(job, m, blk)]
                    assert all(t is not None for t in tdep), \
                        (f"MB {m} ({job.outs[m].mbx},{job.outs[m].mby}) {job.outs[m].dec.kind} blk {blk} issued "
                         f"before its neighbours' recon: {[dd for dd, t in zip(deps(job, m, blk), tdep) if t is None]}")
                    if tdep:
                        sl = self.cyc - max(tdep)
                        self.slack[sl] = self.slack.get(sl, 0) + 1
                    if trace is not None:
                        trace.append(("x", self.cyc, g, blk))
                assert src == srows[k], f"MB {m} blk {blk} row {k}: source {src:08x}, want {srows[k]:08x}"
                assert pred == prows[k], (f"MB {m} ({job.outs[m].mbx},{job.outs[m].mby}) {job.outs[m].dec} "
                                          f"blk {blk} row {k}: pred {pred:08x}, model {prows[k]:08x}")
                self.n_rows += 1
                if k == 3:
                    x_exp[blk].popleft()
                    x_row[blk] = 0
                else:
                    x_row[blk] = k + 1
                prog = True
            if s_co:
                data, blk, row, last, tc = s_co
                assert co_exp[blk], f"unexpected level row for block {blk}"
                g, rows, etc = co_exp[blk][0]
                job, m = gid_of[g]
                assert row == co_row[blk] and data == rows[row], \
                    f"MB {m} blk {blk} row {row}: levels {data}, model {rows[co_row[blk]]}"
                assert last == (row == len(rows) - 1)
                job.rtl_levels.setdefault((m, blk), []).extend(data)
                if last:
                    assert tc == etc, f"MB {m} blk {blk}: TotalCoeff {tc}, model {etc}"
                    co_exp[blk].popleft()
                    co_row[blk] = 0
                    n_left -= 1
                    self.n_lvl += 1
                else:
                    co_row[blk] += 1
                prog = True
            if s_rec:
                data, blk, mbx, mby = s_rec
                assert rec_exp[blk], f"unexpected recon for block {blk}"
                g, want, wx, wy = rec_exp[blk].popleft()
                job, m = gid_of[g]
                assert (mbx, mby) == (wx, wy), f"recon blk {blk}: MB ({mbx},{mby}), want ({wx},{wy})"
                assert data == want, f"MB {m} ({wx},{wy}) blk {blk}: recon {data}, model {want}"
                rec_t[(g, blk)] = self.cyc
                if trace is not None:
                    trace.append(("rec", self.cyc, g, blk))
                # RTL reconstruction into the RTL picture
                if blk < 16:
                    bx, by = luma_xy(blk)
                    pl, X, Y = job.rtl_rec.y, 16 * mbx + 4 * bx, 16 * mby + 4 * by
                else:
                    c = blk - 16
                    pl = job.rtl_rec.u if c < 4 else job.rtl_rec.v
                    X, Y = 8 * mbx + 4 * (c & 1), 8 * mby + 4 * ((c >> 1) & 1)
                for i in range(16):
                    pl.put(X + (i & 3), Y + (i >> 2), data[i])
                self.n_blocks += 1
                n_left -= 1
                prog = True
            if (not mbq and not spq and not frmq and not sp1q and cur_mb is None and cur_sp is None
                    and cur_frm is None and cur_sp1 is None and n_left == 0):
                break
            idle = 0 if prog else idle + 1
            assert idle < timeout, f"no progress for {timeout} cycles ({n_left} outputs pending)"
            # ---- drive
            if self.s1:
                if cur_frm is None and frmq:
                    cur_frm = frmq.popleft()
                d.frm_valid.value = int(cur_frm is not None)
                if cur_frm is not None:
                    d.frm_mbw.value, d.frm_mbh.value, d.frm_qp.value = cur_frm
                if cur_sp1 is None and sp1q and r.random() < self.p_mb:
                    cur_sp1 = sp1q.popleft()
                d.sp1_valid.value = int(cur_sp1 is not None)
                if cur_sp1 is not None:
                    d.sp1_data.value = cur_sp1
            elif cur_mb is None and mbq and r.random() < self.p_mb:
                cur_mb = mbq.popleft()
            if cur_mb is not None:
                d.mb_valid.value = 1
                d.mb_x.value = cur_mb["x"]
                d.mb_y.value = cur_mb["y"]
                d.mb_i16.value = cur_mb["i16"]
                d.mb_i4modes.value = cur_mb["modes"]
                d.mb_i16mode.value = cur_mb["i16m"]
                d.mb_cmode.value = cur_mb["cm"]
                d.mb_qp.value = cur_mb["qp"]
            elif not self.s1:
                d.mb_valid.value = 0
            if cur_sp is None and spq and r.random() < self.p_sp:
                cur_sp = spq.popleft()
            d.sp_valid.value = int(cur_sp is not None)
            if cur_sp is not None:
                d.sp_data.value = cur_sp
            co_rdy = int(r.random() < self.p_co)
            rec_rdy = int(r.random() < self.p_rec)
            d.co_ready.value = co_rdy
            d.rec_ready.value = rec_rdy
            await ReadOnly()
            s_mb = cur_mb is not None and int(d.mb_ready.value)
            s_frm = s_sp1 = s_dec = None
            if self.s1:
                s_frm = cur_frm is not None and int(d.frm_ready.value)
                s_sp1 = cur_sp1 is not None and int(d.sp1_ready.value)
                if int(d.mon_mb.value):
                    s_dec = tuple(int(v.value) for v in (d.mon_mbx, d.mon_mby, d.mon_i16, d.mon_modes, d.mon_i16m,
                                                        d.mon_cm, d.mon_cost4, d.mon_cost16, d.mon_costc))
            s_sp = cur_sp is not None and int(d.sp_ready.value)
            s_x = None
            if int(d.mon_xfer.value):
                s_x = (int(d.mon_src.value), int(d.mon_pred.value), int(d.mon_blk.value))
            s_co = None
            if co_rdy and int(d.co_valid.value):
                s_co = (unpack_s(int(d.co_data.value), 16, 4), int(d.co_blk.value), int(d.co_row.value),
                        int(d.co_last.value), int(d.co_tc.value))
            s_rec = None
            if rec_rdy and int(d.rec_valid.value):
                w = int(d.rec_data.value)
                s_rec = ([(w >> (8 * i)) & 255 for i in range(16)], int(d.rec_blk.value),
                         int(d.rec_mbx.value), int(d.rec_mby.value))
        for _ in range(3):
            await FallingEdge(d.clk)
        n_err = int(d.sim_n_err.value)
        assert n_err == 0, f"protocol checkers report {n_err} errors"
        for job in jobs:
            assert job.rtl_rec.yuv() == job.rec.yuv(), "RTL picture != model picture"
            self.n_mbs += len(job.outs)

    def report(self, name):
        sl = sorted(self.slack.items())
        self.dut._log.info("%s: %d MBs (%d S1 records checked), %d xform rows (src+pred) checked, %d level blocks, "
                           "%d recon blocks, %d cycles; issue - last dependency recon: min %s cycles; checker "
                           "errors %d", name, self.n_mbs, self.n_dec, self.n_rows, self.n_lvl, self.n_blocks, self.cyc,
                           sl[0][0] if sl else "-", int(self.dut.sim_n_err.value))


def ffmpeg_check(dut, jobs):
    """Stream from the RTL's levels; ffmpeg decode must equal the RTL recon."""
    by_size = {}
    for j in jobs:
        by_size.setdefault((j.mbw, j.mbh), []).append(j)
    n_pics = 0
    for (mbw, mbh), js in by_size.items():
        data = bytearray(bs.headers(bs.FrameParams(mbw, mbh)))
        for i, j in enumerate(js):
            mbs = []
            for m, mo in enumerate(j.outs):
                rtl = intra.MbOut(mo.mbx, mo.mby, mo.dec, j.qp)
                for blk in range(27):
                    if (m, blk) in j.rtl_levels:
                        rtl.out[blk] = dict(levels=j.rtl_levels[(m, blk)])
                mbs.append(intra.mb_record(rtl))
            fp = bs.FrameParams(mbw, mbh, idr=True, idr_pic_id=i, qp=j.qp)
            data += bs.slice_nal(fp, mbs)
        tmp = Path(tempfile.mkdtemp(prefix="r3_", dir="/tmp/claude-1000"))
        path = tmp / "rtl.264"
        path.write_bytes(bytes(data))
        p = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-xerror", "-err_detect", "explode", "-i",
                            str(path), "-f", "rawvideo", "-pix_fmt", "yuv420p", "-"], capture_output=True)
        path.unlink()
        tmp.rmdir()
        assert p.returncode == 0 and not p.stderr.strip(), f"ffmpeg: {p.stderr.decode(errors='replace')[:300]}"
        size = 384 * mbw * mbh
        assert len(p.stdout) == size * len(js), f"ffmpeg decoded {len(p.stdout) // size} of {len(js)} pictures"
        for i, j in enumerate(js):
            assert p.stdout[size * i:size * (i + 1)] == j.rtl_rec.yuv(), \
                f"{mbw}x{mbh} picture {i}: ffmpeg decode != RTL reconstruction"
        n_pics += len(js)
    dut._log.info("ffmpeg: %d pictures from RTL levels decode == RTL reconstruction", n_pics)


@cocotb.test()
async def t1_smoke(dut):
    """One 2x2-MB picture, model decisions, QP 28, no gaps or back-pressure."""
    r = random.Random(SEED)
    b = Bench(dut, r, 1, 1, 1, 1)
    await b.reset()
    jobs = [Job(r, 2, 2, 28, "model")]
    await b.run(jobs)
    b.report("smoke")
    ffmpeg_check(dut, jobs)


@cocotb.test()
async def t2_random_modes(dut):
    """Random legal modes (every I4x4 / I16 / chroma mode at corners, edges,
    inside) on small pictures of several shapes, random QPs, random gaps and
    back-pressure; ffmpeg on the RTL's output."""
    r = random.Random(SEED + 1)
    b = Bench(dut, r)
    await b.reset()
    jobs = []
    for _ in range(n(3)):
        for mbw, mbh in ((1, 1), (2, 1), (1, 3), (2, 3), (3, 2), (4, 3)):
            jobs.append(Job(r, mbw, mbh, r.randrange(52), "random", r.choice(("mixed", "noise", "flat"))))
    await b.run(jobs)
    b.report("random_modes")
    ffmpeg_check(dut, jobs)


@cocotb.test()
async def t3_model_frames(dut):
    """Model decisions on structured content: 64x48 and 176x144 pictures at
    several QPs; ffmpeg on the RTL's output."""
    r = random.Random(SEED + 2)
    b = Bench(dut, r, 0.9, 0.9, 0.8, 0.8)
    await b.reset()
    jobs = [Job(r, 4, 3, qp, "model", c) for qp, c in ((4, "mixed"), (22, "mixed"), (37, "noisy"), (51, "mixed"))]
    jobs += [Job(r, 11, 9, qp, "model") for qp in (26, 12)[:n(2)]]
    await b.run(jobs)
    b.report("model_frames")
    ffmpeg_check(dut, jobs)


@cocotb.test()
async def t4_backpressure(dut):
    """Heavy back-pressure on levels and recon, sparse input."""
    r = random.Random(SEED + 3)
    b = Bench(dut, r, 0.4, 0.5, 0.3, 0.3)
    await b.reset()
    jobs = [Job(r, mbw, mbh, r.randrange(52), r.choice(("model", "random")))
            for mbw, mbh in ((3, 3), (1, 4), (5, 2))[:n(3)]]
    await b.run(jobs, timeout=5000)
    b.report("backpressure")


@cocotb.test()
async def t5_throughput(dut):
    """No gaps, no back-pressure: cycles per MB for all-I4x4 and all-I16
    pictures (8x3 MBs), and the latency the predictor adds to the loop."""
    r = random.Random(SEED + 4)
    b = Bench(dut, r, 1, 1, 1, 1)
    await b.reset()

    def all_kind(kind):
        def ch(mbx, mby):
            d = intra.random_decision(r, mbx, mby)
            while d.kind != kind:
                d = intra.random_decision(r, mbx, mby)
            return d
        return ch
    for kind in (intra.I4, intra.I16):
        tr = []
        job = Job(r, 8, 3, 28, all_kind(kind))
        await b.run([job], trace=tr)
        xs = [c for k, c, g, blk in tr if k == "x"]
        firsts = {}
        for k, c, g, blk in tr:
            if k == "x":
                firsts.setdefault(g, c)
        n_mb = len(job.outs)
        steady = (firsts[n_mb - 1] - firsts[n_mb // 3]) / (n_mb - 1 - n_mb // 3)
        dut._log.info("%s: %d MBs, first issue -> last issue %d cycles = %.1f cycles/MB overall, "
                      "steady %.1f cycles/MB (MB start to MB start, MBs %d..%d)", kind, n_mb, xs[-1] - xs[0],
                      (xs[-1] - xs[0]) / n_mb, steady, n_mb // 3, n_mb - 1)
    sl = sorted(b.slack.items())
    dut._log.info("issue (row 0 accepted) - last needed recon transfer: %s", sl[:6])
    b.report("throughput")
