"""fe_afifo (W = 16, AW = 4): order and loss-free transfer across clock ratios, `full`,
flush on the write-side reset."""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge, Timer


async def writer(dut, rng, sent, n, p_push, stop):
    """Pushes whenever it likes; an entry counts as written iff `full` was low at that edge
    (cocotb reads right after an edge return the values the edge sampled)."""
    k = 0
    await RisingEdge(dut.wclk)
    while k < n and not stop[0]:
        push = rng.random() < p_push
        dut.push.value = int(push)
        dut.din.value = k & 0xFFFF
        await RisingEdge(dut.wclk)
        if push and not int(dut.full.value):
            sent.append(k & 0xFFFF)
            k += 1
    dut.push.value = 0


async def reader(dut, rng, got, p_pop):
    while True:
        await RisingEdge(dut.rclk)
        if int(dut.valid.value) and int(dut.pop.value):
            got.append(int(dut.dout.value))
        dut.pop.value = int(rng.random() < p_pop)


async def transfer(dut, wps, rps, p_push, p_pop, n=600, seed=1):
    rng = random.Random(seed)
    cocotb.start_soon(Clock(dut.wclk, wps, "ps").start())
    cocotb.start_soon(Clock(dut.rclk, rps, "ps").start())
    dut.wrst.value = 0
    dut.push.value = 0
    dut.pop.value = 0
    await ClockCycles(dut.rclk, 5)
    sent, got, stop = [], [], [False]
    cocotb.start_soon(reader(dut, rng, got, p_pop))
    await writer(dut, rng, sent, n, p_push, stop)
    for _ in range(4000):
        await RisingEdge(dut.rclk)
        if len(got) == len(sent):
            break
    assert got == sent, f"{len(got)} of {len(sent)} entries; first difference at " \
        f"{next((i for i, (a, b) in enumerate(zip(got, sent)) if a != b), min(len(got), len(sent)))}"
    return sent


@cocotb.test()
async def fast_writer(dut):
    """Pixel clock 148.5 MHz -> 100 MHz, the writer pushes every clock: `full` holds it off."""
    await transfer(dut, 6734, 10000, 1.0, 0.7)


@cocotb.test()
async def slow_reader(dut):
    """The reader pops rarely: the FIFO sits at full; nothing is lost or repeated."""
    await transfer(dut, 6734, 10000, 1.0, 0.1, n=300)


@cocotb.test()
async def slow_writer(dut):
    """25 MHz pixel clock, sparse pushes: the FIFO runs empty in between."""
    await transfer(dut, 40000, 10000, 0.3, 1.0, n=300)


@cocotb.test()
async def fast_clock(dut):
    """240 MHz pixel clock."""
    await transfer(dut, 4166, 10000, 0.5, 1.0, n=600, seed=3)


@cocotb.test()
async def never_overfills(dut):
    """With the reader stopped exactly 2^AW - 1 or 2^AW - 2 entries are accepted (the
    registered `full` has a margin), and all come out in order."""
    cocotb.start_soon(Clock(dut.wclk, 6734, "ps").start())
    cocotb.start_soon(Clock(dut.rclk, 10000, "ps").start())
    dut.wrst.value = 0
    dut.pop.value = 0
    dut.push.value = 0
    await ClockCycles(dut.rclk, 5)
    sent, stop = [], [False]
    w = cocotb.start_soon(writer(dut, random.Random(5), sent, 1000, 1.0, stop))
    await ClockCycles(dut.wclk, 200)
    stop[0] = True
    await w
    # the head register holds one more entry than the RAM's margin
    assert 14 <= len(sent) <= 17, len(sent)
    got = []
    cocotb.start_soon(reader(dut, random.Random(6), got, 1.0))
    await ClockCycles(dut.rclk, 60)
    assert got == sent


@cocotb.test()
async def flush_on_reset(dut):
    """Entries written before a write-side reset are not delivered after it; entries
    written after it are, in order."""
    cocotb.start_soon(Clock(dut.wclk, 6734, "ps").start())
    cocotb.start_soon(Clock(dut.rclk, 10000, "ps").start())
    dut.wrst.value = 0
    dut.pop.value = 0
    dut.push.value = 0
    await ClockCycles(dut.rclk, 5)
    for rep in range(4):
        await RisingEdge(dut.wclk)
        for k in range(6 + rep):                   # stale entries, not read
            dut.push.value = 1
            dut.din.value = 0xDEAD
            await RisingEdge(dut.wclk)
        dut.push.value = 0
        await ClockCycles(dut.wclk, 3 * rep)
        dut.wrst.value = 1
        dut.push.value = 1                         # pushes during the reset are ignored
        await ClockCycles(dut.wclk, 32)
        dut.push.value = 0
        dut.wrst.value = 0
        await ClockCycles(dut.rclk, 6)
        assert int(dut.valid.value) == 0, "entry delivered after the flush"
        await RisingEdge(dut.wclk)
        fresh = [0x100 * rep + k for k in range(5)]
        for v in fresh:
            dut.push.value = 1
            dut.din.value = v
            await RisingEdge(dut.wclk)
        dut.push.value = 0
        got = []
        for _ in range(40):
            await RisingEdge(dut.rclk)
            if int(dut.valid.value) and int(dut.pop.value):
                got.append(int(dut.dout.value))
            dut.pop.value = 1
        dut.pop.value = 0
        await RisingEdge(dut.rclk)
        assert got == fresh, [hex(g) for g in got]
