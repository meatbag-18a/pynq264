"""fe_video end to end: tap -> DDR model, compared byte for byte with the reference model."""
import cocotb
import numpy as np
from cocotb.triggers import ClockCycles, RisingEdge

from fe_tb import (M, Encoder, Timing, T1080, Video, expect, match, rand_frame, settle, start)

SLOW = dict(vfp=40)        # v blanking long enough for "<= 30 fps" with the bench's PTS scale


async def run_seq(dut, t, frames, avi=0, hdmi=1, cfg=1, warm=3, enc_kw=None, hp_kw=None, seed=1):
    """Warm-up frames (mode detection), then `frames`; returns (video, encoder, hp)."""
    hp, _ = await start(dut, cfg=cfg, hp_kw=hp_kw, seed=seed)
    enc = Encoder(dut, hp, **(enc_kw or {}))
    vid = Video(dut, hdmi=hdmi, avi=avi)
    for f in frames[:warm]:
        await vid.frame(f, t)
    for f in frames[warm:]:
        await vid.frame(f, t)
    await vid.blank(t, 4)
    await settle(dut, hp)
    await ClockCycles(dut.ps_clk, 50)
    return vid, enc, hp


def check_meta(vid, enc, idx, t, flags_first=1, ycc=0, lim=0):
    for n, (f, i) in enumerate(zip(enc.frames, idx)):
        assert (f["mbw"], f["mbh"]) == ((t.w + 15) // 16, (t.h + 15) // 16), f
        d = (f["pts"] - vid.first_pts[i]) & ((1 << 33) - 1)
        assert d <= 1, f"frame {i}: pts {f['pts']} vs {vid.first_pts[i]} at the first pixel"
        want = (flags_first if n == 0 else 0) | (ycc << 1) | (lim << 2)
        assert f["flags"] == want, f"frame {i}: flags {f['flags']:#x}, want {want:#x}"


@cocotb.test()
async def rgb_small(dut):
    """64 x 48 RGB (DVI, full range), slow source: every frame from the first stable one."""
    rng = np.random.default_rng(10)
    t = Timing(64, 48, **SLOW)
    frames = [rand_frame(rng, 64, 48) for _ in range(7)]
    vid, enc, hp = await run_seq(dut, t, frames, hdmi=0)
    idx = match(enc.frames, expect(frames, 1, False))
    assert idx == list(range(idx[0], 7)) and idx[0] <= 3, idx
    check_meta(vid, enc, idx, t)
    assert int(dut.fe_err.value) == 0 and enc.drops == 0
