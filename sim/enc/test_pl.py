"""Bench `pl`: the whole mode A PL data path in one simulation (tb/pl_tb.v: the real fe_video
and the real enc_top with h264_core, wired as in rtl/top/mode_a_top.v): video on the capture
tap -> colour conversion, 4:2:0, MB tiling -> input frames in DDR (S_AXI_HP1) -> feeder ->
core -> reference frames and the NAL ring in DDR -> index, read by the PS model as the pump
does. Not in it: hdmi_rx_board (the TMDS receiver in front of the tap; the bench drives
vid_tap, vid_avi and the clocks directly, with sim/fe's video source) and the PS7.

Per test, a few 64 x 48 frames (4 x 3 MBs) of smooth RGB content, pixel clock 148.5 MHz,
FCLK0 100 MHz, core clock 71.67 MHz, random AXI stalls:
  * every index entry belongs to a frame the video half handed over (same PTS, in order);
  * that frame's tiles in DDR == sim/fe's reference model of the conversion (fe_model.py)
    of the source frame on the tap with that PTS;
  * the slice NAL from the ring == the model encoder's NAL for those tiles (as bench
    `enc_core`), the reference frame in DDR == the model's reconstruction;
  * SPS/PPS (h264hdr.py) + all NALs: ffmpeg decodes silently to the reconstruction.

p1_rgb_dvi       DVI RGB full range, slow source: every frame from the first stable one is
                 coded (IDR + P ...), no drops.
p2_fast_source   the source runs faster than the encoder can hand its frames on (the PS reads
                 nothing until two frames were dropped; 4 KiB ring): the video half drops frames
                 (three buffers), DROP_IN counts them, the frame after a drop is an IDR and
                 carries the count; the stream still decodes to the reconstruction. The core's
                 bounded-liveness checkers report the long NAL stall; they are not counted.
"""
import os
import random
import sys
from pathlib import Path

import cocotb
import numpy as np
from cocotb.clock import Clock
from cocotb.handle import HierarchyArrayObject, HierarchyObject
from cocotb.triggers import ClockCycles, RisingEdge, ReadOnly

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(os.environ.get("ENC_FE_ROOT", ROOT)) / "sim/fe"))
from fe_tb import Timing, Video as TapVideo, expect, rand_frame, VID_PS, SYS_PS    # noqa: E402

import intra            # noqa: E402
from axi import AxiWr   # noqa: E402
from enctb import *     # noqa: F401,F403,E402
from enctb import EncTb, v      # noqa: E402
from test_enc_core import Seq, check, ffmpeg_check, tiles_to_yuv     # noqa: E402

SEED = int(os.environ.get("ENC_SEED", "1"))
W, H, MBW, MBH = 64, 48, 4, 3


class Pl:
    def __init__(self, dut, seed):
        self.dut = dut
        self.tb = EncTb(dut, seed, video_model=False)
        cocotb.start_soon(Clock(dut.vid_clk, VID_PS, unit="ps").start())
        cocotb.start_soon(Clock(dut.sys_clk, SYS_PS, unit="ps").start())
        self.hp1 = AxiWr(dut, dut.aclk, "hp_", self.tb.ddr, rng=random.Random(seed + 100))
        self.handed = []            # (pts, buf, flags, tiles) at each hand-over
        self.drops = 0
        self.rel = []
        cocotb.start_soon(self._watch())

    async def reset(self):
        d = self.dut
        d.vid_rst.value = 1
        d.vid_tap.value = 0
        d.vid_avi.value = 0
        await self.tb.hard_reset()
        await ClockCycles(d.vid_clk, 8)
        d.vid_rst.value = 0
        await ClockCycles(d.aclk, 60)
        self.vid = TapVideo(d, hdmi=0)

    async def _watch(self):
        d = self.dut
        while True:
            await RisingEdge(d.aclk)
            await ReadOnly()
            if v(d.frm_valid) and v(d.frm_ready):
                buf, n = v(d.frm_buf), 384 * v(d.frm_mbw) * v(d.frm_mbh)
                self.handed.append(dict(pts=v(d.frm_pts), buf=buf, flags=v(d.frm_flags), mbw=v(d.frm_mbw),
                                        mbh=v(d.frm_mbh), tiles=self.tb.ddr.read(IN0 + STRIDE * buf, n)))
            self.drops += v(d.drop_pulse)
            if v(d.rel_valid) and v(d.fe_enable):
                self.rel.append(v(d.rel_buf))


def liveness_errors(h):
    """Sum of n_err of the core's liveness_check instances (rtl/h264/sim): their bounds assume
    the NAL output is not held back for long, which a full ring does."""
    n = 0
    names = {c._name for c in h}
    if {"n_err", "outstanding", "max_lat"} <= names:
        return v(h.n_err)
    for c in h:
        if isinstance(c, (HierarchyObject, HierarchyArrayObject)):
            n += liveness_errors(c)
    return n


async def run(dut, seed, n_frames, vfp, stall, qp=28, idr_interval=6, expect_drops=False, ring_size=1 << 24,
              ps_hold=False):
    pl = Pl(dut, seed)
    tb = pl.tb
    await pl.reset()
    tb.stalls(stall, lat=(1, 16), b_delay=(0, 16))
    pl.hp1.aw_stall = pl.hp1.w_stall = stall
    rng = np.random.default_rng(seed)
    t = Timing(W, H, vfp=vfp)
    await tb.start(qp=qp, idr_interval=idr_interval, ring_size=ring_size)
    assert v(dut.fe_enable) == 1
    frames = [rand_frame(rng, W, H, "ramp") for _ in range(n_frames)]
    want_tiles = expect(frames, 1, False)       # DVI RGB full range -> BT.709 full range

    async def source():
        for f in frames:
            await pl.vid.frame(f, t)
        await pl.vid.blank(t, 4)
    src_task = cocotb.start_soon(source())

    while ps_hold and pl.drops < 2 and not src_task.done():
        await ClockCycles(dut.aclk, 100)        # the PS reads nothing until the video half has
                                                # dropped frames (ring full, the encoder waits)
    s = Seq(MBW, MBH, idr_interval, dut.enc.core)
    seen = []
    k = 0
    while True:
        # wait for an entry; stop when the source has ended and every handed-over frame is coded
        # (the source's last front porch can outlast the last frame's encode)
        n, idle, done = 0, 0, False
        while not (await tb.rd(IDX_ID)) & (1 << 31):
            if src_task.done() and k == len(pl.handed):
                idle += 1                       # the last frame may still be on its way
                if idle > 200:
                    done = True
                    break
            n += 1
            assert n * 20 < 400000, f"no index entry ({k} of {len(pl.handed)} handed-over frames coded): " + tb.state()
            await tb.clocks(20)
        if done:
            break
        e = await tb.get(limit=400000)
        h = pl.handed[k]
        assert e["pts"] == h["pts"], f"entry {k}: PTS {e['pts']} is not the next handed-over frame's ({h['pts']})"
        assert (h["mbw"], h["mbh"]) == (MBW, MBH)
        # which source frame: the one whose first active pixel had this PTS
        idx = [i for i, p in enumerate(pl.vid.first_pts) if (h["pts"] - p + 1) & 0x1FFFFFFFF <= 2]     # the video half's copy lags the counter
        assert len(idx) == 1, f"entry {k}: PTS {h['pts']} matches source frames {idx} of {pl.vid.first_pts}"
        same = [j for j, w in enumerate(want_tiles) if w == h["tiles"]]
        assert h["tiles"] == want_tiles[idx[0]], f"entry {k} (PTS {h['pts']}, source frame {idx[0]} of PTS " \
            f"{pl.vid.first_pts}): input frame in DDR != the conversion model (equal to source frames {same})"
        pic = intra.Pic(MBW, MBH)
        yuv = tiles_to_yuv(h["tiles"], MBW, MBH)
        n = 256 * MBW * MBH
        pic = intra.Pic(MBW, MBH, list(yuv[:n]), list(yuv[n:n + n // 4]), list(yuv[n + n // 4:]))
        s.need_idr = s.need_idr or bool(h["flags"] & 1)
        f = s.encode(pic, qp)
        check(tb, e, f, f"source frame {idx[0]}", recon=not expect_drops)
        if h["flags"] & 1 and k:
            assert e["idr"], f"flagged frame: {e}"
        seen.append((idx[0], e["idr"], e["dropped"]))
        k += 1
    await tb.clocks(50)
    assert seen and [i for i, _, _ in seen] == sorted({i for i, _, _ in seen}), f"source order: {seen}"
    n_live = liveness_errors(dut.enc.core) if expect_drops else 0
    if n_live:
        dut._log.info("%d bounded-liveness reports in the core while its NAL output waited for ring "
                      "space (expected with a full ring; not counted)", n_live)
    assert int(dut.fe_err.value) == 0 and v(dut.sim_n_err) - n_live == 0
    assert pl.rel == [h["buf"] for h in pl.handed], "one release per handed-over frame, in order"
    assert await tb.rd(DROP_IN) == pl.drops and await tb.rd(FRAMES) == len(seen)
    assert await tb.rd(SIZE) == (H << 16) | W
    assert await tb.rd(ABORTS) == 0 and await tb.rd(AXI_ERR) == 0
    assert tb.axi_idle() and pl.hp1.idle()
    ffmpeg_check(dut, s.frames, f"pl{seed}")
    dut._log.info("%d source frames, %d coded (source index, IDR, dropped before): %s; %d dropped", n_frames,
                  len(seen), seen, pl.drops)
    return pl, seen


@cocotb.test()
async def p1_rgb_dvi(dut):
    pl, seen = await run(dut, SEED, 6, vfp=260, stall=0.15)
    assert pl.drops == 0 and len(seen) >= 3, seen
    idx = [i for i, _, _ in seen]
    assert idx == list(range(idx[0], 6)), f"every frame from the first stable one: {idx}"
    assert [i for _, i, _ in seen][:2] == [1, 0]


@cocotb.test()
async def p2_fast_source(dut):
    # the encoder alone is faster than this source (about 30 us per 64 x 48 frame against
    # 65 us); a PS that reads nothing until two frames were dropped and a 4 KiB ring (about
    # five frames) make it wait; the frames after that are coded again
    pl, seen = await run(dut, SEED + 1, 14, vfp=40, stall=0.3, expect_drops=True, ring_size=4096,
                         ps_hold=True)
    assert pl.drops > 0, "the source was not faster than the encoder"
    assert 0 < sum(d for _, _, d in seen) <= pl.drops, seen
