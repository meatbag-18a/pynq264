"""aud_cdc (decoded samples, recovered pixel clock -> sysclk) on its own:
sample bursts of 1-4 on consecutive pixel clocks, one burst per packet
(>= 32 clocks apart), like hdmi_pkt_parse emits them, over thousands of
pointer wraps, at 25.2 / 74.25 / 148.5 / 250 MHz against the 125 MHz
reader: every sample delivered once, in order, no drops, break marker only
on the first. Then the clock-change sequence of the board (rx_clock_ctrl /
reset_sync): reset asserted, pixel clock stopped, restarted at another
rate, reset released; and the same with the write pointers corrupted while
the clock is stopped (a runt clock edge): the FIFO resynchronises, nothing
stale is delivered, the discontinuity is marked and the skipped entries are
counted separately from steady-state drops."""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, Timer

SYS_PS = 8000


class WClk:
    """Pixel clock with a run-time period; period 0 stops it (low)."""

    def __init__(self, sig, period):
        self.sig, self.period = sig, period

    async def run(self):
        self.sig.value = 0
        while True:
            if not self.period:
                await Timer(1000, unit="ps")
                continue
            p = self.period
            self.sig.value = 1
            await Timer(p // 2, unit="ps")
            self.sig.value = 0
            await Timer(p - p // 2, unit="ps")


class Bench:
    def __init__(self, dut, rnd):
        self.dut, self.rnd = dut, rnd
        self.sent, self.got = [], []
        self.n = 0

    async def mon(self):
        d = self.dut
        while True:
            await RisingEdge(d.rclk)
            await ReadOnly()
            if int(d.m_valid.value):
                v = int(d.m_data.value)
                self.got.append((v & 0xffffff, v >> 62))

    async def packets(self, count, gap=(32, 120), burst=(1, 4)):
        d = self.dut
        for _ in range(count):
            for _ in range(self.rnd.randint(*burst)):
                d.s_valid.value = 1
                d.s_l.value = self.n & 0xffffff
                d.s_r.value = (~self.n) & 0xffffff
                self.sent.append(self.n & 0xffffff)
                self.n += 1
                await RisingEdge(d.wclk)
            d.s_valid.value = 0
            for _ in range(self.rnd.randint(gap[0], gap[1])):
                await RisingEdge(d.wclk)

    async def settle(self):
        for _ in range(40):
            await RisingEdge(self.dut.rclk)
        await ReadOnly()
        await RisingEdge(self.dut.rclk)


async def setup(dut, period):
    wc = WClk(dut.wclk, period)
    cocotb.start_soon(wc.run())
    cocotb.start_soon(Clock(dut.rclk, SYS_PS, unit="ps").start())
    for s in (dut.wrst, dut.wclr, dut.s_valid, dut.s_l, dut.s_r, dut.s_flags, dut.fs_code):
        s.value = 0
    if hasattr(dut, "rclr"):
        dut.rclr.value = 0
    for _ in range(6):
        await RisingEdge(dut.rclk)
    return wc


@cocotb.test()
async def steady_state(dut):
    wc = await setup(dut, 39683)
    rnd = random.Random(1)
    b = Bench(dut, rnd)
    cocotb.start_soon(b.mon())
    for period, mhz in ((39683, 25.2), (13468, 74.25), (6734, 148.5), (4000, 250.0)):
        wc.period = period
        await RisingEdge(dut.wclk)
        n0 = len(b.sent)
        # dense: 2-4 samples every 32 clocks (worst case), then sparse/irregular
        await b.packets(700, gap=(28, 28), burst=(2, 4))
        await b.packets(700)
        await b.settle()
        dut._log.info("%.2f MHz: %d samples (%d pointer wraps), dropped %d", mhz, len(b.sent) - n0,
                      (len(b.sent) - n0) // 64, int(dut.ovf.value))
        assert int(dut.ovf.value) == 0, f"{mhz} MHz: {int(dut.ovf.value)} samples dropped in steady state"
    assert [g[0] for g in b.got] == b.sent, "samples lost, repeated or out of order"
    assert [g[1] for g in b.got] == [1] + [0] * (len(b.sent) - 1), "break marker"


async def clock_change(dut, wc, new_period, stop_ps=20_000_000, corrupt=None):
    """Board sequence: RX reset asserted (reset_sync: asynchronously, the
    clock may be stopping), pixel clock stopped while the MMCM is
    reprogrammed, restarted at the new rate, reset released after the
    lanes would have re-locked (here: 64 clocks)."""
    await RisingEdge(dut.wclk)
    dut.wrst.value = 1
    await RisingEdge(dut.wclk)
    wc.period = 0
    if corrupt:
        await Timer(100_000, unit="ps")
        corrupt()
    await Timer(stop_ps, unit="ps")
    wc.period = new_period
    for _ in range(64):
        await RisingEdge(dut.wclk)
    dut.wrst.value = 0
    for _ in range(8):
        await RisingEdge(dut.wclk)


def check_runs(b, runs):
    """runs: list of (first, last+1) sample indices sent between resets. Each
    run must arrive in order; a run may lose samples only at its end (written
    just before the reset, skipped); the first sample of every run after a
    reset carries brk, no other does."""
    got = b.got
    pos = 0
    lost = 0
    for k, (a, e) in enumerate(runs):
        n = 0
        while pos < len(got) and a + n < e and got[pos][0] == b.sent[a + n]:
            assert got[pos][1] == (1 if n == 0 else 0), f"run {k} sample {n}: brk {got[pos][1]}"
            pos += 1
            n += 1
        assert n > 0, f"run {k}: nothing delivered"
        lost += e - a - n
    assert pos == len(got), f"{len(got) - pos} unexpected samples (stale or corrupted entries)"
    return lost


@cocotb.test()
async def clock_change_and_reset(dut):
    """Mode changes (25.2 -> 74.25 -> 148.5 -> 25.2 MHz, clock stopped 20 us
    each time), resets right after a burst, and corrupted write pointers
    while the clock is stopped."""
    dut.wclr.value = 1
    wc = await setup(dut, 13468)
    dut.wclr.value = 0
    dut.wrst.value = 1              # start like after configuration: a reset first
    for _ in range(4):
        await RisingEdge(dut.wclk)
    dut.wrst.value = 0
    for _ in range(4):
        await RisingEdge(dut.rclk)
    dut.rclr.value = 1
    await RisingEdge(dut.rclk)
    dut.rclr.value = 0
    rnd = random.Random(2)
    b = Bench(dut, rnd)
    cocotb.start_soon(b.mon())
    runs = []
    plan = [(39683, None), (13468, None), (6734, None), (39683, None)]
    # corrupted pointers (a runt clock edge while the MMCM stops)
    rnd2 = random.Random(3)

    def corrupt_gray():
        dut.wgray.value = rnd2.getrandbits(6)

    def corrupt_both():
        dut.wgray.value = rnd2.getrandbits(6)
        dut.wptr.value = rnd2.getrandbits(6)

    plan += [(13468, corrupt_gray), (39683, corrupt_both), (6734, corrupt_gray), (13468, corrupt_both)]
    for k, (period, corrupt) in enumerate(plan):
        a = len(b.sent)
        await b.packets(150, burst=(1, 4))
        if k % 2:       # reset straight after a burst: its samples may still be in flight
            for _ in range(rnd.randint(0, 2)):
                await RisingEdge(dut.wclk)
        else:
            await b.packets(1, gap=(40, 40))
        runs.append((a, len(b.sent)))
        await clock_change(dut, wc, period, corrupt=corrupt)
    a = len(b.sent)
    await b.packets(300)
    runs.append((a, len(b.sent)))
    await b.settle()
    lost = check_runs(b, runs)
    ovf, skip = int(dut.ovf.value), int(dut.skip.value)
    dut._log.info("%d mode changes (4 with corrupted pointers): %d samples sent, %d delivered in order, "
                  "%d skipped at resets (skip counter %d), %d dropped (ovf)", len(plan), len(b.sent),
                  len(b.got), lost, skip, ovf)
    assert ovf == 0, f"ovf {ovf}: drops outside a reset"
    assert lost <= skip, (lost, skip)
