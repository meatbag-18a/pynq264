"""fe_csc against the reference model: every coefficient set, 4:4:4 and 4:2:2, line lengths
from 1 pixel, back-to-back lines, markers and latency."""
import cocotb
import numpy as np
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge

from fe_tb import M

LAT = 10


async def init(dut):
    cocotb.start_soon(Clock(dut.clk, 6734, "ps").start())
    for s in ("i_v", "i_d", "i_sof", "i_eol", "i_lastrow", "i_abort", "is422", "hold"):
        getattr(dut, s).value = 0
    await select(dut, 1)


async def select(dut, sel):
    """Ask for a coefficient set and wait until it is loaded."""
    dut.sel_req.value = sel
    for _ in range(60):
        await RisingEdge(dut.clk)
        if int(dut.ready.value) and int(dut.sel.value) == sel:
            return
    raise AssertionError(f"set {sel} not loaded")


async def collect(dut, out, flags):
    cyc = 0
    while True:
        await RisingEdge(dut.clk)
        cyc += 1
        if int(dut.o_v.value):
            out.append((int(dut.o_y.value), int(dut.o_cb.value), int(dut.o_cr.value)))
            flags.append((cyc, int(dut.o_sof.value), int(dut.o_eol.value), int(dut.o_lastrow.value)))


async def send_lines(dut, lines, gaps):
    """lines: list of 1-D uint32 arrays; gaps[i]: idle clocks after line i."""
    for i, (row, gap) in enumerate(zip(lines, gaps)):
        for x, p in enumerate(row):
            dut.i_v.value = 1
            dut.i_d.value = int(p)
            dut.i_sof.value = int(i == 0 and x == 0)
            dut.i_eol.value = int(x == len(row) - 1)
            dut.i_lastrow.value = int(i == len(lines) - 1)
            await RisingEdge(dut.clk)
        dut.i_v.value = 0
        dut.i_eol.value = 0
        dut.i_sof.value = 0
        if gap:
            await ClockCycles(dut.clk, gap)


def special_pixels():
    v = (0, 1, 15, 16, 17, 127, 128, 129, 234, 235, 236, 239, 240, 241, 254, 255)
    return np.array([(a << 16) | (b << 8) | c for a in v for b in (0, 16, 128, 235, 255) for c in v], dtype=np.uint32)


async def run_set(dut, sel, is422, rng, widths, zero_gap=False):
    dut.is422.value = int(is422)
    await select(dut, sel)
    lines = [rng.integers(0, 1 << 24, w, dtype=np.uint32) for w in widths]
    lines.append(special_pixels())
    gaps = [0 if zero_gap else int(rng.integers(0, 5)) for _ in lines]
    gaps[-1] = LAT + 4
    out, flags = [], []
    mon = cocotb.start_soon(collect(dut, out, flags))
    await send_lines(dut, lines, gaps)
    mon.cancel()
    want = np.concatenate([M.csc(M.unpack(row[None], is422), sel)[0] for row in lines])
    got = np.array(out)
    assert got.shape == want.shape, (got.shape, want.shape)
    bad = np.argwhere(got != want)
    assert not len(bad), f"sel {sel} 422={is422}: {len(bad)} samples differ, first at pixel {bad[0][0]} " \
        f"component {bad[0][1]}: got {got[tuple(bad[0])]}, want {want[tuple(bad[0])]}"
    # markers travel with their pixel
    n = 0
    for i, row in enumerate(lines):
        for x in range(len(row)):
            _, sof, eol, last = flags[n]
            assert (sof, eol, last) == (int(i == 0 and x == 0), int(x == len(row) - 1), int(i == len(lines) - 1)), \
                (i, x, flags[n])
            n += 1


@cocotb.test()
async def all_sets_444(dut):
    """The 12 coefficient sets on 4:4:4 input (random pixels and the range corner values)."""
    await init(dut)
    rng = np.random.default_rng(1)
    for sel in range(12):
        await run_set(dut, sel, False, rng, [1, 2, 3, 5, 8, 17, 64, 300])


@cocotb.test()
async def all_sets_422(dut):
    """YCbCr 4:2:2 unpack and chroma interpolation with the YCbCr sets (and one RGB set, for
    the wiring), odd line lengths included."""
    await init(dut)
    rng = np.random.default_rng(2)
    for sel in (4, 5, 6, 7, 8, 9, 10, 11, 1):
        await run_set(dut, sel, True, rng, [1, 2, 3, 4, 5, 7, 8, 17, 64, 301])


@cocotb.test()
async def back_to_back_lines(dut):
    """Lines with no idle clock between them (the look-ahead must not cross a line end)."""
    await init(dut)
    rng = np.random.default_rng(3)
    await run_set(dut, 5, True, rng, [2, 1, 4, 3, 6, 2, 2, 9], zero_gap=True)
    await run_set(dut, 3, False, rng, [2, 1, 4, 3, 6, 2, 2, 9], zero_gap=True)


@cocotb.test()
async def latency_and_abort(dut):
    """A pixel and an abort marker come out exactly 10 clocks later; an abort in the middle
    of a 4:2:2 line leaves no state behind (the next frame starts on an even pixel)."""
    await init(dut)
    dut.is422.value = 1
    await select(dut, 7)
    rng = np.random.default_rng(4)
    row = rng.integers(0, 1 << 24, 5, dtype=np.uint32)
    for x in range(3):                       # three pixels of a line, then an abort
        dut.i_v.value = 1
        dut.i_d.value = int(row[x])
        await RisingEdge(dut.clk)
    dut.i_v.value = 0
    dut.i_abort.value = 1
    await RisingEdge(dut.clk)
    dut.i_abort.value = 0
    for k in range(LAT + 1):         # reads after an edge see the values before it
        await RisingEdge(dut.clk)
        assert int(dut.o_abort.value) == int(k == LAT - 1), k
    out, flags = [], []
    mon = cocotb.start_soon(collect(dut, out, flags))
    line = rng.integers(0, 1 << 24, 6, dtype=np.uint32)
    await send_lines(dut, [line], [LAT + 4])
    mon.cancel()
    want = M.csc(M.unpack(line[None], True), 7)[0]
    assert (np.array(out) == want).all()


@cocotb.test()
async def reload_rules(dut):
    """The set is not reloaded while `hold` is high or within 16 clocks after it (pixels of
    the frame are still in the pipeline): pixels sent meanwhile use the old set; `ready`
    is low during a reload and the new set is complete when it rises."""
    await init(dut)
    rng = np.random.default_rng(7)
    await select(dut, 3)
    dut.hold.value = 1
    dut.sel_req.value = 8
    out, flags = [], []
    mon = cocotb.start_soon(collect(dut, out, flags))
    line = rng.integers(0, 1 << 24, 40, dtype=np.uint32)
    await send_lines(dut, [line], [0])
    dut.hold.value = 0                       # frame over: its last pixels are in the pipeline
    for _ in range(14):
        await RisingEdge(dut.clk)
        assert int(dut.ready.value) and int(dut.sel.value) == 3
    await ClockCycles(dut.clk, 4)
    mon.cancel()
    assert (np.array(out) == M.csc(M.unpack(line[None], False), 3)[0]).all()
    await select(dut, 8)
    out, flags = [], []
    mon = cocotb.start_soon(collect(dut, out, flags))
    await send_lines(dut, [line], [LAT + 4])
    mon.cancel()
    assert (np.array(out) == M.csc(M.unpack(line[None], False), 8)[0]).all()
