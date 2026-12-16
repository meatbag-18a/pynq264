"""fe_frame alone (mode, AVI and PTS driven directly): frame-rate rule with the real 90 kHz
numbers, AVI decode against the model, mode stability, unsupported modes, aborts, markers."""
import cocotb
import numpy as np
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge

from fe_tb import M


def mode_word(w, h, interlaced=0, h_total=None, v_total=None):
    h_total = h_total or w + 20
    v_total = v_total or h + 6
    return (interlaced << 52) | (1 << 51) | (1 << 50) | (h << 38) | (v_total << 26) | (w << 13) | h_total


class Src:
    """Drives tap / mode / avi / pts of fe_frame and records what comes out."""

    def __init__(self, dut):
        self.dut, self.clk = dut, dut.clk
        self.pts = 1000
        self.sofs = []         # per captured frame: dict of the per-frame outputs at s_sof
        self.aborts = 0
        self.pix = []          # (data, sof, eol, lastrow) of the current capture
        cocotb.start_soon(self._mon())
        cocotb.start_soon(self._csc())

    async def _csc(self):
        """fe_csc's side: the requested set is loaded (at once) whenever no frame is held."""
        dut = self.dut
        dut.csc_sel.value = 15
        dut.csc_ready.value = 1
        while True:
            await RisingEdge(self.clk)
            if not int(dut.hold.value):
                dut.csc_sel.value = int(dut.sel_req.value)

    async def _mon(self):
        dut = self.dut
        while True:
            await RisingEdge(self.clk)
            if int(dut.s_abort.value):
                self.aborts += 1
            if int(dut.s_v.value):
                sof = int(dut.s_sof.value)
                if sof:
                    self.sofs.append(dict(sel=int(dut.csc_sel.value), is422=int(dut.is422.value),
                                          pts=int(dut.hdr_pts.value), mbw=int(dut.hdr_mbw.value),
                                          mbh=int(dut.hdr_mbh.value), vpad=int(dut.hdr_vpad.value),
                                          disc=int(dut.hdr_disc.value), ycc=int(dut.hdr_ycc.value),
                                          lim=int(dut.hdr_lim.value), n=self.nframe))
                    self.pix = []
                self.pix.append((int(dut.s_d.value), sof, int(dut.s_eol.value), int(dut.s_lastrow.value)))

    nframe = 0

    async def frame(self, w, h, period=20, mode=None, hdmi=1, data=None, lines=None, widths=None,
                    hblank=4, early_vsync_at=None, tight=False):
        """vsync, then `lines` (default h) lines of `w` pixels; mode defaults to (w, h).
        tight: vsync rises with the first pixel (vsync and DE in the same tap word, one
        clock), the corner where the frame decision sees vsync's updates at once."""
        dut = self.dut
        self.nframe += 1
        dut.mode.value = mode if mode is not None else mode_word(w, h)
        for _ in range(period if tight else period - 7):  # the PTS ticks one by one
            self.pts = (self.pts + 1) & ((1 << 33) - 1)
            dut.pts.value = self.pts
            await RisingEdge(self.clk)
        base = hdmi << 24
        if not tight:
            dut.tap.value = base | (1 << 25)             # vsync (v_pol = 1: active high)
            await ClockCycles(self.clk, 3)
            dut.tap.value = base
            for _ in range(7):                           # the PTS moves on before the first pixel
                self.pts = (self.pts + 1) & ((1 << 33) - 1)
                dut.pts.value = self.pts
                await RisingEdge(self.clk)
        self.first_pts = self.pts
        n = h if lines is None else lines
        for r in range(n):
            lw = widths.get(r, w) if widths else w
            for x in range(lw):
                d = int(data[r, x]) if data is not None else ((r << 12) | x)
                vs = (1 << 25) if tight and r == 0 and x == 0 else 0
                dut.tap.value = base | (1 << 27) | vs | d
                await RisingEdge(self.clk)
                if early_vsync_at == (r, x):
                    dut.tap.value = base
                    await RisingEdge(self.clk)
                    return
            dut.tap.value = base
            await ClockCycles(self.clk, hblank)
        await ClockCycles(self.clk, 4)


async def init(dut, cfg_full=1, cfg_every=1):
    cocotb.start_soon(Clock(dut.clk, 6734, "ps").start())
    dut.tap.value = 0
    dut.mode.value = 0
    dut.avi.value = 0
    dut.pts.value = 0
    dut.cfg_full.value = cfg_full
    dut.cfg_every.value = cfg_every
    dut.cfg_range.value = 0
    dut.disc_set.value = 0
    dut.rst.value = 1
    await ClockCycles(dut.clk, 4)
    dut.rst.value = 0
    await ClockCycles(dut.clk, 2)
    return Src(dut)


async def captured(src, n, **kw):
    """Send n frames; return the frame numbers (1-based within this call) that were captured."""
    start = src.nframe
    k0 = len(src.sofs)
    for _ in range(n):
        await src.frame(8, 2, **kw)
    return [s["n"] - start for s in src.sofs[k0:]]


@cocotb.test()
async def rate_rule(dut):
    """90 kHz periods: 3000 / 3003 / 3750 (30, 29.97, 24 fps) every frame; 1500 / 1501 /
    1800 (60, 59.94, 50 fps) every second frame; the threshold is 2400 ticks; cfg_every
    takes all."""
    src = await init(dut, cfg_every=0)
    for period in (3000, 3003, 3750, 2400, 9000):
        await captured(src, 3, period=period)                 # let the measurement settle
        got = await captured(src, 6, period=period)
        assert got == [1, 2, 3, 4, 5, 6], (period, got)
    for period in (1500, 1501, 1800, 2399, 750):
        await captured(src, 3, period=period)
        got = await captured(src, 8, period=period)
        assert got in ([1, 3, 5, 7], [2, 4, 6, 8]), (period, got)
    dut.cfg_every.value = 1
    await captured(src, 2, period=1500)
    got = await captured(src, 6, period=1500)
    assert got == [1, 2, 3, 4, 5, 6], got
    # PTS wrap: the period is a modular difference
    dut.cfg_every.value = 0
    src.pts = (1 << 33) - 4000
    await captured(src, 2, period=1500)
    got = await captured(src, 8, period=1500)
    assert got in ([1, 3, 5, 7], [2, 4, 6, 8]), got


@cocotb.test()
async def rate_rule_tight(dut):
    """Rate rule with vsync rising together with the first pixel: after a run of 60 fps
    frames (every second one taken, so the drop phase varies with the run length), the
    first 30 fps frame is taken: the decision uses the period measured at this vsync."""
    src = await init(dut, cfg_every=0)
    await captured(src, 3, period=3000, tight=True)
    for n in (3, 4, 5, 6):
        got = await captured(src, n, period=1500, tight=True)
        assert len(got) in (n // 2, (n + 1) // 2), (n, got)
        got = await captured(src, 1, period=3000, tight=True)
        assert got == [1], (n, got)


@cocotb.test()
async def avi_decode(dut):
    """Input format from the AVI InfoFrame against the model's decision table: all Y, Q, YQ,
    C values, EC, IT / CE VICs, SD / HD height, DVI and missing InfoFrame, both output
    ranges. A frame is captured (after one skipped for the format change) with the right
    coefficient set, or the format is flagged unsupported."""
    src = await init(dut)
    rng = np.random.default_rng(5)
    combos = [(1, 1, y, q, 0, 0, 0, vic, 720, 1) for y in range(5) for q in range(4) for vic in (0, 1, 2, 16)]
    combos += [(1, 1, y, 0, yq, c, ec, 16, v, 1) for y in (1, 2) for yq in range(4) for c in range(4)
               for ec in range(8) for v in (576, 577)]
    combos += [(0, 1, 2, 1, 1, 1, 0, 16, 480, 1), (1, 0, 2, 1, 1, 1, 0, 16, 480, 1), (1, 1, 2, 0, 1, 2, 0, 4, 720, 0),
               (1, 1, 0, 0, 0, 0, 0, 16, 1080, 0), (1, 1, 1, 0, 0, 0, 0, 16, 1080, 0)]
    prev = None
    for (hdmi, valid, y, q, yq, c, ec, vic, v, full) in combos:
        avi = M.avi_word(valid, y, c, ec, q, yq, vic)
        dut.avi.value = avi
        dut.cfg_full.value = full
        m = mode_word(8, v)
        k0 = len(src.sofs)
        for _ in range(4):
            await src.frame(8, v, mode=m, hdmi=hdmi, lines=1)     # cut after one line: aborts
        in_type, is422, ycc, lim, uns = M.decode_avi(avi, hdmi, v)
        key = (in_type, is422, full, v)
        if uns:
            assert len(src.sofs) == k0 and int(dut.unsup.value) == 1, (y, q, yq, c, ec, vic)
        else:
            assert int(dut.unsup.value) == 0
            s = src.sofs[-1]
            assert len(src.sofs) > k0, (hdmi, valid, y, q, yq, c, ec, vic, v)
            assert (s["sel"], s["is422"], s["ycc"], s["lim"]) == (2 * in_type + full, int(is422), int(ycc), int(lim)), \
                ((hdmi, valid, y, q, yq, c, ec, vic, v, full), s)
        prev = key


@cocotb.test()
async def range_override(dut):
    """Input range override (cfg_range = fe_cfg[3:2]: 0 / 3 auto, 1 full, 2 limited) against
    the model: RGB with Q = 0 / 1 / 2 on CE and IT VICs, YCbCr 4:4:4 / 4:2:2 (BT.709 and
    BT.601) with YQ = 0 / 1 / 2, DVI and no InfoFrame, both output ranges (frames cut after
    one line). A change of the override alone (same InfoFrame, whole frames) is a format
    change: one frame skipped, the next captured with the new set and the discontinuity flag."""
    src = await init(dut)
    combos = [(1, 1, 0, q, 0, 0, vic, 720) for q in range(3) for vic in (1, 16)]
    combos += [(1, 1, y, 0, yq, c, 16, v) for y in (1, 2) for yq in range(3) for (c, v) in ((2, 720), (0, 480))]
    combos += [(0, 1, 0, 0, 0, 0, 16, 720), (1, 0, 0, 0, 0, 0, 16, 720)]
    for full in (1, 0):
        dut.cfg_full.value = full
        for (hdmi, valid, y, q, yq, c, vic, v) in combos:
            avi = M.avi_word(valid, y, c, 0, q, yq, vic)
            dut.avi.value = avi
            m = mode_word(8, v)
            for ovr in (0, 1, 2, 3, 1, 0, 2):
                dut.cfg_range.value = ovr
                k0 = len(src.sofs)
                for _ in range(3):
                    await src.frame(8, v, mode=m, hdmi=hdmi, lines=1)
                in_type, is422, ycc, lim, uns = M.decode_avi(avi, hdmi, v, ovr)
                case = (hdmi, valid, y, q, yq, c, vic, v, full, ovr)
                assert not uns and int(dut.unsup.value) == 0, case
                new = src.sofs[k0:]
                assert len(new) >= 2, (case, new)
                s = new[-1]
                assert (s["sel"], s["is422"], s["ycc"], s["lim"]) == (2 * in_type + full, int(is422), int(ycc), int(lim)), \
                    (case, s)
    # the override flips the effective format: the next frame is skipped, then captured
    # with the new set and disc = 1
    dut.cfg_full.value = 1
    dut.avi.value = M.avi_word(1, 0, 0, 0, 0, 0, 16)           # RGB, Q = 0, VIC 16: limited
    dut.cfg_range.value = 0
    for _ in range(3):
        await src.frame(8, 2)
    assert src.sofs[-1]["sel"] == 3
    k0, n0 = len(src.sofs), src.nframe
    dut.cfg_range.value = 1
    for _ in range(3):
        await src.frame(8, 2)
    new = src.sofs[k0:]
    assert [(s["n"] - n0, s["sel"], s["disc"], s["lim"]) for s in new] == [(2, 1, 1, 0), (3, 1, 0, 0)], new


@cocotb.test()
async def stability_and_unsupported(dut):
    """A frame is captured only if the mode equals the previous frame's; interlaced, wider
    than 1920 or higher than 1088 is never captured and raises `unsup`; 1920 x 1088 is."""
    src = await init(dut)
    got = await captured(src, 4)
    assert got == [2, 3, 4], got                              # frame 1: no previous mode
    assert src.sofs[0]["disc"] == 1 and src.sofs[1]["disc"] == 0
    k0 = len(src.sofs)
    for _ in range(3):
        await src.frame(12, 3)                                # new mode: first frame skipped
    new = src.sofs[k0:]
    assert len(new) == 2 and new[0]["disc"] == 1 and new[1]["disc"] == 0
    assert (new[0]["mbw"], new[0]["mbh"], new[0]["vpad"]) == (1, 1, 13)
    for (m, ok) in ((mode_word(1920, 1088), True), (mode_word(1921, 1080), False), (mode_word(1920, 1089), False),
                    (mode_word(1280, 720, interlaced=1), False), (mode_word(0, 0), False),
                    (mode_word(1920, 1080), True), (mode_word(1366, 768), True), (mode_word(1680, 1050), True)):
        k0 = len(src.sofs)
        for _ in range(4):
            await src.frame(8, 1, mode=m, lines=1)
        assert (len(src.sofs) > k0) == ok, hex(m)
        assert int(dut.unsup.value) == int(not ok), hex(m)
        if ok:
            w, h = (m >> 13) & 0x1FFF, (m >> 38) & 0xFFF
            s = src.sofs[-1]
            assert (s["mbw"], s["mbh"], s["vpad"]) == ((w + 15) // 16, (h + 15) // 16, -h % 16), s


@cocotb.test()
async def markers_and_pts(dut):
    """Pixels pass unchanged with sof / eol / lastrow in place; hdr_pts is the PTS at the
    first active pixel (not at vsync); DVI tap bit and data are not confused."""
    src = await init(dut)
    rng = np.random.default_rng(6)
    for (w, h) in ((8, 2), (5, 3), (1, 1), (16, 4)):
        for _ in range(2):
            await src.frame(w, h)
        data = rng.integers(0, 1 << 24, (h, w), dtype=np.uint32)
        await src.frame(w, h, data=data)
        s = src.sofs[-1]
        assert s["pts"] == src.first_pts, (s["pts"], src.first_pts)
        want = [(int(data[r, x]), int(r == 0 and x == 0), int(x == w - 1), int(r == h - 1))
                for r in range(h) for x in range(w)]
        assert src.pix == want, (w, h)
        assert src.aborts == 0


@cocotb.test()
async def aborts(dut):
    """Short line, long line, vsync before the last line: one abort marker each, nothing
    more of that frame, and the next captured frame carries the discontinuity flag. A frame
    with lines missing at the end is aborted by the next vsync. disc_set also sets it."""
    src = await init(dut)
    for _ in range(3):
        await src.frame(8, 4)
    cases = (dict(widths={1: 7}), dict(widths={2: 9}), dict(early_vsync_at=(1, 3)), dict(lines=3),
             dict(widths={0: 5}), dict(widths={3: 2}))
    for kw in cases:
        a0, k0 = src.aborts, len(src.sofs)
        await src.frame(8, 4, **kw)
        await src.frame(8, 4)
        await src.frame(8, 4)
        new = src.sofs[k0:]
        assert src.aborts == a0 + 1, (kw, src.aborts - a0)
        assert [s["disc"] for s in new] == [0, 1, 0], (kw, new)
    k0 = len(src.sofs)
    dut.disc_set.value = 1
    await RisingEdge(dut.clk)
    dut.disc_set.value = 0
    await src.frame(8, 4)
    await src.frame(8, 4)
    assert [s["disc"] for s in src.sofs[k0:]] == [1, 0]
