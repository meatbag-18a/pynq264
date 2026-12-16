"""rtl/hdmi/rx_rst_ctrl.v (docs/phases/03-dropout-survey.md §7, F2/F3).

- modes 0 (the old reset): any LOCKED low, even 2 ns, or IDELAYCTRL not ready asserts
  rx_rst and tx_rst together; release 16 rx1 clocks after the cause ends.
- lockf: LOCKED lows of 2 ns, 1 us and 0.9 ms with cls_valid high reset nothing; each
  shows on lk_low; cls_valid low (the supervisor's MMCM reset / reprogram) asserts both
  at once and releases them 16 rx1 clocks after it rises.
- txsplit: an IDELAYCTRL loss resets only the receive side.
- txresync: a filtered glitch gives one resync pulse and a TX-only reset.
Broken variant: BENCH_PARAMS is not used; the old behaviour is checked as modes 0.
"""
import cocotb
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge, Timer


def v(s):
    return int(s.value)


class Watch:
    """Records rising edges of rx_rst / tx_rst / lk_low / resync and whether each was ever high."""

    def __init__(self, dut):
        self.dut = dut
        self.n = {k: 0 for k in ("rx_rst", "tx_rst", "lk_low", "resync")}
        self.prev = {k: 0 for k in self.n}
        cocotb.start_soon(self.run())

    async def run(self):
        while True:
            await Timer(500, unit="ps")
            for k in self.n:
                cur = v(getattr(self.dut, k))
                if cur and not self.prev[k]:
                    self.n[k] += 1
                self.prev[k] = cur

    def reset(self):
        for k in self.n:
            self.n[k] = 0


async def setup(dut, lockf, txsplit, txresync):
    dut.locked_raw.value = 1
    dut.cls_valid.value = 1
    dut.idc_rdy.value = 1
    dut.lockf.value = lockf
    dut.txsplit.value = txsplit
    dut.txresync.value = txresync
    await ClockCycles(dut.rx1, 40)


async def glitch(dut, sig, ps):
    sig.value = 0
    await Timer(ps, unit="ps")
    sig.value = 1


async def release_clocks(dut, sig):
    """rx1 clocks from now until `sig` falls."""
    n = 0
    while v(sig):
        await RisingEdge(dut.rx1)
        n += 1
    return n


@cocotb.test()
async def old_behaviour(dut):
    await setup(dut, 0, 0, 0)
    w = Watch(dut)
    assert not v(dut.rx_rst) and not v(dut.tx_rst)
    await glitch(dut, dut.locked_raw, 2000)              # 2 ns
    await ReadOnly()
    assert v(dut.rx_rst) and v(dut.tx_rst), "a 2 ns LOCKED glitch must reset both (old behaviour)"
    n = await release_clocks(dut, dut.rx_rst)
    assert 15 <= n <= 17, f"release after {n} rx1 clocks"
    await ClockCycles(dut.rx1, 40)
    await glitch(dut, dut.idc_rdy, 100000)
    await ReadOnly()
    assert v(dut.rx_rst) and v(dut.tx_rst)
    await ClockCycles(dut.rx1, 40)
    assert w.n["lk_low"] == 1, w.n


@cocotb.test()
async def lock_filter(dut):
    await setup(dut, 1, 1, 0)
    w = Watch(dut)
    for ps in (2000, 1000000, 900000000):                # 2 ns, 1 us, 0.9 ms
        await glitch(dut, dut.locked_raw, ps)
        await ClockCycles(dut.sysclk, 10)
    assert w.n["rx_rst"] == 0 and w.n["tx_rst"] == 0, f"filtered glitches reset something: {w.n}"
    assert w.n["lk_low"] == 3, f"each glitch must show on lk_low: {w.n}"
    # the supervisor's reset (cls_valid low with LOCKED low): both resets at once
    dut.locked_raw.value = 0
    await RisingEdge(dut.sysclk)
    dut.cls_valid.value = 0
    await Timer(1, unit="ps")
    await ReadOnly()
    assert v(dut.rx_rst) and v(dut.tx_rst), "cls_valid low must assert both resets immediately"
    await Timer(50000, unit="ps")
    dut.locked_raw.value = 1
    await ClockCycles(dut.sysclk, 5)
    assert v(dut.rx_rst) and v(dut.tx_rst), "held while cls_valid is low"
    await RisingEdge(dut.sysclk)
    dut.cls_valid.value = 1
    n = await release_clocks(dut, dut.tx_rst)
    assert 15 <= n <= 18, f"TX release after {n} rx1 clocks"
    await ClockCycles(dut.rx1, 4)
    assert not v(dut.rx_rst)
    # txsplit: an IDELAYCTRL loss resets only the receive side
    w.reset()
    await glitch(dut, dut.idc_rdy, 100000)
    await ClockCycles(dut.rx1, 40)
    assert w.n["rx_rst"] == 1 and w.n["tx_rst"] == 0, f"txsplit: {w.n}"
    # txsplit off: both
    dut.txsplit.value = 0
    await ClockCycles(dut.rx1, 4)
    w.reset()
    await glitch(dut, dut.idc_rdy, 100000)
    await ClockCycles(dut.rx1, 40)
    assert w.n["rx_rst"] == 1 and w.n["tx_rst"] == 1, f"no txsplit: {w.n}"


@cocotb.test()
async def tx_resync(dut):
    await setup(dut, 1, 1, 1)
    w = Watch(dut)
    await glitch(dut, dut.locked_raw, 2000)
    await ClockCycles(dut.rx1, 60)
    assert w.n == {"rx_rst": 0, "tx_rst": 1, "lk_low": 1, "resync": 1}, f"txresync: {w.n}"
    # no resync when the supervisor itself resets (cls_valid low)
    w.reset()
    dut.locked_raw.value = 0
    await RisingEdge(dut.sysclk)
    dut.cls_valid.value = 0
    await ClockCycles(dut.sysclk, 20)
    dut.locked_raw.value = 1
    await ClockCycles(dut.sysclk, 5)
    dut.cls_valid.value = 1
    await ClockCycles(dut.rx1, 60)
    assert w.n["resync"] == 0 and w.n["rx_rst"] == 1 and w.n["tx_rst"] == 1, f"supervisor reset: {w.n}"
