"""cap_audio's bring-up status words (EXT_ST; HDMI_ST 0x58 .. HDMI_CLK 0x64): `ext_st` is read
back word for word after the two-flop synchronisers, a write to HDMI_ST (only) toggles
`ext_clr`, and the capture registers around them are unchanged. With EXT_ST = 0 (the
bring-up tops) the four words read 0 and `ext_clr` never moves."""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer

from axi_models import Gp0Master
from capdrv import *  # noqa: F401,F403

WORDS = (HDMI_ST, HDMI_MODE, HDMI_TOTAL, HDMI_CLK)


async def setup(dut):
    cocotb.start_soon(Clock(dut.aclk, 10, unit="ns").start())
    for s in ("pts_now", "s_valid", "s_data", "hp_awready", "hp_wready", "hp_bvalid", "hp_bresp", "ext_st"):
        getattr(dut, s).value = 0
    dut.aresetn.value = 0
    gp = Gp0Master(dut, dut.aclk, rng=random.Random(3))
    for _ in range(5):
        await RisingEdge(dut.aclk)
    dut.aresetn.value = 1
    for _ in range(3):
        await RisingEdge(dut.aclk)
    assert await gp.read(MAGIC) == MAGIC_VAL
    return gp


@cocotb.test()
async def status_words(dut):
    gp = await setup(dut)
    on = int(dut.EXT_ST.value)
    rng = random.Random(77)
    vals = [0, (1 << 128) - 1] + [1 << b for b in range(0, 128, 7)] + [rng.getrandbits(128) for _ in range(12)]
    for v in vals:
        # asynchronous to aclk: change between clock edges
        await RisingEdge(dut.aclk)
        await Timer(rng.randrange(1, 9), unit="ns")
        dut.ext_st.value = v
        for _ in range(4):
            await RisingEdge(dut.aclk)
        for k, off in enumerate(WORDS):
            got = await gp.read(off)
            exp = (v >> (32 * k)) & 0xFFFFFFFF if on else 0
            assert got == exp, f"0x{off:02X}: read {got:08X}, expected {exp:08X} (EXT_ST {on})"
    # the neighbours are what they were
    assert await gp.read(PTS_HI) == 0 and await gp.read(0x68) == 0 and await gp.read(MAGIC) == MAGIC_VAL


@cocotb.test()
async def clear_toggle(dut):
    gp = await setup(dut)
    on = int(dut.EXT_ST.value)
    t = int(dut.ext_clr.value)
    assert t == 0
    for off in (CTRL, RING_SIZE, IDX_POP, PTS_LO, HDMI_MODE, HDMI_TOTAL, HDMI_CLK, 0x68):
        await gp.write(off, 0 if off == CTRL else 0x1000)
        assert int(dut.ext_clr.value) == t, f"write to 0x{off:02X} moved ext_clr"
    for n in range(1, 6):
        await gp.write(HDMI_ST, n)
        await RisingEdge(dut.aclk)
        await RisingEdge(dut.aclk)
        exp = (n & 1) if on else 0
        assert int(dut.ext_clr.value) == exp, f"after {n} writes to HDMI_ST: ext_clr {int(dut.ext_clr.value)}"
    assert await gp.read(RING_SIZE) == 0x1000
