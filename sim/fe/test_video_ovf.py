"""fe_video with 32-entry FIFOs: DDR stalls long enough to overflow them."""
import cocotb
import numpy as np
from cocotb.triggers import ClockCycles

from fe_tb import Timing, expect, match, rand_frame, settle
from test_video import SLOW, finish, send, setup


@cocotb.test()
async def overflow_and_recovery(dut):
    """WREADY low 97 % of the time: the FIFOs overflow, fe_err[1] is set, the frames hit are
    abandoned (never handed over damaged). With the DDR ready again frames flow, the first
    with frm_flags[0]; the flag clears with fe_enable."""
    rng = np.random.default_rng(90)
    t = Timing(64, 48, **SLOW)
    frames = [rand_frame(rng, 64, 48) for _ in range(16)]
    exp = expect(frames, 1, False)
    vid, enc, hp = await setup(dut, hdmi=0)
    await send(vid, t, frames[:5])
    n = len(enc.frames)
    assert n >= 2 and int(dut.fe_err.value) == 0
    hp.w_stall = 0.97
    await send(vid, t, frames[5:9])
    hp.w_stall = 0.0
    assert int(dut.fe_err.value) == 2
    during = match(enc.frames[n:], exp)                       # whatever was handed over is whole
    assert len(during) < 4, during
    await send(vid, t, frames[9:13])
    idx = match(enc.frames[n:], exp)
    assert idx[-2:] == [11, 12], idx
    first_after = next(k for k, i in enumerate(idx) if i >= 9)
    assert enc.frames[n + first_after]["flags"] == 1
    dut._log.info(f"during the stall frames {during} of 5-8 were handed over (whole), then {idx[len(during):]}")
    dut.fe_enable.value = 0
    await ClockCycles(dut.ps_clk, 4)
    assert int(dut.fe_err.value) == 0
    dut.fe_enable.value = 1
    enc.owned.clear()
    n = len(enc.frames)
    await send(vid, t, frames[13:16])
    await finish(dut, vid, hp, t)
    assert match(enc.frames[n:], exp) == [13, 14, 15] and int(dut.fe_err.value) == 0
