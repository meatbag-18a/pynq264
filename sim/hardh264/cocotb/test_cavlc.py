"""cocotb tests for hardh264 h264cavlc against the reference model.

Blocks (16, 15 or 4 coefficients) are fed in reverse zigzag order, as the
encoder does, honouring READY, with random gaps; every emitted code word is
collected and the concatenated bits are compared with cavlc_model.

Run with sim/hardh264/cocotb/run.py (CAVLC_BLOCKS, CAVLC_SEED in the
environment).
"""
import os
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, Timer

from cavlc_model import encode_block

N_BLOCKS = int(os.environ.get("CAVLC_BLOCKS", "20000"))


def rand_block(rng, size):
    """Random coefficients in scan order, mixing the shapes that matter:
    empty, sparse with long runs, dense, trailing ones, large levels."""
    kind = rng.random()
    c = [0] * size
    if kind < 0.05:
        return c
    if kind < 0.2 and size > 4:	# 2-4 coefficients with a run >= 8 (slow run_before)
        lo = rng.randrange(0, 3)
        hi = rng.randrange(lo + 9, size)
        c[lo] = rng.choice([-2, -1, 1, 2])
        c[hi] = rng.choice([-1, 1])
        for _ in range(rng.randint(0, 2)):
            c[rng.randrange(lo + 1)] = rng.choice([-1, 1, 3])
    elif kind < 0.35:	# sparse: a few +-1/+-2, anywhere
        for _ in range(rng.randint(1, 4)):
            c[rng.randrange(size)] = rng.choice([-2, -1, -1, 1, 1, 2])
    elif kind < 0.75:	# typical: decaying magnitude towards high frequency
        p = rng.uniform(0.1, 1.0)
        for i in range(size):
            if rng.random() < p * (1 - i / (size + 2)):
                m = int(rng.expovariate(1 / rng.choice([1.5, 4, 20])))
                c[i] = rng.choice([-1, 1]) * max(1, m)
    elif kind < 0.9 or size == 4:	# dense, large levels (escapes, suffixLength 6)
        for i in range(size):
            if rng.random() < 0.9:
                c[i] = rng.randint(-2047, 2047)
    else:				# trailing-ones heavy
        for i in range(size):
            if rng.random() < 0.6:
                c[i] = rng.choice([-1, 1])
        c[rng.randrange(size)] = rng.choice([-3, 3, -2, 2])
    return c


def rand_sequence(rng, n):
    """(coeffs, nC) list. Mostly encoder-like macroblocks (16 luma blocks,
    2 chroma DC, 8 chroma AC) with random nC, plus random block sizes."""
    seq = []
    while len(seq) < n:
        if rng.random() < 0.5:
            mb = [16] * 16 + [4, 4] + [15] * 8
        else:
            mb = [rng.choice([16, 15, 4]) for _ in range(rng.randint(1, 30))]
        for size in mb:
            seq.append((rand_block(rng, size), rng.randint(0, 16)))
    return seq[:n]


class Driver:
    def __init__(self, dut, rng, max_gap):
        self.dut, self.rng, self.max_gap = dut, rng, max_gap
        self.bits = []

    async def start(self):
        d = self.dut
        d.ENABLE.value = 0
        d.VIN.value = 0
        d.NIN.value = 0
        d.SIN.value = 0
        cocotb.start_soon(Clock(d.CLK2, 10, unit="ns").start())
        cocotb.start_soon(Clock(d.CLK, 20, unit="ns").start())
        cocotb.start_soon(self.monitor())
        for _ in range(10):
            await FallingEdge(d.CLK2)

    async def monitor(self):
        # outputs change on CLK rising edges; sample once per CLK while CLK
        # is high (at the CLK2 falling edge in the middle of it)
        d = self.dut
        while True:
            await FallingEdge(d.CLK2)
            if d.CLK.value == 1 and d.VALID.value == 1:
                vl = int(d.VL.value)
                assert vl >= 1, "VALID with VL = 0"
                # VE holds 25 bits, right aligned; VL up to 31: the bits
                # above VE's top are zeros (level_prefix of an escape)
                ve = format(int(d.VE.value), "025b")
                self.bits.append(ve[25 - vl:] if vl <= 25 else "0" * (vl - 25) + ve)

    async def send(self, coeffs, nc):
        d = self.dut
        while d.READY.value != 1:
            await FallingEdge(d.CLK2)
        d.NIN.value = nc
        for v in reversed(coeffs):	# reverse zigzag, as the encoder feeds it
            d.ENABLE.value = 1
            d.VIN.value = v & 0xFFF
            await FallingEdge(d.CLK2)
        d.ENABLE.value = 0
        gap = 1 if self.rng.random() < 0.5 else self.rng.randint(1, self.max_gap)
        for _ in range(gap):
            await FallingEdge(d.CLK2)

    async def drain(self):
        for _ in range(200):
            await FallingEdge(self.dut.CLK2)


def check(seq, got):
    want = [encode_block(c, nc) for c, nc in seq]
    got_s, want_s = "".join(got), "".join(want)
    if got_s == want_s:
        return
    pos = next(i for i, (a, b) in enumerate(zip(got_s, want_s)) if a != b) \
        if got_s[:len(want_s)] != want_s[:len(got_s)] else min(len(got_s), len(want_s))
    off = 0
    for n, w in enumerate(want):
        if off + len(w) > pos:
            break
        off += len(w)
    c, nc = seq[n]
    raise AssertionError(
        "bitstream mismatch at bit %d, block %d of %d (nC %d, scan order %s):\n"
        "  want %s\n  got  %s" % (pos, n, len(seq), nc, c, w,
                                  got_s[off:off + len(w) + 16]))


@cocotb.test()
async def hh1_back_to_back(dut):
    """HH-1 (docs/vendor-bugs.md): long-run block followed by two chroma DC."""
    rng = random.Random(1)
    drv = Driver(dut, rng, 1)
    await drv.start()
    b1 = [-1, 0, -1] + [0] * 12 + [-1]
    seq = [(b1, 3), ([-47, -7, 21, 1], 0), ([-116, -57, 68, 7], 0)]
    for c, nc in seq:
        await drv.send(c, nc)
    await drv.drain()
    check(seq, drv.bits)


@cocotb.test()
async def isolated_blocks(dut):
    """Model vs RTL with wide gaps (no pipelining): validates the model."""
    rng = random.Random(int(os.environ.get("CAVLC_SEED", "7")))
    drv = Driver(dut, rng, 1)
    await drv.start()
    seq = rand_sequence(rng, min(N_BLOCKS, 3000))
    for c, nc in seq:
        await drv.send(c, nc)
        for _ in range(60):		# let the output side finish completely
            await FallingEdge(dut.CLK2)
    await drv.drain()
    check(seq, drv.bits)


@cocotb.test()
async def random_stress(dut):
    """Back-to-back and randomly gapped blocks (HH-1 class overwrites)."""
    seed = int(os.environ.get("CAVLC_SEED", "7"))
    rng = random.Random(seed + 1)
    drv = Driver(dut, rng, 12)
    await drv.start()
    seq = rand_sequence(rng, N_BLOCKS)
    for c, nc in seq:
        await drv.send(c, nc)
    await drv.drain()
    dut._log.info("%d blocks, %d code words, %d bits", len(seq), len(drv.bits),
                  sum(map(len, drv.bits)))
    check(seq, drv.bits)
