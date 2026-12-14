"""90 kHz PTS counter (pts90k) and its crossing into pixel clock domains
(pts_sync): exact rate (count = floor(N * 9 / 12500) after N sysclk edges,
so zero long-term drift), wrap at 2^33, Gray register changing one bit per
step, destination values always the old or new source value and monotonic,
bounded lag, at 148.5 MHz and 15 MHz destination clocks."""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import Timer, ReadOnly

NEAR_WRAP = (1 << 33) - 1 - 500


def v(s):
    return int(s.value)


@cocotb.test()
async def pts_rate_and_cdc(dut):
    cocotb.start_soon(Clock(dut.clk_sys, 8000, unit="ps").start())        # 125 MHz
    cocotb.start_soon(Clock(dut.clk_a, 6734, unit="ps").start())          # 148.5 MHz
    cocotb.start_soon(Clock(dut.clk_b, 66672, unit="ps").start())         # ~15 MHz, unrelated
    checks = 0
    for ms in (0.013, 0.5, 1.7, 3.3, 5.6, 7, 12):                         # 12 ms = 1.5M sysclk edges
        await Timer(max(1, int(ms * 1e9) - _now()), unit="ps")
        await ReadOnly()
        n = v(dut.ncyc)
        exp = n * 9 // 12500
        assert v(dut.pts0) == exp, f"after {n} clocks: pts {v(dut.pts0)}, expected {exp}"
        assert v(dut.pts1) == (NEAR_WRAP + exp) % (1 << 33), f"wrap counter {v(dut.pts1)} after {n} clocks"
        checks += 1
        await Timer(1, unit="ps")
    n = v(dut.ncyc)
    dut._log.info("%d clocks (%.1f ms): pts %d = floor(N*9/12500) exactly (rate %.6f Hz), wrapped %d time(s)",
                  n, n * 8e-6, v(dut.pts0), v(dut.pts0) / (n * 8e-9), v(dut.wraps))
    assert v(dut.wraps) == 1
    assert v(dut.err_gray) == 0, f"Gray register changed >1 bit {v(dut.err_gray)} times"
    assert v(dut.err_a) == 0 and v(dut.err_b) == 0, (v(dut.err_a), v(dut.err_b))
    # lag: 2 sync flops + two Gray->binary registers = 4 destination clocks (+1 for sampling phase)
    assert v(dut.lag_a) <= 5 and v(dut.lag_b) <= 5, (v(dut.lag_a), v(dut.lag_b))
    dut._log.info("CDC: no violations; longest lag %d clocks at 148.5 MHz, %d at 15 MHz", v(dut.lag_a), v(dut.lag_b))


def _now():
    from cocotb.utils import get_sim_time
    return int(get_sim_time("ps"))
