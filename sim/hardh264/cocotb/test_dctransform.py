"""cocotb tests for hardh264 h264dctransform (2x2 DC transform, forward and
inverse are the same), with TOGETHER=0 or 1 (generic, set by run.py).

Model: input x0..x3 (raster order) gives
    x0+x1+x2+x3, x0-x1+x2-x3, x0+x1-x2-x3, x0-x1-x2+x3   (16-bit wrap).

Protocol checked on every cycle:
  * a 2x2 is only started while READYI=1 (the driver obeys; the RTL asserts
    on an overrun);
  * TOGETHER=0: every output value needs READYO at the clock edge;
  * TOGETHER=1: the first value of a 2x2 needs READYO, then all four
    values come on consecutive cycles;
  * outputs equal the model, in order, with up to two 2x2s in flight.
"""
import os
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge

TOGETHER = int(os.environ.get("DCT_TOGETHER", "0"))
N_SETS = int(os.environ.get("DCT_SETS", "4000"))


def model(x):
    x0, x1, x2, x3 = x
    return [(v & 0xFFFF) for v in (x0 + x1 + x2 + x3, x0 - x1 + x2 - x3,
                                   x0 + x1 - x2 - x3, x0 - x1 - x2 + x3)]


def s16(v):
    return v - 0x10000 if v & 0x8000 else v


class Bench:
    def __init__(self, dut, rng):
        self.dut, self.rng = dut, rng
        self.out = []			# output values in order
        self.errors = []
        self.readyo_p = 0		# READYO as driven in the previous cycle
        self.burst = 0			# values of the current 2x2 already out
        self.ro_mode = "random"

    async def start(self):
        d = self.dut
        d.ENABLE.value = 0
        d.XXIN.value = 0
        d.READYO.value = 0
        d.RESET.value = 1
        cocotb.start_soon(Clock(d.CLK2, 10, unit="ns").start())
        await FallingEdge(d.CLK2)
        await FallingEdge(d.CLK2)
        d.RESET.value = 0
        cocotb.start_soon(self.monitor())

    def next_readyo(self):
        if self.ro_mode == "random":
            if self.rng.random() < 0.15:	# runs of low/high of random length
                self.ro_level = self.rng.random() < 0.5
            return int(self.ro_level)
        return int(self.ro_mode == "high")

    async def monitor(self):
        # One coroutine both checks and drives READYO, so the check always
        # uses the READYO value it drove at the previous falling edge, which
        # the rising edge in between sampled to produce what we see now.
        d = self.dut
        self.ro_level = True
        while True:
            await FallingEdge(d.CLK2)
            if int(d.VALID.value):
                self.out.append(int(d.YYOUT.value))
                if (TOGETHER == 0 or self.burst == 0) and not self.readyo_p:
                    self.errors.append("output without READYO (value %d)" % len(self.out))
                self.burst = (self.burst + 1) % 4
            elif TOGETHER == 1 and self.burst != 0:
                self.errors.append("TOGETHER burst broken after %d values" % self.burst)
                self.burst = 0
            self.readyo_p = self.next_readyo()
            d.READYO.value = self.readyo_p

    async def send(self, x, max_gap):
        d, rng = self.dut, self.rng
        for _ in range(200):
            if d.READYI.value == 1:
                break
            await FallingEdge(d.CLK2)
        else:
            raise AssertionError("READYI stuck at 0 for 200 cycles")
        for i, v in enumerate(x):
            d.ENABLE.value = 1
            d.XXIN.value = v & 0xFFFF
            await FallingEdge(d.CLK2)
            d.ENABLE.value = 0
            if i < 3:		# gaps inside a 2x2 (intra8x8cc: one value per 4 cycles)
                for _ in range(rng.randint(0, max_gap)):
                    await FallingEdge(d.CLK2)

    async def drain(self, n=40):
        self.ro_mode = "high"
        for _ in range(n):
            await FallingEdge(self.dut.CLK2)


def rand_set(rng):
    big = rng.random() < 0.2
    lim = 32767 if big else 4096
    return [rng.randint(-lim, lim) for _ in range(4)]


def check(bench, sets):
    want = [v for x in sets for v in model(x)]
    assert not bench.errors, bench.errors[:5]
    assert len(bench.out) == len(want), "got %d values, want %d" % (len(bench.out), len(want))
    for n, (g, w) in enumerate(zip(bench.out, want)):
        assert g == w, "value %d (2x2 %d, input %s): got %d want %d" % (
            n, n // 4, sets[n // 4], s16(g), s16(w))


@cocotb.test()
async def random_traffic(dut):
    """Random 2x2s, random gaps, random READYO (up to two 2x2s in flight)."""
    rng = random.Random(int(os.environ.get("DCT_SEED", "5")) + TOGETHER)
    b = Bench(dut, rng)
    await b.start()
    sets = [rand_set(rng) for _ in range(N_SETS)]
    for x in sets:
        await b.send(x, rng.choice([0, 0, 1, 3, 4]))
        for _ in range(rng.choice([0, 0, 0, 2, 9])):
            await FallingEdge(dut.CLK2)
    await b.drain()
    check(b, sets)


@cocotb.test()
async def held_while_output_blocked(dut):
    """READYO low: a second 2x2 completes while the first waits (the HH-2
    situation: upstream overwrote the first and started a stray burst)."""
    rng = random.Random(9)
    b = Bench(dut, rng)
    await b.start()
    b.ro_mode = "low"
    sets = [rand_set(rng) for _ in range(2)]
    await b.send(sets[0], 3)
    for _ in range(3):
        await FallingEdge(dut.CLK2)
    assert int(dut.READYI.value) == 1, "READYI should be 1: room for a second 2x2"
    await b.send(sets[1], 3)		# completes into the held registers
    for _ in range(30):
        await FallingEdge(dut.CLK2)
    assert int(dut.READYI.value) == 0, "READYI should be 0 with a 2x2 held"
    assert not b.out, "output without READYO"
    await b.drain()
    check(b, sets)


@cocotb.test()
async def reset_recovery(dut):
    """RESET in the middle of an input 2x2 and of a held one; then clean 2x2s."""
    rng = random.Random(11)
    b = Bench(dut, rng)
    await b.start()
    b.ro_mode = "low"
    await b.send(rand_set(rng), 0)		# held in the output registers
    for v in rand_set(rng)[:2]:			# half a 2x2
        dut.ENABLE.value = 1
        dut.XXIN.value = v & 0xFFFF
        await FallingEdge(dut.CLK2)
    dut.ENABLE.value = 0
    dut.RESET.value = 1
    await FallingEdge(dut.CLK2)
    dut.RESET.value = 0
    await FallingEdge(dut.CLK2)
    b.out.clear()
    b.burst = 0
    b.ro_mode = "random"
    sets = [rand_set(rng) for _ in range(50)]
    for x in sets:
        await b.send(x, 2)
    await b.drain()
    check(b, sets)
