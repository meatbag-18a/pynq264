"""hdmi_gp0_status: the four bring-up status words (field positions, one input at a time) and
the sticky error flag: set by one clock of err_any, kept until BTN1 (clr_px), an RX reset or
a toggle of clr_tog (a write to HDMI_ST, from another clock), and kept when the error and
the clear fall into the same clock."""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer

# input -> (word, lsb, width)
FIELDS = {
    "flags": (0, 0, 8), "lane_locked": (0, 8, 3), "v_pol": (0, 11, 1), "h_pol": (0, 12, 1),
    "rx_cls": (0, 13, 2), "drp_error": (0, 15, 1), "err_last": (0, 16, 1), "core_locked": (0, 18, 1),
    "h_active": (1, 0, 13), "v_active": (1, 16, 12), "h_total": (2, 0, 13), "v_total": (2, 16, 12),
    "rx_khz": (3, 0, 18),
}
STICKY = 1 << 17
LAYOUT = 0x01 << 24


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk_px, 6734, unit="ps").start())
    for n in list(FIELDS) + ["rst_px", "clr_px", "clr_tog", "err_any"]:
        getattr(dut, n).value = 0
    dut.rst_px.value = 1
    for _ in range(4):
        await RisingEdge(dut.clk_px)
    dut.rst_px.value = 0
    await RisingEdge(dut.clk_px)


def words(dut):
    v = int(dut.st.value)
    return [(v >> (32 * k)) & 0xFFFFFFFF for k in range(4)]


@cocotb.test()
async def layout(dut):
    await setup(dut)
    await Timer(1, unit="ns")
    assert words(dut) == [LAYOUT, 0, 0, 0], [hex(w) for w in words(dut)]
    rng = random.Random(4)
    for name, (w, lsb, width) in FIELDS.items():
        for v in [(1 << width) - 1, 1, 1 << (width - 1)] + [rng.getrandbits(width) for _ in range(4)]:
            getattr(dut, name).value = v
            await Timer(1, unit="ns")
            exp = [LAYOUT, 0, 0, 0]
            exp[w] |= v << lsb
            assert words(dut) == exp, f"{name} = {v:#x}: {[hex(x) for x in words(dut)]}"
        getattr(dut, name).value = 0
    # everything at once
    exp = [LAYOUT, 0, 0, 0]
    for name, (w, lsb, width) in FIELDS.items():
        v = rng.getrandbits(width)
        getattr(dut, name).value = v
        exp[w] |= v << lsb
    await Timer(1, unit="ns")
    assert words(dut) == exp


async def pulse(dut, name):
    getattr(dut, name).value = 1
    await RisingEdge(dut.clk_px)
    getattr(dut, name).value = 0


async def sticky(dut):
    await RisingEdge(dut.clk_px)
    await Timer(1, unit="ns")
    return bool(words(dut)[0] & STICKY)


@cocotb.test()
async def err_sticky(dut):
    await setup(dut)
    assert not await sticky(dut)
    for clear in ("clr_px", "rst_px", "tog", "tog"):
        await pulse(dut, "err_any")                      # one clock is enough
        assert await sticky(dut)
        for _ in range(50):
            await RisingEdge(dut.clk_px)
        assert await sticky(dut), "did not stick"
        if clear == "tog":                               # asynchronous toggle, either direction
            await Timer(1234, unit="ps")
            dut.clr_tog.value = 1 - int(dut.clr_tog.value)
            for _ in range(4):
                await RisingEdge(dut.clk_px)
        else:
            await pulse(dut, clear)
        assert not await sticky(dut), f"{clear} did not clear"
        for _ in range(20):
            assert not await sticky(dut), "set without an error"
    # an error in the clearing clock survives
    dut.err_any.value = 1
    dut.clr_px.value = 1
    await RisingEdge(dut.clk_px)
    dut.err_any.value = 0
    dut.clr_px.value = 0
    assert await sticky(dut)
