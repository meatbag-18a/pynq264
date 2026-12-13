"""Bench `nalwr` / `nalwr_bram`: rtl/enc/enc_nalwr.v against a DDR model and a model of the
sequencer + PS (open / NAL words / close / wait f_done, then release through rd_ptr).

t1_frames    frames of 1..700 bytes (and some of 0 bytes: aborted before the first word)
             through a small ring (8 KiB at a 4 KiB aligned base) that wraps many times,
             random nal_valid gaps and AXI stalls: ring bytes == NAL bytes at f_start (mod
             size), f_start = previous end rounded up to 8, f_len, padding bytes 0, bursts
             <= 16 beats that never cross a 128-byte boundary, f_done only after every B.
t2_flow      the PS releases late: the writer waits (ring_wait, nal_ready low) instead of
             overwriting; every frame is still intact when it is finally read.
t3_oversize  a frame larger than the ring: f_ovf, the writer does not hang, the frames
             after it are exact.
t4_abort     frames closed without nal_last (an odd or even number of words in): the bytes
             so far are in the ring, f_len counts them.
t5_axi_error a failed burst flags exactly the frame it belongs to.
t6_stop_clr  stop in mid-frame: axi_idle only when every issued burst has its B response;
             clr; then frames from offset 0 again.
"""
import os
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, FallingEdge

from axi import Ddr, AxiWr

SEED = int(os.environ.get("ENC_SEED", "1"))
BASE = 0x0B000000


def v(s):
    return int(s.value)


class Tb:
    def __init__(self, dut, rng, size=8192, p_valid=1.0, **wr):
        self.dut, self.rng, self.size, self.p_valid = dut, rng, size, p_valid
        self.ddr = Ddr()
        cocotb.start_soon(Clock(dut.clk, 14, unit="ns").start())
        self.wr = AxiWr(dut, dut.clk, "", self.ddr, rng=random.Random(rng.random()), **wr)
        for s in (dut.stop, dut.open, dut.close, dut.nal_valid, dut.nal_data, dut.nal_keep, dut.nal_last,
                  dut.rd_ptr):
            s.value = 0
        dut.ring_base.value = BASE >> 12
        dut.ring_size.value = size
        self.rd = 0
        self.end = 0                # expected allocation count
        self.waits = 0
        self.src = []               # words to send: (data, keep, last)
        cocotb.start_soon(self._source())

    async def clear(self):
        self.dut.clr.value = 1
        for _ in range(3):
            await FallingEdge(self.dut.clk)
        self.dut.clr.value = 0
        self.rd = self.end = 0
        self.dut.rd_ptr.value = 0
        await FallingEdge(self.dut.clk)

    async def _source(self):
        d = self.dut
        hs = False
        vld = False
        while True:
            await RisingEdge(d.clk)
            if hs and self.src:
                self.src.pop(0)
                vld = False
            vld = bool(self.src) and (vld or self.rng.random() < self.p_valid)
            d.nal_valid.value = int(vld)
            if vld:
                d.nal_data.value, d.nal_keep.value, d.nal_last.value = self.src[0]
            await ReadOnly()
            hs = vld and bool(v(d.nal_ready))
            self.waits += v(d.ring_wait)

    def words(self, data, terminate=True):
        out = []
        for i in range(0, len(data), 4):
            c = data[i:i + 4]
            out.append((int.from_bytes(c.ljust(4, bytes([self.rng.getrandbits(8)])), "little"),
                        (1 << len(c)) - 1, int(terminate and i + 4 >= len(data))))
        return out

    async def pulse(self, sig):
        await FallingEdge(self.dut.clk)
        sig.value = 1
        await FallingEdge(self.dut.clk)
        sig.value = 0

    async def frame(self, data, terminate=True, limit=200000, release=True, check=True):
        """One frame as the sequencer drives it. -> (f_start, f_len, f_axi_err, f_ovf)"""
        d = self.dut
        await self.pulse(d.open)
        self.src.extend(self.words(data, terminate))
        for _ in range(limit):
            await FallingEdge(d.clk)
            if not self.src:
                break
        else:
            raise AssertionError(f"NAL words not taken ({len(self.src)} left)")
        for _ in range(self.rng.randint(0, 3)):
            await FallingEdge(d.clk)
        await self.pulse(d.close)
        for _ in range(limit):
            await FallingEdge(d.clk)
            if v(d.f_done):
                break
        else:
            raise AssertionError("no f_done")
        res = (v(d.f_start), v(d.f_len), v(d.f_axi_err), v(d.f_ovf))
        if check:
            assert self.wr.idle(), "f_done with writes outstanding"
            assert res[0] == self.end and res[1] == len(data), f"f_start {res[0]:#x} (want {self.end:#x}), " \
                f"f_len {res[1]} (want {len(data)})"
            assert v(d.alloc) == self.end + (len(data) + 7) // 8 * 8
            self.check_ring(res[0], data)
            self.end += (len(data) + 7) // 8 * 8
        if release:
            self.release(self.end)
        return res

    def ring(self, off, n):
        off %= self.size
        if off + n <= self.size:
            return self.ddr.read(BASE + off, n)
        k = self.size - off
        return self.ddr.read(BASE + off, k) + self.ddr.read(BASE, n - k)

    def check_ring(self, start, data):
        pad = (-len(data)) % 8
        got = self.ring(start, len(data) + pad)
        assert got == data + bytes(pad), f"ring bytes at {start:#x} ({len(data)} bytes) differ"

    def release(self, to):
        self.rd = to
        self.dut.rd_ptr.value = to & 0xFFFFFFFF

    def check_bursts(self, n0=0):
        for a, n in self.wr.bursts[n0:]:
            off = a - BASE
            assert 0 <= off and off + 8 * n <= self.size, f"burst {a:#x}+{n} outside the ring"
            assert off // 128 == (off + 8 * n - 1) // 128, f"burst {a:#x}+{n} crosses 128 bytes"

    def rand_bytes(self, n):
        return bytes(self.rng.getrandbits(8) for _ in range(n))


@cocotb.test()
async def t1_frames(dut):
    rng = random.Random(SEED)
    tb = Tb(dut, rng)
    await tb.clear()
    lens = [1, 2, 3, 4, 5, 7, 8, 9, 0, 15, 16, 17, 127, 128, 129, 0, 700]
    for ln in lens + [rng.randint(1, 700) for _ in range(40)]:
        await tb.frame(tb.rand_bytes(ln), terminate=ln > 0)
    tb.p_valid = 0.6
    tb.wr.aw_stall, tb.wr.w_stall, tb.wr.b_delay = 0.4, 0.4, (0, 30)
    for _ in range(80):
        await tb.frame(tb.rand_bytes(rng.randint(1, 700)))
    tb.check_bursts()
    assert tb.end > 4 * tb.size, "the ring did not wrap"
    assert tb.waits == 0
    dut._log.info("%d bursts, %d bytes, ring wrapped %d times", tb.wr.nburst, tb.end, tb.end // tb.size)


@cocotb.test()
async def t2_flow(dut):
    rng = random.Random(SEED + 1)
    tb = Tb(dut, rng, p_valid=0.9, aw_stall=0.2, w_stall=0.2, b_delay=(0, 10))
    await tb.clear()
    pending = []                    # (start, data) not yet released

    async def ps():
        # the PS reads a frame some time after its index entry and releases it
        while True:
            for _ in range(rng.randint(200, 1500)):
                await FallingEdge(dut.clk)
            if pending:
                start, data = pending.pop(0)
                tb.check_ring(start, data)          # still intact: nothing overwrote it
                tb.release(start + (len(data) + 7) // 8 * 8)
    cocotb.start_soon(ps())
    for k in range(60):
        data = tb.rand_bytes(rng.randint(200, 3000))
        start = tb.end
        await tb.frame(data, release=False, limit=400000)
        pending.append((start, data))
        assert tb.end - tb.rd <= tb.size, f"ring over-filled: {tb.end - tb.rd} of {tb.size}"
    assert tb.waits > 100, f"the ring never filled ({tb.waits} wait cycles)"
    tb.check_bursts()
    dut._log.info("%d ring_wait cycles, ring wrapped %d times", tb.waits, tb.end // tb.size)


@cocotb.test()
async def t3_oversize(dut):
    rng = random.Random(SEED + 2)
    tb = Tb(dut, rng, size=4096, p_valid=0.8, w_stall=0.2)
    await tb.clear()
    await tb.frame(tb.rand_bytes(300))
    for big in (4096, 9000, 4096 - 40):
        start = tb.end
        data = tb.rand_bytes(big)
        s, ln, axi, ovf = await tb.frame(data, check=False, release=False)
        assert ovf and s == start, f"{big} bytes: f_ovf {ovf}, f_start {s:#x}"
        assert ln <= tb.size and ln % 4 == 0 and ln >= tb.size - 80 and v(dut.alloc) - start <= tb.size
        assert tb.ring(start, ln) == data[:ln], "the part that was written differs"
        tb.end = v(dut.alloc)
        tb.release(tb.end)
        for _ in range(4):
            await tb.frame(tb.rand_bytes(rng.randint(1, 500)))
    # a frame that just fits (ring - 64 bytes, the writer's margin) is not an overflow
    s, ln, axi, ovf = await tb.frame(tb.rand_bytes(4096 - 64))
    assert not ovf
    tb.check_bursts()


@cocotb.test()
async def t4_abort(dut):
    rng = random.Random(SEED + 3)
    tb = Tb(dut, rng, p_valid=0.7, w_stall=0.3, b_delay=(0, 20))
    await tb.clear()
    for k in range(40):
        nw = rng.randint(0, 40)
        await tb.frame(tb.rand_bytes(4 * nw), terminate=False)
        await tb.frame(tb.rand_bytes(rng.randint(1, 100)))
    tb.check_bursts()


@cocotb.test()
async def t5_axi_error(dut):
    rng = random.Random(SEED + 4)
    tb = Tb(dut, rng, b_delay=(0, 20))
    await tb.clear()
    flagged = []
    for k in range(12):
        n0 = tb.wr.nburst
        if k in (2, 5, 6, 9):
            tb.wr.err_bursts[n0 + rng.randrange(3)] = rng.choice((2, 3))
        data = tb.rand_bytes(rng.randint(400, 900))
        s, ln, axi, ovf = await tb.frame(data, check=False)
        tb.end = v(dut.alloc)
        tb.release(tb.end)
        assert ln == len(data)
        flagged.append(axi)
        if not axi:
            tb.check_ring(s, data)
    assert flagged == [int(k in (2, 5, 6, 9)) for k in range(12)], f"f_axi_err per frame: {flagged}"


@cocotb.test()
async def t6_stop_clr(dut):
    rng = random.Random(SEED + 5)
    tb = Tb(dut, rng, p_valid=0.8, aw_stall=0.3, w_stall=0.3, b_delay=(5, 40))
    await tb.clear()
    for k in range(12):
        await tb.frame(tb.rand_bytes(rng.randint(1, 600)))
        await tb.pulse(dut.open)
        tb.src.extend(tb.words(tb.rand_bytes(2000)))
        for _ in range(rng.randint(5, 300)):
            await FallingEdge(dut.clk)
        tb.wr.hold_b = k % 2 == 0
        await RisingEdge(dut.clk)
        dut.stop.value = 1
        tb.src.clear()
        n0 = tb.wr.nburst
        for _ in range(40):
            await FallingEdge(dut.clk)
            assert not v(dut.axi_idle) or tb.wr.idle(), "axi_idle with bursts outstanding"
        tb.wr.hold_b = False
        for _ in range(2000):
            await FallingEdge(dut.clk)
            if v(dut.axi_idle):
                break
        else:
            raise AssertionError("no axi_idle after stop")
        for _ in range(60):
            await FallingEdge(dut.clk)
        assert tb.wr.idle(), "bursts outstanding at axi_idle"
        assert tb.wr.nburst - n0 <= 1, "bursts issued after stop"
        await tb.clear()
        dut.stop.value = 0
        assert v(dut.alloc) == 0
    for _ in range(5):
        await tb.frame(tb.rand_bytes(rng.randint(1, 600)))
