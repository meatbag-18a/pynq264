"""rtl/hdmi/hdmi_diag.v (docs/phases/03-dropout-survey.md §7, F5), read over a BSCANE2 USER3
model with sw/jtag/hdmi_status.py's own field map (DIAG_FIELDS, diag_decode).

Every counter counts its event once, survives everything but a diag clear, saturates; the
widths (16 us ticks), the shortest sink HPD level and the time stamps; the mode bits change
only on a scan with ctrl bit 1, never on a status read (ctrl 0).
"""
import sys
from pathlib import Path

import cocotb
from cocotb.triggers import ClockCycles, Timer

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "sw/jtag"))
import hdmi_status as hs  # noqa: E402

TCK_HALF = 5000
CLKS_PER_TICK = 8
CLKS_PER_S = 500000


def v(s):
    return int(s.value)


class Jtag:
    def __init__(self, dut):
        self.dut = dut
        for s in (dut.tck, dut.jsel, dut.jcapture, dut.jshift, dut.jupdate, dut.jtdi):
            s.value = 0

    async def edge(self):
        self.dut.tck.value = 1
        await Timer(TCK_HALF, unit="ps")
        self.dut.tck.value = 0
        await Timer(TCK_HALF, unit="ps")

    async def drscan(self, ctrl=0, nbits=hs.W_DIAG):
        d = self.dut
        d.jsel.value = 1
        await self.edge()
        d.jcapture.value = 1
        await self.edge()
        d.jcapture.value = 0
        d.jshift.value = 1
        out = 0
        for i in range(nbits):
            d.jtdi.value = (ctrl >> i) & 1
            out |= int(str(d.jtdo.value) == "1") << i
            await self.edge()
        d.jshift.value = 0
        d.jupdate.value = 1
        await self.edge()
        d.jupdate.value = 0
        d.jsel.value = 0
        await ClockCycles(d.clk, 8)            # the toggle reaches sysclk
        return out

    async def read(self):
        return hs.diag_decode(await self.drscan(0))


async def pulse(dut, sig, clocks=1):
    sig.value = 1
    await ClockCycles(dut.clk, clocks)
    sig.value = 0


async def low_for(dut, sig, clocks):
    sig.value = 0
    await ClockCycles(dut.clk, clocks)
    sig.value = 1


@cocotb.test()
async def diag_counters(dut):
    for s in (dut.sink_hpd, dut.sink_q, dut.drop_sink, dut.drop_kick, dut.drop_replug, dut.lk_low,
              dut.resync, dut.btn0, dut.btn2, dut.s_valid, dut.lanes_locked, dut.rx_rst, dut.tx_rst):
        s.value = 0
    dut.clk_ok.value = 1
    j = Jtag(dut)
    await ClockCycles(dut.clk, 20)
    # locked steady state, then a clear
    dut.s_valid.value = 1
    dut.lanes_locked.value = 1
    await ClockCycles(dut.clk, 20)
    d = await j.read()
    assert d["magic"] == hs.DIAG_MAGIC and d["version"] == 1, d
    assert d["modes"] == 0b0111 and d["modes_cfg"] == 0b0111 and d["hpd_qual_ms"] == 99, d
    await j.drscan(1)                          # clear
    d = await j.read()
    assert all(d[k] == 0 for k in ("hpd_edges", "blanks", "lock_lows", "rx_resets", "drop_sink")), d
    assert d["hpd_min_pulse"] == 0xffff, d

    # wait into second 2, then events
    await ClockCycles(dut.clk, 2 * CLKS_PER_S)
    # sink HPD: a glitch of 3 ticks (low level), then back
    dut.sink_hpd.value = 1
    await ClockCycles(dut.clk, 3 * CLKS_PER_TICK + 2)
    dut.sink_hpd.value = 0
    await pulse(dut, dut.sink_q)               # two qualified changes
    await ClockCycles(dut.clk, 4)
    await pulse(dut, dut.drop_sink)
    await pulse(dut, dut.drop_kick)
    await pulse(dut, dut.drop_kick)
    await pulse(dut, dut.drop_replug)
    # a blank of 10 ticks with a lane unlock, an RX reset
    dut.lanes_locked.value = 0
    await low_for(dut, dut.s_valid, 10 * CLKS_PER_TICK)
    dut.lanes_locked.value = 1
    await pulse(dut, dut.rx_rst, 20)
    await pulse(dut, dut.tx_rst, 20)
    # LOCKED lows: 1 clock and 5 ticks
    await pulse(dut, dut.lk_low, 1)
    await ClockCycles(dut.clk, 10)
    await pulse(dut, dut.lk_low, 5 * CLKS_PER_TICK)
    await pulse(dut, dut.resync)
    await low_for(dut, dut.clk_ok, 3)
    await pulse(dut, dut.btn0)
    await pulse(dut, dut.btn2)
    await pulse(dut, dut.btn2)
    await ClockCycles(dut.clk, 20)
    d = await j.read()
    dut._log.info("diag: %s", d)
    want = {"hpd_edges": 2, "hpd_qual_changes": 2, "drop_sink": 1, "drop_kick": 2, "drop_replug": 1,
            "blanks": 1, "lane_unlocks": 1, "lock_lows": 2, "rx_resets": 1, "tx_resets": 1,
            "clk_losses": 1, "btn0": 1, "btn2": 2, "resyncs": 1}
    bad = {k: (d[k], x) for k, x in want.items() if d[k] != x}
    assert not bad, f"counters (got, want): {bad}"
    assert 2 <= d["hpd_min_pulse"] <= 4, f"shortest sink HPD level {d['hpd_min_pulse']} ticks (3 expected)"
    assert 9 <= d["blank_max"] <= 11, f"longest blank {d['blank_max']} ticks (10 expected)"
    assert 4 <= d["lock_low_max"] <= 6, f"longest LOCKED low {d['lock_low_max']} ticks (5 expected)"
    assert d["uptime_s"] >= 2 and all(d[k] == d["uptime_s"] for k in ("t_hpd", "t_blank", "t_lock", "t_drop",
                                                                      "t_rx_reset")), d
    # a status read never changes the modes; ctrl bit 1 does
    await j.drscan(0)
    assert v(dut.modes) == 0b0111
    await j.drscan(2 | (0b1010 << 4))
    assert v(dut.modes) == 0b1010, v(dut.modes)
    await j.drscan(0xF0)                       # mode bits without bit 1: ignored
    assert v(dut.modes) == 0b1010
    d = await j.read()
    assert d["modes"] == 0b1010 and d["modes_cfg"] == 0b0111
    # an RX reset does not clear anything; saturation
    for _ in range(300):
        await pulse(dut, dut.drop_kick)
    d = await j.read()
    assert d["drop_kick"] == 255 and d["blanks"] == 1, d
    await j.drscan(1)
    d = await j.read()
    assert d["drop_kick"] == 0 and d["lock_lows"] == 0 and d["blank_max"] == 0 and d["modes"] == 0b1010, d
