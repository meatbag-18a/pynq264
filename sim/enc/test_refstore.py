"""Bench `refstore`: enc_axird.v (reference refill channel) and enc_axiwr.v (reconstruction
channel) between a model of the core's spec 4.2 channels and the DDR model.

t1_reads     requests of 48 beats and of other lengths (1..64), up to 4 open, random
             ARREADY / latency / RVALID gaps, rd_ready always high (as p_refwin) or random:
             data == DDR in request order, rd_last exactly on each request's last beat,
             bursts of <= 16 beats at 128-byte steps.
t2_writes    requests with their data beats (random gaps): DDR == data, bursts as above,
             WLAST per burst (checked by the model), full strobes, W never leads its AW's
             issue.
t3_flush     flush with reads outstanding and a write request half sent (the core is in
             reset: no more data): every burst completes (strobe-less beats), both idle,
             nothing of the unsent data reaches DDR; then normal traffic again.
t4_errors    RRESP / BRESP errors: one err pulse per failed burst.
"""
import os
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, FallingEdge

from axi import Ddr, AxiRd, AxiWr

SEED = int(os.environ.get("ENC_SEED", "1"))
BASE = 0x0A800000


class Tb:
    def __init__(self, dut, rng, p_rdy=1.0, p_wv=1.0, rd=None, wr=None):
        self.dut, self.rng = dut, rng
        self.p_rdy, self.p_wv = p_rdy, p_wv
        self.ddr = Ddr()
        cocotb.start_soon(Clock(dut.clk, 14, unit="ns").start())
        self.rd = AxiRd(dut, dut.clk, "ref_", self.ddr, rng=random.Random(rng.random()), **(rd or {}))
        self.wr = AxiWr(dut, dut.clk, "rec_", self.ddr, rng=random.Random(rng.random()), **(wr or {}))
        for s in (dut.flush, dut.rd_req_valid, dut.rd_req_addr, dut.rd_req_len, dut.rd_ready, dut.wr_req_valid,
                  dut.wr_req_addr, dut.wr_req_len, dut.wr_valid, dut.wr_data):
            s.value = 0
        self.rq = []            # requests to issue: (addr, len)
        self.open = []          # accepted, data pending: [addr, len, got]
        self.rdone = []         # (addr, bytes)
        self.wq = []            # write requests to issue: (addr, bytes)
        self.wdone = 0
        self.rr_errs = self.rw_errs = 0
        self.stop = False
        self.kill_w = False
        self.wcur = None
        cocotb.start_soon(self._reader())
        cocotb.start_soon(self._writer())

    async def reset(self):
        self.dut.rst.value = 1
        for _ in range(4):
            await FallingEdge(self.dut.clk)
        self.dut.rst.value = 0

    async def _reader(self):
        d = self.dut
        req_hs = dat = None
        while True:
            await RisingEdge(d.clk)
            if req_hs:
                self.open.append([req_hs[0], req_hs[1], bytearray()])
                self.rq.pop(0)
            if dat:
                o = self.open[0]
                o[2] += dat[0].to_bytes(8, "little")
                last = len(o[2]) == 8 * (o[1] + 1)
                assert bool(dat[1]) == last, f"rd_last {dat[1]} at beat {len(o[2]) // 8} of {o[1] + 1}"
                if last:
                    self.rdone.append((o[0], bytes(o[2])))
                    self.open.pop(0)
            v = int(bool(self.rq) and len(self.open) < 4 and not self.stop)
            d.rd_req_valid.value = v
            if v:
                d.rd_req_addr.value, d.rd_req_len.value = self.rq[0]
            d.rd_ready.value = rdy = int(self.rng.random() < self.p_rdy)
            await ReadOnly()
            req_hs = self.rq[0] if v and int(d.rd_req_ready.value) else None
            dat = (int(d.rd_data.value), int(d.rd_last.value)) if rdy and int(d.rd_valid.value) else None
            if dat:
                assert self.open, "read data without an open request"
            self.rr_errs += int(d.rr_err.value)
            self.rw_errs += int(d.rw_err.value)

    async def _writer(self):
        d = self.dut
        cur = None              # [addr, data, sent] of the accepted request
        req_hs = beat = False
        wv = False
        while True:
            await RisingEdge(d.clk)
            if self.kill_w:
                self.kill_w, cur, wv, req_hs, beat = False, None, False, False, False
            if req_hs:
                cur = [self.wq[0][0], self.wq[0][1], 0]
                self.wq.pop(0)
            if beat:
                cur[2] += 8
                wv = False
                if cur[2] == len(cur[1]):
                    cur = None
                    self.wdone += 1
            self.wcur = cur
            v = int(bool(self.wq) and cur is None and not self.stop)
            d.wr_req_valid.value = v
            if v:
                d.wr_req_addr.value = self.wq[0][0]
                d.wr_req_len.value = len(self.wq[0][1]) // 8 - 1
            wv = cur is not None and not self.stop and (wv or self.rng.random() < self.p_wv)
            d.wr_valid.value = int(wv)
            if wv:
                d.wr_data.value = int.from_bytes(cur[1][cur[2]:cur[2] + 8], "little")
            await ReadOnly()
            req_hs = bool(v and int(d.wr_req_ready.value))
            beat = bool(wv and int(d.wr_ready.value))

    async def wait(self, cond, limit=400000, what="condition"):
        for _ in range(limit):
            await FallingEdge(self.dut.clk)
            if cond():
                return
        raise AssertionError("timeout waiting for " + what)

    def rand_bytes(self, n):
        return bytes(self.rng.getrandbits(8) for _ in range(n))


def split(addr, beats):
    out = []
    while beats:
        n = min(16, beats)
        out.append((addr, n))
        addr += 128
        beats -= n
    return out


async def reads(tb, n, lens):
    rng = tb.rng
    tb.ddr.write(BASE, tb.rand_bytes(1 << 16))
    reqs = [(BASE + 128 * rng.randrange(0, 400), rng.choice(lens)) for _ in range(n)]
    n0, d0 = tb.rd.nburst, len(tb.rdone)
    tb.rq.extend(reqs)
    await tb.wait(lambda: len(tb.rdone) == d0 + n, what="reads")
    for (a, ln), (ra, data) in zip(reqs, tb.rdone[d0:]):
        assert a == ra and data == tb.ddr.read(a, 8 * (ln + 1)), f"read {a:#x} len {ln}"
    exp = [b for a, ln in reqs for b in split(a, ln + 1)]
    assert tb.rd.bursts[n0:] == exp, "read bursts"


async def writes(tb, n, lens):
    rng = tb.rng
    reqs = []
    for k in range(n):
        ln = rng.choice(lens)
        reqs.append((BASE + 0x400000 + 128 * 9 * k, tb.rand_bytes(8 * (ln + 1))))
    n0, d0 = tb.wr.nburst, tb.wdone
    tb.wq.extend(reqs)
    await tb.wait(lambda: tb.wdone == d0 + n and int(tb.dut.rw_idle.value), what="writes")
    for a, data in reqs:
        assert tb.ddr.read(a, len(data)) == data, f"write {a:#x}"
    exp = [b for a, data in reqs for b in split(a, len(data) // 8)]
    assert tb.wr.bursts[n0:] == exp, "write bursts"
    assert tb.wr.null_beats == 0


@cocotb.test()
async def t1_reads(dut):
    rng = random.Random(SEED)
    tb = Tb(dut, rng, rd=dict(lat=(1, 2)))
    await tb.reset()
    await reads(tb, 40, [47])
    assert tb.rd.max_seen >= 6, f"only {tb.rd.max_seen} bursts outstanding: requests are not pipelined"
    tb.rd.ar_stall, tb.rd.gap, tb.rd.lat = 0.4, 0.3, (5, 60)
    await reads(tb, 60, [47, 47, 47, 0, 1, 15, 16, 17, 31, 32, 33, 63])
    tb.p_rdy = 0.5
    await reads(tb, 30, [47, 5, 63])
    assert tb.rr_errs == 0 and int(dut.rr_idle.value)
    dut._log.info("%d read bursts, at most %d outstanding", tb.rd.nburst, tb.rd.max_seen)


@cocotb.test()
async def t2_writes(dut):
    rng = random.Random(SEED + 1)
    tb = Tb(dut, rng)
    await tb.reset()
    await writes(tb, 30, [47])
    tb.wr.aw_stall, tb.wr.w_stall, tb.wr.b_delay = 0.5, 0.4, (0, 40)
    tb.p_wv = 0.6
    await writes(tb, 60, [47, 47, 0, 1, 15, 16, 17, 32, 63])
    tb.wr.aw_stall, tb.wr.w_stall, tb.wr.b_delay = 0.9, 0.0, (30, 80)
    await writes(tb, 20, [47])
    assert tb.rw_errs == 0
    dut._log.info("%d write bursts", tb.wr.nburst)


@cocotb.test()
async def t3_flush(dut):
    rng = random.Random(SEED + 2)
    tb = Tb(dut, rng, p_wv=0.5, rd=dict(ar_stall=0.3, gap=0.3, lat=(5, 40)),
            wr=dict(aw_stall=0.4, w_stall=0.3, b_delay=(0, 30)))
    await tb.reset()
    for k in range(25):
        tb.ddr.write(BASE, tb.rand_bytes(4096 * 4))
        tb.rq.extend((BASE + 384 * i, 47) for i in range(6))
        marker = bytes([0xA5]) * 384
        tb.ddr.write(BASE + 0x400000, bytes(384 * 3))
        tb.wq.extend((BASE + 0x400000 + 384 * i, marker) for i in range(3))
        for _ in range(rng.randint(1, 250)):
            await FallingEdge(dut.clk)
        hold = k % 2 == 0
        tb.rd.hold_r = tb.wr.hold_b = hold
        if hold:
            for _ in range(30):
                await FallingEdge(dut.clk)
        null0 = tb.wr.null_beats
        # flush; the core goes into reset when rw_flushing rises: its requests and data stop
        await RisingEdge(dut.clk)       # flush is a register output in enc_seq
        dut.flush.value = 1
        while True:
            await ReadOnly()
            if int(dut.rw_flushing.value):
                break
            await FallingEdge(dut.clk)
        await RisingEdge(dut.clk)
        tb.stop = True
        nb = len(tb.rdone) + (1 if tb.open and len(tb.open[0][2]) == 8 * tb.open[0][1] else 0)
        for _ in range(25):
            await FallingEdge(dut.clk)
        if hold and not (tb.rd.idle() and tb.wr.idle()):
            assert not (int(dut.rr_idle.value) and int(dut.rw_idle.value)), "idle with bursts outstanding"
        tb.rd.hold_r = tb.wr.hold_b = False
        await tb.wait(lambda: int(dut.rr_idle.value) and int(dut.rw_idle.value), what="flush idle")
        for _ in range(100):
            await FallingEdge(dut.clk)
        assert tb.rd.idle() and tb.wr.idle(), "AXI bursts left open after the flush"
        assert len(tb.rdone) == nb, "read data delivered during the flush"
        if tb.wcur is not None:
            # the half-sent request: its remaining beats went out strobe-less
            assert tb.wr.null_beats - null0 == 48 - tb.wcur[2] // 8, \
                f"{tb.wr.null_beats - null0} strobe-less beats, {48 - tb.wcur[2] // 8} were missing"
            a = tb.wcur[0]
            got = tb.ddr.read(a, 384)
            assert got[:tb.wcur[2]] == marker[:tb.wcur[2]] and got[tb.wcur[2]:] == bytes(384 - tb.wcur[2])
        else:
            assert tb.wr.null_beats == null0
        # back to normal: the bench's side restarts clean, as the core does after its reset
        tb.rq.clear()
        tb.open.clear()
        tb.wq.clear()
        tb.kill_w = True
        dut.flush.value = 0
        await FallingEdge(dut.clk)
        await FallingEdge(dut.clk)
        tb.stop = False
        await reads(tb, 5, [47])
        await writes_keep_null(tb, 4)
    dut._log.info("%d strobe-less beats in all", tb.wr.null_beats)


async def writes_keep_null(tb, n):
    null = tb.wr.null_beats
    tb.wr.null_beats = 0
    await writes(tb, n, [47])
    tb.wr.null_beats = null


@cocotb.test()
async def t4_errors(dut):
    rng = random.Random(SEED + 3)
    tb = Tb(dut, rng, rd=dict(gap=0.2, lat=(1, 10)), wr=dict(b_delay=(0, 10)))
    await tb.reset()
    tb.rd.err_bursts = {2: 2, 3: 3, 10: 2}
    tb.wr.err_bursts = {1: 2, 7: 3}
    await reads(tb, 8, [47])
    tb.wq.extend((BASE + 0x400000 + 384 * i, tb.rand_bytes(384)) for i in range(4))
    await tb.wait(lambda: tb.wdone == 4 and int(dut.rw_idle.value), what="writes")
    for _ in range(5):
        await FallingEdge(dut.clk)
    assert tb.rr_errs == 3 and tb.rw_errs == 2, f"err pulses: {tb.rr_errs} read, {tb.rw_errs} write"
