"""fe_ds against the reference model: column padding to multiples of 16, 4:2:0 by 2 x 2
mean, odd widths and heights, full-width line buffer, markers, blanking too short."""
import cocotb
import numpy as np
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge

from fe_tb import M


async def init(dut):
    cocotb.start_soon(Clock(dut.clk, 6734, "ps").start())
    for s in ("i_v", "i_y", "i_cb", "i_cr", "i_sof", "i_eol", "i_lastrow", "i_abort"):
        getattr(dut, s).value = 0
    dut.rst.value = 1
    await ClockCycles(dut.clk, 4)
    dut.rst.value = 0
    await ClockCycles(dut.clk, 2)


async def collect(dut, luma, chroma, aborts):
    while True:
        await RisingEdge(dut.clk)
        if int(dut.y_v.value):
            luma.append((int(dut.y.value), int(dut.y_sof.value), int(dut.y_eol.value), int(dut.y_lastrow.value)))
        if int(dut.c_v.value):
            chroma.append((int(dut.c_cb.value), int(dut.c_cr.value), int(dut.c_eol.value),
                           int(dut.c_lastrow.value)))
        if int(dut.o_abort.value):
            aborts.append(1)


async def send(dut, ycc, rng, gap=(16, 22)):
    h, w, _ = ycc.shape
    for r in range(h):
        for x in range(w):
            dut.i_v.value = 1
            dut.i_y.value = int(ycc[r, x, 0])
            dut.i_cb.value = int(ycc[r, x, 1])
            dut.i_cr.value = int(ycc[r, x, 2])
            dut.i_sof.value = int(r == 0 and x == 0)
            dut.i_eol.value = int(x == w - 1)
            dut.i_lastrow.value = int(r == h - 1)
            await RisingEdge(dut.clk)
        dut.i_v.value = 0
        dut.i_sof.value = 0
        dut.i_eol.value = 0
        await ClockCycles(dut.clk, int(rng.integers(gap[0], gap[1] + 1)))


def model(ycc):
    """Column-padded luma rows and the chroma rows fe_ds emits (an odd last row pairs with
    itself): the model's pad16 + ds420 restricted to the rows that exist."""
    h = ycc.shape[0]
    p = M.pad16(ycc)
    y, cb, cr = M.ds420(p)
    return y[:h], cb[:(h + 1) // 2], cr[:(h + 1) // 2]


async def one(dut, w, h, rng):
    ycc = rng.integers(0, 256, (h, w, 3), dtype=np.uint8)
    luma, chroma, aborts = [], [], []
    mon = cocotb.start_soon(collect(dut, luma, chroma, aborts))
    await send(dut, ycc, rng)
    await ClockCycles(dut.clk, 8)
    mon.cancel()
    y, cb, cr = model(ycc)
    pw = y.shape[1]
    assert not aborts
    assert len(luma) == y.size, f"{w}x{h}: {len(luma)} luma samples, want {y.size}"
    for n, (v, sof, eol, last) in enumerate(luma):
        r, x = divmod(n, pw)
        assert v == y[r, x], f"{w}x{h}: luma ({r},{x}) {v} != {y[r, x]}"
        assert (sof, eol, last) == (int(n == 0), int(x == pw - 1), int(r == h - 1)), (r, x, sof, eol, last)
    assert len(chroma) == cb.size, f"{w}x{h}: {len(chroma)} chroma samples, want {cb.size}"
    for n, (b, rr, eol, last) in enumerate(chroma):
        r, x = divmod(n, pw // 2)
        assert (b, rr) == (cb[r, x], cr[r, x]), f"{w}x{h}: chroma ({r},{x}) {(b, rr)} != {(cb[r, x], cr[r, x])}"
        assert (eol, last) == (int(x == pw // 2 - 1), int(r == cb.shape[0] - 1)), (r, x, eol, last)


@cocotb.test()
async def sizes(dut):
    """Even, odd and tiny pictures; several frames in a row (state carried over)."""
    await init(dut)
    rng = np.random.default_rng(1)
    for (w, h) in ((16, 16), (40, 24), (37, 19), (64, 50), (3, 1), (1, 2), (15, 3), (17, 4), (32, 2), (33, 5)):
        await one(dut, w, h, rng)


@cocotb.test()
async def full_width(dut):
    """1920 and 1912 pixels wide (the whole line buffer; padding to 1920)."""
    await init(dut)
    rng = np.random.default_rng(2)
    await one(dut, 1920, 4, rng)
    await one(dut, 1912, 3, rng)


@cocotb.test()
async def rounding(dut):
    """All sums of four chroma samples around the rounding points."""
    await init(dut)
    ycc = np.zeros((2, 64, 3), dtype=np.uint8)
    k = 0
    for a in (0, 1, 254, 255):
        for b in (0, 1, 2, 255):
            ycc[0, k, 1:], ycc[0, k + 1, 1:], ycc[1, k, 1:], ycc[1, k + 1, 1:] = a, b, (a + b) & 255, 255 - a
            k += 2
    luma, chroma, aborts = [], [], []
    mon = cocotb.start_soon(collect(dut, luma, chroma, aborts))
    await send(dut, ycc, np.random.default_rng(3))
    await ClockCycles(dut.clk, 8)
    mon.cancel()
    _, cb, cr = model(ycc)
    assert [c[0] for c in chroma] == list(cb[0]) and [c[1] for c in chroma] == list(cr[0])


@cocotb.test()
async def short_blanking(dut):
    """A line that starts while the previous one is still being padded raises the abort
    marker; the next frame is processed normally."""
    await init(dut)
    rng = np.random.default_rng(4)
    ycc = rng.integers(0, 256, (2, 20, 3), dtype=np.uint8)
    luma, chroma, aborts = [], [], []
    mon = cocotb.start_soon(collect(dut, luma, chroma, aborts))
    await send(dut, ycc, rng, gap=(5, 5))          # 12 padding pixels needed, 5 clocks given
    await ClockCycles(dut.clk, 30)
    mon.cancel()
    assert aborts, "no abort"
    await one(dut, 40, 6, rng)
