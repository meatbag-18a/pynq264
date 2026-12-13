"""Bench `feeder`: rtl/enc/enc_feeder.v (+ enc_axird.v) against a DDR model.

Frames of random content are written MB-tiled into the DDR model; the feeder must present
exactly the tile bytes as pix beats (4 bytes each, in address order), pix_sof on the first
beat only, pix_eol on beat 95 of the last MB of every MB row, under random pix_ready, ARREADY
stalls, read latency and RVALID gaps; never more than MAX_OUT read bursts outstanding, every
burst 16 beats at a 128-byte aligned address; busy falls after the last beat.
abort: mid-frame aborts (at random points, also with the R channel frozen so that bursts are
still outstanding) must drain every issued burst, then the next frame is exact.
error: a burst with RRESP = SLVERR pulses `err` once; the frame is still fed whole.
"""
import os
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, FallingEdge

from axi import Ddr, AxiRd

SEED = int(os.environ.get("ENC_SEED", "1"))


class Tb:
    def __init__(self, dut, rng, p_ready=1.0, **rd):
        self.dut, self.rng, self.p_ready = dut, rng, p_ready
        self.ddr = Ddr()
        self.beats = []
        self.errs = 0
        cocotb.start_soon(Clock(dut.clk, 14, unit="ns").start())
        self.rd = AxiRd(dut, dut.clk, "", self.ddr, rng=random.Random(rng.random()), max_out=6, **rd)
        for s in (dut.start, dut.abort, dut.pix_ready, dut.base, dut.mbw, dut.mbh):
            s.value = 0
        cocotb.start_soon(self._sink())

    async def reset(self):
        self.dut.rst.value = 1
        for _ in range(4):
            await FallingEdge(self.dut.clk)
        self.dut.rst.value = 0
        await FallingEdge(self.dut.clk)

    async def _sink(self):
        d = self.dut
        take = False
        while True:
            await RisingEdge(d.clk)
            if take:
                self.beats.append(self._b)
            d.pix_ready.value = rdy = int(self.rng.random() < self.p_ready)
            await ReadOnly()
            take = bool(rdy and int(d.pix_valid.value))
            if take:
                self._b = (int(d.pix_data.value), int(d.pix_sof.value), int(d.pix_eol.value))
            if int(d.err.value):
                self.errs += 1

    def load(self, base, mbw, mbh):
        data = bytes(self.rng.getrandbits(8) for _ in range(384 * mbw * mbh))
        self.ddr.write(base, data)
        return data

    async def start(self, base, mbw, mbh):
        d = self.dut
        await FallingEdge(d.clk)
        assert not int(d.busy.value)
        d.base.value, d.mbw.value, d.mbh.value = base, mbw, mbh
        d.start.value = 1
        await FallingEdge(d.clk)
        d.start.value = 0
        self.beats = []

    async def wait_idle(self, limit=200000):
        for _ in range(limit):
            await FallingEdge(self.dut.clk)
            if not int(self.dut.busy.value):
                return
        raise AssertionError("feeder still busy")

    def check(self, data, mbw, mbh, name):
        exp = []
        for m in range(mbw * mbh):
            for i in range(96):
                w = int.from_bytes(data[384 * m + 4 * i:384 * m + 4 * i + 4], "little")
                exp.append((w, int(m == 0 and i == 0), int(i == 95 and m % mbw == mbw - 1)))
        assert len(self.beats) == len(exp), f"{name}: {len(self.beats)} beats, want {len(exp)}"
        for k, (a, b) in enumerate(zip(self.beats, exp)):
            assert a == b, f"{name}: beat {k} (MB {k // 96}, beat {k % 96}): got {a}, want {b}"


async def run_frames(dut, seed, shapes, p_ready, tb=None, **rd):
    rng = random.Random(seed)
    if tb is None:
        tb = Tb(dut, rng, p_ready, **rd)
        await tb.reset()
    else:
        tb.p_ready = p_ready
        for k, v in rd.items():
            setattr(tb.rd, k, v)
    for k, (mbw, mbh) in enumerate(shapes):
        base = 0x0E000000 + 0x400000 * (k % 3)
        data = tb.load(base, mbw, mbh)
        n0 = tb.rd.nburst
        await tb.start(base, mbw, mbh)
        await tb.wait_idle()
        await FallingEdge(dut.clk)
        tb.check(data, mbw, mbh, f"frame {k} {mbw}x{mbh}")
        bursts = tb.rd.bursts[n0:]
        assert bursts == [(base + 128 * i, 16) for i in range(3 * mbw * mbh)], f"frame {k}: read bursts"
        assert tb.rd.idle()
    assert tb.errs == 0
    dut._log.info("%d frames, %d read bursts, at most %d outstanding", len(shapes), tb.rd.nburst, tb.rd.max_seen)
    return tb


@cocotb.test()
async def t1_frames_fast(dut):
    """No stalls anywhere: 1 pix beat per clock in the steady state."""
    tb = await run_frames(dut, SEED, [(1, 1), (3, 2), (11, 9), (120, 1)], 1.0, lat=(1, 1))
    assert tb.rd.max_seen >= 2


@cocotb.test()
async def t2_frames_stalls(dut):
    """Random pix_ready, ARREADY stalls, latency, RVALID gaps."""
    rng = random.Random(SEED + 1)
    shapes = [(rng.randint(1, 12), rng.randint(1, 6)) for _ in range(10)] + [(1, 68), (2, 1)]
    tb = await run_frames(dut, SEED + 1, shapes, 0.6, ar_stall=0.5, gap=0.4, lat=(1, 30))
    await run_frames(dut, SEED + 2, shapes[:5], 0.15, tb, ar_stall=0.1, gap=0.0, lat=(1, 3))
    await run_frames(dut, SEED + 3, shapes[:5], 1.0, tb, ar_stall=0.8, gap=0.8, lat=(20, 60))


@cocotb.test()
async def t3_abort(dut):
    """Aborts at random points; every issued burst is drained; the next frame is exact."""
    rng = random.Random(SEED + 4)
    tb = Tb(dut, rng, 0.7, ar_stall=0.3, gap=0.3, lat=(1, 20))
    await tb.reset()
    for k in range(30):
        mbw, mbh = rng.randint(1, 8), rng.randint(1, 4)
        base = 0x0E000000
        data = tb.load(base, mbw, mbh)
        await tb.start(base, mbw, mbh)
        freeze = k % 3 == 0
        for _ in range(rng.randint(0, 150 * mbw * mbh)):
            await FallingEdge(dut.clk)
        if freeze:
            tb.rd.hold_r = True
            for _ in range(40):
                await FallingEdge(dut.clk)
        was_busy = int(dut.busy.value)
        dut.abort.value = 1
        await FallingEdge(dut.clk)
        dut.abort.value = 0
        for _ in range(20):
            await FallingEdge(dut.clk)
        if freeze and was_busy and not tb.rd.idle():
            assert int(dut.busy.value), "busy fell with read bursts outstanding"
        tb.rd.hold_r = False
        await tb.wait_idle()
        assert tb.rd.idle(), "read bursts left after the abort"
        n = len(tb.beats)
        for _ in range(30):
            await FallingEdge(dut.clk)
        assert len(tb.beats) == n and not int(dut.arvalid.value), "activity after the abort drained"
        # the next frame, whole
        data = tb.load(base, mbw, mbh)
        await tb.start(base, mbw, mbh)
        await tb.wait_idle()
        await FallingEdge(dut.clk)
        tb.check(data, mbw, mbh, f"after abort {k}")
    assert tb.errs == 0


@cocotb.test()
async def t4_read_error(dut):
    """RRESP = SLVERR on one burst: one err pulse, the frame is fed whole."""
    rng = random.Random(SEED + 5)
    tb = Tb(dut, rng, 0.8, gap=0.2, lat=(1, 8))
    await tb.reset()
    data = tb.load(0x0E400000, 4, 3)
    tb.rd.err_bursts = {7: 2, 20: 3}
    await tb.start(0x0E400000, 4, 3)
    await tb.wait_idle()
    await FallingEdge(dut.clk)
    tb.check(data, 4, 3, "error frame")
    assert tb.errs == 2, f"{tb.errs} err pulses, want 2"
