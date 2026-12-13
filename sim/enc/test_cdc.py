"""Bench `cdc`: enc_cdc_bus between unrelated clocks (10 ns source / 13.95 ns destination, and
the reverse ratio). The source writes words whose two halves are equal ({x, x}, 18 bits each),
at random intervals down to every clock: the destination must only ever show such a word (never
a torn mix of two), each new value must be one the source had since the previous one, in
order, and it must reach the latest value within 12 clocks of each domain once the source
rests. clr sets the reset value; the next source change comes through.
"""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, Timer


async def run(dut, ps_s, ps_d, seed):
    rng = random.Random(seed)
    dut.d.value = 26
    dut.clr.value = 0
    cocotb.start_soon(Clock(dut.sclk, ps_s, unit="ps").start())
    await Timer(rng.randint(1, 5000), unit="ps")
    cocotb.start_soon(Clock(dut.dclk, ps_d, unit="ps").start())
    for _ in range(20):             # settle (the tests share one simulation)
        await RisingEdge(dut.sclk)
        await RisingEdge(dut.dclk)
    hist = [26]
    seen = [0]              # index into hist of the last value seen at q

    async def check():
        while True:
            await RisingEdge(dut.dclk)
            await ReadOnly()
            q = int(dut.q.value)
            if q != hist[seen[0]]:
                assert q in hist[seen[0] + 1:], f"q = {q:#x} is not a value the source had (torn or out of order)"
                seen[0] = seen[0] + 1 + hist[seen[0] + 1:].index(q)
    cocotb.start_soon(check())
    n = 0
    for burst in range(300):
        for _ in range(rng.randint(1, 30)):
            await RisingEdge(dut.sclk)
            x = n & 0x3FFFF
            n += rng.randint(1, 1000)
            w = (x << 18) | x
            dut.d.value = w
            hist.append(w)
            for _ in range(rng.choice((0, 0, 0, 1, 2, 5))):
                await RisingEdge(dut.sclk)
        for _ in range(12):
            await RisingEdge(dut.sclk)
        for _ in range(12):
            await RisingEdge(dut.dclk)
        await ReadOnly()
        assert int(dut.q.value) == hist[-1], "the destination did not reach the last value"
    # clr
    await RisingEdge(dut.dclk)
    hist.append(26)
    dut.clr.value = 1
    await RisingEdge(dut.dclk)
    dut.clr.value = 0
    await RisingEdge(dut.dclk)
    await ReadOnly()
    assert int(dut.q.value) == 26
    await RisingEdge(dut.sclk)
    dut.d.value = 0x12345
    hist.append(0x12345)
    for _ in range(12):
        await RisingEdge(dut.sclk)
    for _ in range(12):
        await RisingEdge(dut.dclk)
    await ReadOnly()
    assert int(dut.q.value) == 0x12345
    dut._log.info("%d source values, %d seen at the destination", len(hist), seen[0])


@cocotb.test()
async def t1_fast_to_slow(dut):
    await run(dut, 10000, 13954, 1)


@cocotb.test()
async def t2_slow_to_fast(dut):
    await run(dut, 13954, 10000, 2)


@cocotb.test()
async def t3_near_equal(dut):
    await run(dut, 10000, 10006, 3)
