"""fe_video end to end: tap -> DDR model, compared byte for byte with the reference model."""
import cocotb
import numpy as np
from cocotb.triggers import ClockCycles, RisingEdge

from fe_tb import (M, Encoder, Timing, T1080, Video, expect, match, rand_frame, settle, start)

SLOW = dict(vfp=40)        # 64 x 48: v blanking long enough for "<= 30 fps" with the bench's PTS scale


def slow(w, h):
    """Timing whose frame period is over 700 bench PTS ticks (the threshold is 600): a
    "<= 30 fps" source. The vertical blanking is then also long enough for a frame to be
    handed over before the next one starts."""
    t = Timing(w, h)
    t.vfp = max(4, -(-10500 // t.h_total) - h - t.vs - t.vbp)
    return t


async def send(vid, t, frames):
    """Frames without a pause in the raster (a pause costs frames: the mode detector then
    measures a different v_total, and fe_frame waits for two equal modes)."""
    for f in frames:
        await vid.frame(f, t)


async def finish(dut, vid, hp, t):
    await vid.blank(t, 4)
    await settle(dut, hp)
    await ClockCycles(dut.ps_clk, 50)


async def setup(dut, avi=0, hdmi=1, cfg=1, enc_kw=None, hp_kw=None, seed=1):
    hp, _ = await start(dut, cfg=cfg, hp_kw=hp_kw, seed=seed)
    enc = Encoder(dut, hp, **(enc_kw or {}))
    vid = Video(dut, hdmi=hdmi, avi=avi)
    return vid, enc, hp


async def play(dut, vid, hp, t, frames):
    """Send frames, then wait until everything written has been answered."""
    for f in frames:
        await vid.frame(f, t)
    await vid.blank(t, 4)
    await settle(dut, hp)
    await ClockCycles(dut.ps_clk, 50)


async def run_seq(dut, t, frames, **kw):
    vid, enc, hp = await setup(dut, **kw)
    await play(dut, vid, hp, t, frames)
    return vid, enc, hp


def check_meta(vid, frames, idx, t, flags_first=1, ycc=0, lim=0, pts0=0):
    """Size, PTS (that of the source frame's first active pixel; pts0: index of source frame
    0 in vid.first_pts) and flags of handed-over frames."""
    for n, (f, i) in enumerate(zip(frames, idx)):
        i += pts0
        assert (f["mbw"], f["mbh"]) == ((t.w + 15) // 16, (t.h + 15) // 16), f
        d = (f["pts"] - vid.first_pts[i]) & ((1 << 33) - 1)
        assert d <= 1 or d == (1 << 33) - 1, f"frame {i}: pts {f['pts']} vs {vid.first_pts[i]} at the first pixel"
        if flags_first is not None:
            want = (flags_first if n == 0 else 0) | (ycc << 1) | (lim << 2)
            assert f["flags"] == want, f"frame {i}: flags {f['flags']:#x}, want {want:#x}"


@cocotb.test()
async def rgb_small(dut):
    """64 x 48 RGB (DVI, full range), slow source: every frame from the first stable one, in
    order, in buffers 0, 1, 2 round (the encoder releases at once), right PTS and flags."""
    rng = np.random.default_rng(10)
    t = Timing(64, 48, **SLOW)
    frames = [rand_frame(rng, 64, 48) for _ in range(7)]
    vid, enc, hp = await run_seq(dut, t, frames, hdmi=0)
    idx = match(enc.frames, expect(frames, 1, False))
    assert idx == list(range(idx[0], 7)) and idx[0] <= 3, idx
    check_meta(vid, enc.frames, idx, t)
    assert int(dut.fe_err.value) == 0 and enc.drops == 0
    assert int(dut.hp_awcache.value) == 3 and int(dut.hp_awprot.value) == 0


FORMATS = (
    # name, avi fields, hdmi, in_type, is422, ycc, lim, (w, h)
    ("RGB limited (Q = 1)", dict(y=0, q=1), 1, 1, False, 0, 1, (64, 32)),
    ("RGB, CE format default (VIC 16)", dict(y=0, q=0, vic=16), 1, 1, False, 0, 1, (40, 27)),
    ("RGB full (Q = 2, VIC 16)", dict(y=0, q=2, vic=16), 1, 0, False, 0, 0, (64, 32)),
    ("YCbCr 4:4:4 BT.709 limited", dict(y=2, c=2), 1, 2, False, 1, 1, (48, 33)),
    ("YCbCr 4:4:4 BT.709 full", dict(y=2, c=2, yq=1), 1, 3, False, 1, 0, (64, 32)),
    ("YCbCr 4:2:2 BT.709 limited", dict(y=1, c=2), 1, 2, True, 1, 1, (50, 30)),
    ("YCbCr 4:2:2 BT.709 full", dict(y=1, c=2, yq=1), 1, 3, True, 1, 0, (64, 32)),
    ("YCbCr 4:4:4 BT.601 limited", dict(y=2, c=1), 1, 4, False, 1, 1, (64, 32)),
    ("YCbCr 4:2:2 BT.601 full (default colorimetry, SD)", dict(y=1, c=0, yq=1), 1, 5, True, 1, 0, (38, 21)),
    ("HDMI without AVI InfoFrame", dict(valid=0, y=2), 1, 0, False, 0, 0, (64, 32)),
)


async def formats(dut, out_full):
    vid, enc, hp = await setup(dut, cfg=out_full)
    rng = np.random.default_rng(20 + out_full)
    exp, meta, base = [], [], 0
    for name, avi, hdmi, in_type, is422, ycc, lim, (w, h) in FORMATS:
        t = slow(w, h)
        dut.vid_avi.value = M.avi_word(**avi)
        vid.hdmi = hdmi
        frames = [rand_frame(rng, w, h, "random" if k % 2 else "ramp") for k in range(5)]
        n0 = len(enc.frames)
        await send(vid, t, frames)
        new = enc.frames[n0:]
        idx = match(new, expect(frames, 2 * in_type + out_full, is422))
        dut._log.info(f"{name} -> {'full' if out_full else 'limited'}, {w}x{h}: frames {idx}")
        assert len(idx) >= 2 and idx == list(range(idx[0], 5)), (name, idx)
        check_meta(vid, new, idx, t, ycc=ycc, lim=lim, pts0=base)
        base += 5
    await finish(dut, vid, hp, t)
    assert len(enc.frames) == n0 + len(new)
    assert int(dut.fe_err.value) == 0 and enc.drops == 0


@cocotb.test()
async def formats_full(dut):
    """Every input format (RGB full / limited, YCbCr 4:4:4 / 4:2:2, BT.709 / BT.601, both
    ranges, no InfoFrame) to full-range output; sizes that need column and row padding, odd
    heights. The raster runs without a pause: a format or size change costs one or two
    frames and never hands over a mixed frame."""
    await formats(dut, 1)


@cocotb.test()
async def formats_limited(dut):
    """The same with limited-range output (fe_cfg[0] = 0)."""
    await formats(dut, 0)


RANGE_STEPS = (
    # avi fields, hdmi, override (fe_cfg[3:2]); every step changes the effective format
    (dict(y=0, q=0, vic=16), 1, 0),            # RGB, CE default: limited
    (dict(y=0, q=0, vic=16), 1, 1),            # ... forced full
    (dict(y=0, q=0, vic=16), 1, 2),            # ... forced limited
    (dict(y=0, q=2, vic=16), 1, 0),            # RGB Q = 2: full
    (dict(y=0, q=2, vic=16), 1, 2),            # ... forced limited
    (dict(y=2, c=2, yq=1), 1, 2),              # YCbCr 4:4:4 BT.709 YQ = 1, forced limited
    (dict(y=2, c=2, yq=1), 1, 1),              # ... forced full
    (dict(y=2, c=2, yq=0), 1, 3),              # YQ = 0, 3 = auto: limited
    (dict(y=1, c=1, yq=0), 1, 1),              # YCbCr 4:2:2 BT.601 YQ = 0, forced full
    (dict(y=1, c=1, yq=2), 1, 0),              # ... YQ = 2, auto: limited
    (dict(), 0, 2),                            # DVI, forced limited
    (dict(), 0, 0),                            # DVI, auto: full
)


@cocotb.test()
async def range_override(dut):
    """Input range override fe_cfg[3:2] (0 / 3 auto, 1 full, 2 limited) end to end against
    the model: RGB and YCbCr inputs with Q / YQ = 0 / 1 / 2 and DVI; the override changes on
    the fly (it reaches fe_frame through the fe_cfg synchroniser), each change of the
    effective format reloads the coefficients between frames and never hands over a mixed
    frame; flags carry the effective range."""
    vid, enc, hp = await setup(dut, cfg=1)
    rng = np.random.default_rng(40)
    w, h = 48, 32
    t = slow(w, h)
    base = 0
    for k, (avi, hdmi, ovr) in enumerate(RANGE_STEPS):
        n = 6 if k == 0 else 4                 # the first: the mode detector starts up
        word = M.avi_word(**avi)
        dut.vid_avi.value = word
        vid.hdmi = hdmi
        dut.fe_cfg.value = 1 | (ovr << 2)
        in_type, is422, ycc, lim, _ = M.decode_avi(word, hdmi, h, ovr)
        frames = [rand_frame(rng, w, h, "random" if j % 2 else "ramp") for j in range(n)]
        n0 = len(enc.frames)
        await send(vid, t, frames)
        new = enc.frames[n0:]
        idx = match(new, expect(frames, 2 * in_type + 1, is422))
        dut._log.info(f"{avi} hdmi={hdmi} override={ovr} -> set {2 * in_type + 1}: frames {idx}")
        assert len(idx) >= 2 and idx == list(range(idx[0], n)), (avi, hdmi, ovr, idx)
        check_meta(vid, new, idx, t, ycc=int(ycc), lim=int(lim), pts0=base)
        base += n
    await finish(dut, vid, hp, t)
    assert int(dut.fe_err.value) == 0 and enc.drops == 0


@cocotb.test()
async def frame_rate(dut):
    """A source faster than the threshold (60 fps class) is encoded every second frame, a
    slower one every frame; fe_cfg[1] forces every frame; the rate and fe_cfg[1] change on
    the fly."""
    rng = np.random.default_rng(30)
    fast, slo = Timing(64, 48), Timing(64, 48, **SLOW)
    frames = [rand_frame(rng, 64, 48) for _ in range(36)]
    vid, enc, hp = await setup(dut, hdmi=0)
    await send(vid, fast, frames[:12])
    await send(vid, slo, frames[12:20])                      # v_total changes: a mode change
    dut.fe_cfg.value = 3
    await send(vid, fast, frames[20:28])
    dut.fe_cfg.value = 1
    await send(vid, fast, frames[28:36])
    await finish(dut, vid, hp, fast)
    idx = match(enc.frames, expect(frames, 1, False))
    dut._log.info(f"frames handed over: {idx}")
    seg = [[i for i in idx if a <= i < b] for a, b in ((0, 12), (12, 20), (20, 28), (28, 36))]
    assert len(seg[0]) >= 4 and all(b - a == 2 for a, b in zip(seg[0], seg[0][1:])), seg[0]
    assert seg[1][-5:] == [15, 16, 17, 18, 19], seg[1]
    assert seg[2][-5:] == [23, 24, 25, 26, 27], seg[2]
    assert len(seg[3]) == 4 and all(b - a == 2 for a, b in zip(seg[3], seg[3][1:])), seg[3]
    check_meta(vid, enc.frames, idx, fast, flags_first=None)
    assert int(dut.fe_err.value) == 0 and enc.drops == 0


async def fifo_watch(dut, peak):
    while True:
        await ClockCycles(dut.vid_clk, 16)
        peak[0] = max(peak[0], int(dut.dut.lfifo.wused.value))
        peak[1] = max(peak[1], int(dut.dut.cfifo.wused.value))


async def wide(dut, h, hp_kw, name, vbp=3):
    """1920 pixels wide with the CEA 1080p horizontal timing (2200 clocks per line at
    148.5 MHz against FCLK0 100 MHz), h lines: the line rate of 1080p60."""
    rng = np.random.default_rng(40 + h)
    t = Timing(1920, h, vfp=3, vs=2, vbp=vbp, **T1080)
    frames = [rand_frame(rng, 1920, h, "random" if k == 3 else "ramp") for k in range(5)]
    vid, enc, hp = await setup(dut, avi=M.avi_word(y=1, c=2), hp_kw=hp_kw)
    peak = [0, 0]
    w = cocotb.start_soon(fifo_watch(dut, peak))
    await play(dut, vid, hp, t, frames)
    w.cancel()
    idx = match(enc.frames, expect(frames, 5, True))
    dut._log.info(f"{name}: frames {idx}, fe_err {int(dut.fe_err.value)}, drops {enc.drops}, peak {peak}")
    assert idx == list(range(idx[0], 5)) and len(idx) >= 2, idx
    check_meta(vid, enc.frames, idx, t, ycc=1, lim=1)
    assert enc.frames[0]["mbw"] == 120
    assert int(dut.fe_err.value) == 0 and enc.drops == 0
    dut._log.info(f"{name}: peak FIFO fill luma {peak[0]}, chroma {peak[1]} of 511 entries; "
                  f"{hp.nburst} bursts, {hp.beats} beats")
    return peak


@cocotb.test()
async def wide_1080_timing(dut):
    """1920 x 24 (8 padding rows, as 1080 -> 1088), YCbCr 4:2:2 input, DDR always ready: the
    writer keeps up with the 1080p60 line rate; the FIFOs fill only in the last line (row
    padding) and stay far from full."""
    peak = await wide(dut, 24, None, "1920x24, DDR ready")
    assert peak[0] < 300 and peak[1] < 300, peak


@cocotb.test()
async def wide_backpressure(dut):
    """1920 x 20 (12 padding rows) with AWREADY / WREADY low 40 % of the time and B responses
    up to 30 clocks late (at most 8 bursts outstanding): same bytes, no overflow. The
    vertical blanking is 25 lines here (1080p has 45): the 4,800 bursts of the last line's
    13 copies need about 9 line times at this DDR rate, and an 8-line blanking overflows
    the luma FIFO (seen while building)."""
    await wide(dut, 20, dict(aw_stall=0.4, w_stall=0.4, b_delay=(0, 30)), "1920x20, stalls", vbp=20)


@cocotb.test()
async def buffers_drop_release(dut):
    """The encoder holds every frame: three are handed over (buffers 0, 1, 2), further ones
    are dropped whole (drop_pulse each, no write into a held buffer: checked on every beat);
    after a release the next frame is taken into that buffer with frm_flags[0]; frames then
    flow again with a slow encoder (hand-off delayed, late releases)."""
    rng = np.random.default_rng(50)
    t = Timing(64, 48, **SLOW)
    frames = [rand_frame(rng, 64, 48) for _ in range(22)]
    exp = expect(frames, 1, False)
    vid, enc, hp = await setup(dut, hdmi=0, enc_kw=dict(hold=None))
    await send(vid, t, frames[:9])
    idx = match(enc.frames, exp)
    assert len(idx) == 3 and idx == list(range(idx[0], idx[0] + 3)), idx
    assert [f["buf"] for f in enc.frames] == [0, 1, 2]
    assert enc.drops == 9 - (idx[0] + 3), enc.drops
    d0 = enc.drops
    enc.release(1)
    await send(vid, t, frames[9:12])
    f = enc.frames[3]
    assert match([f], exp) == [9] and f["buf"] == 1 and f["flags"] == 1 and len(enc.frames) == 4
    assert enc.drops == d0 + 2
    enc.hold, enc.take_delay = 6000, 2000             # 0.9 and 0.3 frame periods
    for b in (0, 1, 2):
        enc.release(b)
    await send(vid, t, frames[12:22])
    await finish(dut, vid, hp, t)
    idx = match(enc.frames[4:], exp)
    assert idx == list(range(12, 22)), idx
    assert [f["flags"] for f in enc.frames[4:]] == [1] + [0] * 9
    assert len({f["buf"] for f in enc.frames[4:]}) >= 2
    assert enc.drops == d0 + 2 and int(dut.fe_err.value) == 0


@cocotb.test()
async def mode_change_and_loss(dut):
    """Mid-frame events in a running raster: vsync before the last line, a line of the wrong
    length, a switch to another resolution in the middle of a frame (and back), the video
    reset (clock loss) in the middle of a frame and right after the last pixel. Never a
    partial or mixed frame in the hand-off (every frame handed over equals one source
    frame); frames flow again within four frames, the first with frm_flags[0]; no error
    flag, no drop."""
    rng = np.random.default_rng(60)
    t = Timing(64, 48, **SLOW)
    t2 = slow(48, 36)
    frames = [rand_frame(rng, 64, 48) for _ in range(35)]
    small = [rand_frame(rng, 48, 36) for _ in range(5)]
    exp = expect(frames, 1, False) + expect(small, 1, False)
    vid, enc, hp = await setup(dut, hdmi=0)
    await send(vid, t, frames[:5])
    n = len(enc.frames)
    assert n >= 2

    async def after(first, count, tt=t, src=frames, off=0):
        """`count` good frames src[first:]: the last ones are handed over, the first flagged."""
        nonlocal n
        await send(vid, tt, src[first:first + count])
        new = enc.frames[n:]
        idx = match(new, exp)
        last = off + first + count - 1
        assert len(idx) >= count - 3 and idx == list(range(last - len(idx) + 1, last + 1)), (first, idx)
        assert [f["flags"] for f in new] == [1] + [0] * (len(new) - 1), (first, [f["flags"] for f in new])
        n = len(enc.frames)

    await vid.frame(frames[5], t, cut_at=(20, 30))            # vsync early
    await after(6, 4)
    await vid.frame(frames[10], t, line_w={17: 60})           # short line
    await after(11, 4)
    await vid.frame(frames[15], t, cut_at=(30, 63))           # switch resolution mid-frame
    await after(0, 5, tt=t2, src=small, off=35)
    assert (enc.frames[-1]["mbw"], enc.frames[-1]["mbh"]) == (3, 3)
    await after(16, 4)                                        # and back
    await vid.frame(frames[20], t, cut_at=(25, 10))           # loss of video mid-frame
    dut.vid_rst.value = 1
    await ClockCycles(dut.vid_clk, 20)
    dut.vid_rst.value = 0
    await after(21, 4)
    await vid.frame(frames[25], t, cut_at=(47, 63))           # reset right after the last pixel
    dut.vid_rst.value = 1
    await ClockCycles(dut.vid_clk, 5)
    dut.vid_rst.value = 0
    await ClockCycles(dut.vid_clk, 3000)
    n = len(enc.frames)                                       # (frame 25: whole or not at all)
    await after(26, 4)
    await vid.frame(frames[30], t, line_w={0: 70})            # first line too long
    await after(31, 4)
    await finish(dut, vid, hp, t)
    idx = match(enc.frames, exp)
    assert not {5, 10, 15, 20, 30} & set(idx), idx
    assert int(dut.fe_err.value) == 0 and enc.drops == 0


@cocotb.test()
async def axi_error_and_disable(dut):
    """A DECERR on one burst: fe_err[0], that frame is not handed over, the following ones
    are (first with frm_flags[0]). fe_enable low: nothing is written, hand-off stops, flags
    clear; high again (in the middle of a frame): the next frame is the first one handed
    over, with frm_flags[0], into buffer 0. Low and high within one frame: that frame is
    lost, the next is handed over."""
    rng = np.random.default_rng(70)
    t = Timing(64, 48, **SLOW)
    frames = [rand_frame(rng, 64, 48) for _ in range(20)]
    exp = expect(frames, 1, False)
    vid, enc, hp = await setup(dut, hdmi=0, hp_kw=dict(b_delay=(0, 20)))
    await send(vid, t, frames[:5])
    n = len(enc.frames)
    assert match(enc.frames, exp)[-1] == 4
    hp.err_bursts[hp.nburst + 100] = 3
    await send(vid, t, frames[5:9])
    idx = match(enc.frames[n:], exp)
    assert idx == [6, 7, 8], idx
    assert enc.frames[n]["flags"] == 1 and int(dut.fe_err.value) == 1
    n = len(enc.frames)
    dut.fe_enable.value = 0
    await send(vid, t, frames[9:12])
    assert int(dut.fe_err.value) == 0
    nb = hp.nburst
    task = cocotb.start_soon(vid.frame(frames[12], t))        # enable in the middle of a frame
    await ClockCycles(dut.vid_clk, t.clocks // 3)
    dut.fe_enable.value = 1
    enc.owned.clear()
    await task
    assert hp.nburst == nb and len(enc.frames) == n
    await send(vid, t, frames[13:17])
    idx = match(enc.frames[n:], exp)
    assert idx == [13, 14, 15, 16], idx
    assert enc.frames[n]["flags"] == 1 and enc.frames[n]["buf"] == 0
    n = len(enc.frames)
    task = cocotb.start_soon(vid.frame(frames[17], t))        # disable in the middle of a frame
    await ClockCycles(dut.vid_clk, t.clocks // 3)
    dut.fe_enable.value = 0
    await ClockCycles(dut.ps_clk, 100)
    dut.fe_enable.value = 1
    enc.owned.clear()
    await task
    await send(vid, t, frames[18:20])
    await finish(dut, vid, hp, t)
    idx = match(enc.frames[n:], exp)
    assert idx == [18, 19], idx
    assert enc.frames[n]["flags"] == 1
    assert int(dut.fe_err.value) == 0 and enc.drops == 0


@cocotb.test()
async def unsupported(dut):
    """YCbCr 4:2:0 input (AVI Y = 3) and a 1936-pixel-wide mode: nothing is written or
    handed over and fe_err[2] is set (once the mode has been seen at two frames in a row); a
    supported mode afterwards is captured, the flag stays until fe_enable falls."""
    rng = np.random.default_rng(80)
    t = Timing(64, 48, **SLOW)
    frames = [rand_frame(rng, 64, 48) for _ in range(10)]
    vid, enc, hp = await setup(dut, avi=M.avi_word(y=3))
    await play(dut, vid, hp, t, frames[:4] + frames[:3])
    assert not enc.frames and hp.nburst == 0 and int(dut.fe_err.value) == 4
    dut.fe_enable.value = 0
    await ClockCycles(dut.ps_clk, 4)
    dut.fe_enable.value = 1
    dut.vid_avi.value = 0
    tw = Timing(1936, 4, vfp=2, **T1080)
    await play(dut, vid, hp, tw, [rand_frame(rng, 1936, 4, "ramp")] * 7)
    assert not enc.frames and hp.nburst == 0 and int(dut.fe_err.value) == 4
    await play(dut, vid, hp, t, frames[4:10])
    idx = match(enc.frames, expect(frames, 1, False))
    assert idx and idx[-1] == 9 and int(dut.fe_err.value) == 4
    dut.fe_enable.value = 0
    await ClockCycles(dut.ps_clk, 4)
    assert int(dut.fe_err.value) == 0
