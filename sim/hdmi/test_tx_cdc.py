"""tx_cdc: the repeater's symbols from the recovered clock (wclk) into the TX PLL's clock (rclk):
same mean frequency, a fixed start phase (swept), slow phase wander and cycle jitter on rclk.

The write data is a counter, so the output is symbol-exact with a fixed latency exactly when
every RUN cycle's output is the previous one + 1 (checked on every rclk edge), and the output
is the blanking token whenever not in RUN. Also checks: time to RUN after reset, no slips under
+-1.5 ns wander at 148.5 MHz and +-0.8 ns at 240 MHz, the write side in reset or its clock
stopped (blank, slip, re-centre), a large rclk phase step (slip, re-centre).

Broken variants (must fail): BENCH_PARAMS='{"TARGET": 15, "HI": 15}' (read pointer too far
behind: the writer overwrites unread entries); BENCH_PARAMS='{"LO": 1}' (a stopped write side
is detected one read too late: one stale symbol)."""
import math
import random

import cocotb
from cocotb.triggers import RisingEdge, Timer

BLANK = int("1101010100" * 3, 2)


class Clocks:
    def __init__(self, dut, period_ps, phase_ps, wander_ps, jitter_ps, seed):
        self.dut = dut
        self.p = period_ps
        self.phase = phase_ps
        self.wander = wander_ps
        self.jitter = jitter_ps
        self.rnd = random.Random(seed)
        self.wstop = False
        self.step = 0           # extra rclk phase (ps), applied from now on
        self.wcount = 0
        self.wtimes = {}

    async def wclk(self):
        d = self.dut
        t = 0
        while True:
            await Timer(self.p // 2, unit="ps")
            d.wclk.value = 0
            await Timer(self.p - self.p // 2, unit="ps")
            if self.wstop:
                continue
            d.wclk.value = 1
            t += 1

    async def wdata(self):
        d = self.dut
        while True:
            await RisingEdge(d.wclk)
            d.d.value = self.wcount & ((1 << 30) - 1)
            self.wcount += 1

    async def rclk(self):
        d = self.dut
        k = 0
        now = 0
        await Timer(self.phase + 1, unit="ps")
        now = self.phase + 1
        while True:
            k += 1
            target = (self.phase + 1 + k * self.p + self.step
                      + self.wander * math.sin(2 * math.pi * k / 5000)
                      + self.rnd.uniform(-self.jitter, self.jitter))
            hi = int(target - now)
            half = hi // 2
            await Timer(half, unit="ps")
            d.rclk.value = 0
            await Timer(hi - half, unit="ps")
            d.rclk.value = 1
            now += hi


class Checker:
    def __init__(self, dut):
        self.dut = dut
        self.last = None
        self.run_cycles = 0
        self.errors = []
        self.first_run = None
        self.n = 0

    async def watch(self):
        d = self.dut
        prev_run = 0
        while True:
            await RisingEdge(d.rclk)
            self.n += 1
            await Timer(1, unit="ps")
            q = int(d.q.value)
            run_q = prev_run           # q was loaded from rd when run was 1 at the previous edge
            prev_run = int(d.run.value)
            if run_q:
                self.run_cycles += 1
                if self.first_run is None:
                    self.first_run = self.n
                if self.last is not None and q != ((self.last + 1) & ((1 << 30) - 1)):
                    self.errors.append((self.n, self.last, q))
                self.last = q
            else:
                if q != BLANK and int(d.rrst.value) == 0:
                    self.errors.append((self.n, "not blank", q))
                self.last = None


async def start(dut, period, phase, wander, jitter, seed):
    dut.wrst.value = 1
    dut.rrst.value = 1
    dut.wclk.value = 0
    dut.rclk.value = 0
    dut.d.value = 0
    c = Clocks(dut, period, phase, wander, jitter, seed)
    cocotb.start_soon(c.wclk())
    cocotb.start_soon(c.wdata())
    cocotb.start_soon(c.rclk())
    chk = Checker(dut)
    cocotb.start_soon(chk.watch())
    await Timer(20 * period, unit="ps")
    dut.wrst.value = 0
    await Timer(7 * period, unit="ps")
    await RisingEdge(dut.rclk)
    dut.rrst.value = 0
    return c, chk


async def run_case(dut, period, phase, wander, jitter, cycles, seed):
    c, chk = await start(dut, period, phase, wander, jitter, seed)
    t0 = chk.n
    await Timer(cycles * period, unit="ps")
    assert not chk.errors, f"phase {phase}: {chk.errors[:5]}"
    assert chk.first_run is not None and chk.first_run - t0 < 40, f"phase {phase}: RUN after {chk.first_run}"
    assert int(dut.slips.value) == 0, f"phase {phase}: {int(dut.slips.value)} slips"
    return c, chk


def _phase_test(frac):
    async def _t(dut):
        p = 6734
        _, chk = await run_case(dut, p, int(frac * p), 1500, 60, 20000, seed=int(frac * 1000))
        dut._log.info("148.5 MHz, rclk phase %.2f UI: RUN after %d clocks, %d symbols exact, 0 slips",
                      frac, chk.first_run, chk.run_cycles)
    _t.__name__ = _t.__qualname__ = f"phase_{int(frac * 1000):03d}_148"
    return cocotb.test()(_t)


for _f in (0.0, 0.13, 0.37, 0.5, 0.71, 0.93, 0.999):
    globals()[f"phase_{int(_f * 1000):03d}_148"] = _phase_test(_f)


@cocotb.test()
async def phase_240(dut):
    _, chk = await run_case(dut, 4167, 2100, 800, 50, 20000, seed=5)
    dut._log.info("240 MHz: RUN after %d clocks, %d symbols exact", chk.first_run, chk.run_cycles)


@cocotb.test()
async def rx_events(dut):
    p = 6734
    c, chk = await start(dut, p, 3000, 600, 60, 9)
    await Timer(3000 * p, unit="ps")
    assert not chk.errors and int(dut.slips.value) == 0
    # write side reset (RX reset): blank, slip, then back to RUN symbol-exact
    dut.wrst.value = 1
    await Timer(200 * p, unit="ps")
    dut.wrst.value = 0
    await Timer(3000 * p, unit="ps")
    assert not chk.errors, chk.errors[:5]
    assert int(dut.slips.value) == 1 and int(dut.run.value) == 1
    # RX MMCM reset: wrst and the write clock stopped for 1 us
    dut.wrst.value = 1
    c.wstop = True
    await Timer(1_000_000, unit="ps")
    c.wstop = False
    await Timer(5 * p, unit="ps")
    dut.wrst.value = 0
    await Timer(3000 * p, unit="ps")
    assert not chk.errors, chk.errors[:5]
    assert int(dut.slips.value) == 2 and int(dut.run.value) == 1
    # write clock stopped without the reset (worst case): detected by the distance window
    c.wstop = True
    await Timer(300 * p, unit="ps")
    c.wstop = False
    await Timer(3000 * p, unit="ps")
    assert not chk.errors, chk.errors[:5]
    assert int(dut.slips.value) == 3 and int(dut.run.value) == 1
    # a phase step of 5 cycles on rclk (beyond the +-4 window): re-centre
    c.step = 5 * p
    await Timer(3000 * p, unit="ps")
    assert not chk.errors, chk.errors[:5]
    assert int(dut.slips.value) == 4 and int(dut.run.value) == 1
    dut._log.info("RX reset, write clock stop with/without reset, 5-cycle phase step: 4 slips, "
                  "re-centred each time, %d symbols exact", chk.run_cycles)
