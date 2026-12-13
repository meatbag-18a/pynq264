"""Bench of the reference store blocks (Phase 6b Track P, P1): p_refwin
(window cache, refill controller, aligner) and p_recwr (recon -> MB-tiled
384-B writes), harness tb/refwin_tb.v, against sim/h264/models/refstore.py.

A picture sequence goes through the reference store as in the core: picture
f is written by p_recwr (S2's recon port played by the bench: 4x4 blocks of
up to 3 MBs interleaved, random order and gaps) to REF[f mod 2], and P
picture f reads REF[(f + 1) mod 2] (AddrMap.bases) through p_refwin while
the bench plays S1: per MB it waits for win_ok, then issues random luma
reads (4 x 16 px at even x, y, or with RW_ODD=1 and the harness at EVEN=0
any x, y, anywhere in the MB's +-32 x +-16
search window inside the picture) and chroma reads (8 px of a line), and
finally pulses s1_done. Memory: refmem.RefMem (random latency, gaps, <= 4
outstanding, poison). Checked:
  * every read returns the reference picture's samples;
  * written tiles == refstore.pack_mb of the picture, wr_last, poison;
  * refill order == refstore.refill_order, one read per tile per picture;
  * the overwrite rule at the first beat of every tile (tile (c, r) only
    once S1 finished last_user(c, r - 3)), and "S1 starts an MB only when
    its window is resident" (refstore window rule, tiles valid at their
    last beat), as in refstore.WindowCache;
  * protocol checkers on all channels, RTL error counters.

    sim/h264/run.py p_refwin
    sim/h264/run_variant.py p_refwin BUG=1      # 1..4 must fail
    RW_ROWBANK=0 sim/h264/run_variant.py p_refwin ROWBANK=0 --expect-pass                 # rows in block order
    RW_ROWBANK=0 RW_ODD=1 sim/h264/run_variant.py p_refwin ROWBANK=0 EVEN=0 --expect-pass  # general aligner
    RW_ODDX=1 sim/h264/run_variant.py p_refwin ODDX=1 --expect-pass  # task Q2: any x, y, rows in row-bank
                                                                     # order + ly_rot, 9-sample chroma reads
    RW_ODDX=1 sim/h264/run_variant.py p_refwin ODDX=1 BUG=7          # must fail (also BUG=3, 5)
"""
import os
import random
import sys
from collections import deque
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, RisingEdge, ReadOnly

sys.path.insert(0, str(Path(__file__).resolve().parent / "models"))
import intra  # noqa: E402
import refstore  # noqa: E402
from refmem import RefMem  # noqa: E402

SEED = int(os.environ.get("RW_SEED", "1"))
QUICK = int(os.environ.get("RW_QUICK", "0"))      # 1: a few shapes only (busy VM)
ODDX = int(cocotb.top.ODDX.value)                  # 1: harness ODDX=1 (the default; rows in row-bank order, 72-bit chroma)
assert int(os.environ.get("RW_ODDX", ODDX)) == ODDX, "RW_ODDX disagrees with the harness's ODDX"
ODD = int(os.environ.get("RW_ODD", "0")) or ODDX  # 1: luma reads at any x, y (harness EVEN=0 or ODDX=1)
RB = int(os.environ.get("RW_ROWBANK", "1")) or ODDX     # rows in row-bank order + ly_rot (harness ROWBANK=1 / ODDX=1)


def luma_want(ref, x, y):
    """Expected ly_data (+ ly_rot, ly_rot_rep above bit 512). Row-bank order: row
    j is the line with line mod 4 = j, i.e. block row (j - y) mod 4."""
    if not RB:
        return sum(ref.y.get(x + i % 16, y + i // 16) << (8 * i) for i in range(64)) | 0b11100100 << 514
    v = sum(ref.y.get(x + i % 16, y + ((i // 16 - y) & 3)) << (8 * i) for i in range(64))
    return v | (y & 3) << 512 | sum(((j - y) & 3) << (514 + 2 * j) for j in range(4))


def chroma_want(pl, x, y, mbx):
    """8 samples; with ODDX the 9th too when it is inside the picture and
    the MB's window (columns mbx - 2 .. mbx + 2), as it is for every MV in
    the +-32 range (a half-sample position has |MV x| <= 31)."""
    n = 9 if ODDX and x + 8 < pl.w and x + 8 <= 8 * mbx + 23 else 8
    return n, sum(pl.get(x + i, y) << (8 * i) for i in range(n))


def rand_pic(r, mbw, mbh):
    return intra.Pic(mbw, mbh, [r.randrange(256) for _ in range(256 * mbw * mbh)],
                     [r.randrange(256) for _ in range(64 * mbw * mbh)],
                     [r.randrange(256) for _ in range(64 * mbw * mbh)])


def blk_pixels(pic, mbx, mby, b):
    """S2 recon beat of block b (0-15 luma4x4BlkIdx, 16-23 chroma)."""
    if b < 16:
        bx, by = ((b >> 2) & 1) << 1 | (b & 1), ((b >> 3) & 1) << 1 | ((b >> 1) & 1)
        pl, x0, y0 = pic.y, 16 * mbx + 4 * bx, 16 * mby + 4 * by
    else:
        ci = b & 3
        pl = pic.u if b < 20 else pic.v
        x0, y0 = 8 * mbx + 4 * (ci & 1), 8 * mby + 4 * (ci >> 1)
    v = 0
    for y in range(4):
        for x in range(4):
            v |= pl.get(x0 + x, y0 + y) << (8 * (x + 4 * y))
    return v


class Tracker:
    """Window legality, from the memory side (refstore.WindowCache rules)."""

    def __init__(self, bench, am, mbw, mbh, ref_base):
        self.b, self.am, self.mbw, self.mbh, self.base = bench, am, mbw, mbh, ref_base
        self.slot = [[None] * mbw for _ in range(3)]    # (row, arrived)
        self.finished = -1
        self.order = []

    def tile(self, addr):
        k = (addr - self.base) // refstore.MB_BYTES
        assert (addr - self.base) % refstore.MB_BYTES == 0 and 0 <= k < self.mbw * self.mbh, hex(addr)
        return k % self.mbw, k // self.mbw

    def first(self, addr):
        c, r = self.tile(addr)
        self.order.append((c, r))
        old = self.slot[r % 3][c]
        if old is not None and old[0] != r:
            if refstore.last_user(c, old[0], self.mbw, self.mbh) > self.finished:
                self.b.fail("overwrite rule: tile (%d, %d) over row %d, S1 finished %d" % (c, r, old[0], self.finished))
        self.slot[r % 3][c] = (r, False)

    def last(self, addr):
        c, r = self.tile(addr)
        self.slot[r % 3][c] = (r, True)

    def begin(self, mbx, mby):
        for dr in (-1, 0, 1):
            for dc in range(-2, 3):
                c, r = mbx + dc, mby + dr
                if 0 <= c < self.mbw and 0 <= r < self.mbh:
                    t = self.slot[r % 3][c]
                    if t is None or t != (r, True):
                        self.b.fail("MB (%d, %d) started without tile (%d, %d)" % (mbx, mby, c, r))


class Bench:
    def __init__(self, dut, r, s1_wait=(0, 20)):
        self.dut, self.r = dut, r
        self.s1_wait = s1_wait
        self.errors = []
        self.n_luma = self.n_chroma = self.n_tiles_w = self.n_tiles_r = 0
        self.cycles = 0

    def fail(self, msg):
        if len(self.errors) < 20:
            self.dut._log.error(msg)
        self.errors.append(msg)

    async def reset(self, mem_kw):
        d = self.dut
        cocotb.start_soon(Clock(d.clk, 10, unit="ns").start())
        for s in (d.start, d.wstart, d.mb_width, d.mb_height, d.ref_base, d.rec_base, d.s1_done, d.ly_req,
                  d.ly_x, d.ly_y, d.ly_tag, d.c_req, d.c_comp, d.c_x, d.c_y, d.c_tag, d.rec_valid, d.rec_data,
                  d.rec_blk, d.rec_mbx, d.rec_mby):
            s.value = 0
        d.rst.value = 1
        self.mem = RefMem(d, 1 << 22, seed=self.r.randrange(1 << 30), **mem_kw)
        self.mem.start()
        for _ in range(4):
            await FallingEdge(d.clk)
        d.rst.value = 0
        cocotb.start_soon(self._mon())
        self.lres, self.cres = {}, {}

    async def _mon(self):
        d = self.dut
        while True:
            await RisingEdge(d.clk)
            await ReadOnly()
            self.cycles += 1
            if int(d.ly_valid.value):
                self.lres[int(d.ly_tag_out.value)] = int(d.ly_data.value) | (
                    (int(d.ly_rot.value) | int(d.ly_rot_rep.value) << 2) << 512)
            if int(d.c_valid.value):
                try:
                    cv = int(d.c_data.value)
                except ValueError:      # ODDX: the 9th sample of a read at the picture's right edge
                    cv = int(d.c_data.value[63:0])
                self.cres[int(d.c_tag_out.value)] = cv

    async def rec_writer(self, pic, mbw, mbh):
        d, r = self.dut, self.r
        nmb = mbw * mbh
        open_, nxt = [], 0
        while open_ or nxt < nmb:
            while nxt < nmb and len(open_) < r.choice((1, 2, 3)):
                bl = list(range(24))
                r.shuffle(bl)
                open_.append((nxt, bl))
                nxt += 1
            k = r.randrange(len(open_)) if r.random() < 0.5 else 0
            n, bl = open_[k]
            b = bl.pop()
            if not bl:
                open_.pop(k)
            while r.random() < 0.3:
                await FallingEdge(d.clk)
            mbx, mby = n % mbw, n // mbw
            d.rec_valid.value = 1
            d.rec_data.value = blk_pixels(pic, mbx, mby, b)
            d.rec_blk.value, d.rec_mbx.value, d.rec_mby.value = b, mbx, mby
            while True:                 # sampled before the edge: transfer at the next rising edge
                await ReadOnly()
                if int(d.rec_ready.value):
                    break
                await FallingEdge(d.clk)
            await FallingEdge(d.clk)
            d.rec_valid.value = 0
        w = 0
        while int(d.written.value) != nmb:
            await FallingEdge(d.clk)
            w += 1
            assert w < 20000, "recon writes never finished"

    async def s1(self, ref, mbw, mbh, tr, reads=(6, 4)):
        d, r = self.dut, self.r
        W, H = 16 * mbw, 16 * mbh
        tag = 0
        for n in range(mbw * mbh):
            mbx, mby = n % mbw, n // mbw
            for _ in range(r.randint(*self.s1_wait)):
                await FallingEdge(d.clk)
            w = 0
            while True:
                await RisingEdge(d.clk)
                await ReadOnly()
                if int(d.win_ok.value):
                    break
                w += 1
                assert w < 20000, "win_ok never came for MB (%d, %d)" % (mbx, mby)
            tr.begin(mbx, mby)
            await FallingEdge(d.clk)
            exp_l, exp_c = {}, {}
            ql = [("l",) for _ in range(reads[0])] + [("c",) for _ in range(reads[1])]
            r.shuffle(ql)
            for q in ql:
                tag = (tag + 1) & 255
                if q[0] == "l":
                    x = r.randint(max(0, 16 * mbx - 32), min(W - 16, 16 * mbx + 32))
                    y = r.randint(max(0, 16 * mby - 16), min(H - 4, 16 * mby + 28))
                    if not ODD or r.random() < 0.4:
                        x, y = x & ~1, y & ~1
                    d.ly_req.value, d.ly_x.value, d.ly_y.value, d.ly_tag.value = 1, x, y, tag
                    exp_l[tag] = (x, y, luma_want(ref, x, y))
                    self.n_luma += 1
                else:
                    comp = r.randrange(2)
                    pl = ref.u if comp == 0 else ref.v
                    x = r.randint(max(0, 8 * mbx - 16), min(W // 2 - 8, 8 * mbx + 16))
                    y = r.randint(max(0, 8 * mby - 8), min(H // 2 - 1, 8 * mby + 15))
                    d.c_req.value, d.c_comp.value, d.c_x.value, d.c_y.value, d.c_tag.value = 1, comp, x, y, tag
                    exp_c[tag] = (comp, x, y, chroma_want(pl, x, y, mbx))
                    self.n_chroma += 1
                    # sometimes a luma read in the same cycle (independent ports)
                    if r.random() < 0.3:
                        tag = (tag + 1) & 255
                        x = r.randint(max(0, 16 * mbx - 32), min(W - 16, 16 * mbx + 32))
                        y = r.randint(max(0, 16 * mby - 16), min(H - 4, 16 * mby + 28))
                        if not ODD:
                            x, y = x & ~1, y & ~1
                        d.ly_req.value, d.ly_x.value, d.ly_y.value, d.ly_tag.value = 1, x, y, tag
                        exp_l[tag] = (x, y, luma_want(ref, x, y))
                        self.n_luma += 1
                await FallingEdge(d.clk)
                d.ly_req.value = d.c_req.value = 0
                if r.random() < 0.2:
                    await FallingEdge(d.clk)
            for _ in range(8):
                await FallingEdge(d.clk)
            for t, (x, y, v) in exp_l.items():
                if self.lres.pop(t, None) != v:
                    self.fail("luma read (%d, %d) at MB (%d, %d) wrong" % (x, y, mbx, mby))
            for t, (comp, x, y, (nv, v)) in exp_c.items():
                if self.cres.pop(t, -1) & ((1 << 8 * nv) - 1) != v:
                    self.fail("chroma read %d (%d, %d) at MB (%d, %d) wrong" % (comp, x, y, mbx, mby))
            d.s1_done.value = 1
            tr.finished = n
            await FallingEdge(d.clk)
            d.s1_done.value = 0

    async def sequence(self, mbw, mbh, nframes, timeout=200000):
        d, r = self.dut, self.r
        am = refstore.AddrMap(mbw, mbh, base=0x10000)
        self.mem.mem.poison()
        pics = []
        for f in range(nframes):
            pic = rand_pic(r, mbw, mbh)
            pics.append(pic)
            ref_base, rec_base = am.bases(f)
            d.mb_width.value, d.mb_height.value = mbw, mbh
            d.ref_base.value, d.rec_base.value = ref_base, rec_base
            d.wstart.value = 1
            d.start.value = int(f > 0)
            await FallingEdge(d.clk)
            d.wstart.value = d.start.value = 0
            nr0 = len(self.mem.reads)
            wtask = cocotb.start_soon(self.rec_writer(pic, mbw, mbh))
            tr = None
            if f > 0:
                tr = Tracker(self, am, mbw, mbh, ref_base)
                self.mem.on_first, self.mem.on_last = tr.first, tr.last
                await self.s1(pics[f - 1], mbw, mbh, tr)
                c0 = self.cycles
                while int(d.busy.value):
                    await FallingEdge(d.clk)
                    assert self.cycles - c0 < timeout, "refill never finished"
                if tr.order != refstore.refill_order(mbw, mbh):
                    self.fail("refill order %s, want %s" % (tr.order[:12], refstore.refill_order(mbw, mbh)[:12]))
                self.n_tiles_r += len(self.mem.reads) - nr0
            await wtask
            for _ in range(4):
                await FallingEdge(d.clk)
            for k in range(mbw * mbh):
                got = bytes(self.mem.mem.b[rec_base + 384 * k: rec_base + 384 * (k + 1)])
                if got != refstore.pack_mb(pic, k % mbw, k // mbw):
                    self.fail("tile %d of picture %d written wrong" % (k, f))
            self.n_tiles_w += mbw * mbh

    def report(self, name):
        d = self.dut
        d._log.info("%s: %d luma + %d chroma reads, %d tiles read, %d written, %d cycles, max outstanding %d",
                    name, self.n_luma, self.n_chroma, self.n_tiles_r, self.n_tiles_w, self.cycles,
                    self.mem.max_seen_out)
        assert not self.mem.errors, self.mem.errors[:3]
        assert int(d.n_err.value) == 0, "protocol / RTL errors: %d" % int(d.n_err.value)
        assert not self.errors, self.errors[:3]


@cocotb.test()
async def t1_shapes(dut):
    """Picture sequences of many shapes (1x1 .. 6x4 MBs, 3 frames each),
    default memory model (latency 10-60, gaps), S1 0-20 idle cycles per MB."""
    r = random.Random(SEED)
    b = Bench(dut, r)
    await b.reset({})
    shapes = ((1, 1), (1, 4), (4, 1), (2, 2), (3, 2), (2, 5), (5, 3), (4, 4), (6, 4))
    for mbw, mbh in (shapes[3:5] if QUICK else shapes):
        await b.sequence(mbw, mbh, 3)
    b.report("shapes")


@cocotb.test()
async def t2_fast_s1(dut):
    """S1 faster than the memory (no idle, long latency 40-120, heavy gaps):
    S1 waits on win_ok; and a slow S1 with a fast memory: the refill runs
    ahead up to the overwrite rule."""
    r = random.Random(SEED + 1)
    b = Bench(dut, r, s1_wait=(0, 0))
    await b.reset(dict(lat=(40, 120), gap=0.4, req_ready=0.5))
    await b.sequence(7, 5, 2)
    b.s1_wait = (20, 60)
    b.mem.lat, b.mem.gap, b.mem.req_ready = (2, 6), 0.0, 1.0
    await b.sequence(3, 6, 3)
    await b.sequence(9, 4, 2)
    b.report("fast/slow S1")
