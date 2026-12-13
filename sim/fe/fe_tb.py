"""Shared bench helpers for sim/fe: video source on the tap, encoder-half model, stimulus."""
import random
import sys
from pathlib import Path

import cocotb
import numpy as np
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge, ReadOnly

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "models"))
sys.path.insert(0, str(HERE.parent / "capture"))
import fe_model as M  # noqa: E402
from axi_models import HpSlave  # noqa: E402,F401

VID_PS = 6734          # 148.5 MHz
PS_PS = 10000          # 100 MHz
SYS_PS = 8000          # 125 MHz
IN_BASE = 0x0A10_0000
STRIDE = 0x0040_0000


class Timing:
    """Raster: each line starts with hsync (hs), back porch (hbp), active, front porch
    (hfp); a frame starts with vsync lines (vs), back porch, active, front porch."""

    def __init__(self, w, h, hfp=8, hs=8, hbp=24, vfp=2, vs=2, vbp=3, hpol=1, vpol=1):
        self.w, self.h, self.hfp, self.hs, self.hbp = w, h, hfp, hs, hbp
        self.vfp, self.vs, self.vbp, self.hpol, self.vpol = vfp, vs, vbp, hpol, vpol

    @property
    def h_total(self):
        return self.w + self.hfp + self.hs + self.hbp

    @property
    def v_total(self):
        return self.h + self.vfp + self.vs + self.vbp

    @property
    def clocks(self):
        return self.h_total * self.v_total


T1080 = dict(hfp=88, hs=44, hbp=148)       # CEA-861 1920x1080 horizontal timing (2200 total)


def rand_frame(rng, w, h, kind="random"):
    """(h, w) uint32 tap pixels."""
    if kind == "random":
        return rng.integers(0, 1 << 24, (h, w), dtype=np.uint32)
    if kind == "ramp":                     # smooth, different per channel
        x = np.arange(w, dtype=np.uint32)[None, :]
        y = np.arange(h, dtype=np.uint32)[:, None]
        o = int(rng.integers(0, 256))
        return ((((x * 3 + y + o) & 0xFF) << 16) | (((x + 2 * y + o) & 0xFF) << 8) | ((x * y + o) & 0xFF)).astype(np.uint32)
    raise ValueError(kind)


class Video:
    """Drives vid_tap (and vid_avi). Records the PTS at each frame's first active pixel."""

    def __init__(self, dut, hdmi=1, avi=0):
        self.dut, self.clk = dut, dut.vid_clk
        self.hdmi = hdmi
        self.first_pts = []
        self.sent = 0
        dut.vid_tap.value = 0
        dut.vid_avi.value = avi

    def _tap(self, de, hs, vs, t, pix=0):
        return (de << 27) | ((hs ^ (1 - t.hpol)) << 26) | ((vs ^ (1 - t.vpol)) << 25) | (self.hdmi << 24) | pix

    async def blank(self, t, lines):
        for _ in range(lines):
            self.dut.vid_tap.value = self._tap(0, 1, 0, t)
            await ClockCycles(self.clk, t.hs)
            self.dut.vid_tap.value = self._tap(0, 0, 0, t)
            await ClockCycles(self.clk, t.h_total - t.hs)

    async def frame(self, raw, t, rows=None, line_w=None, cut_at=None):
        """One frame. rows: send only that many active lines (then the front porch);
        line_w: {row: width} overrides; cut_at: (row, x) stop there and return (the caller
        starts the next frame, i.e. vsync comes early)."""
        tap, clk = self.dut.vid_tap, self.clk
        nrows = t.h if rows is None else rows
        for ln in range(t.vs + t.vbp + nrows + t.vfp):
            vs = 1 if ln < t.vs else 0
            tap.value = self._tap(0, 1, vs, t)
            await ClockCycles(clk, t.hs)
            tap.value = self._tap(0, 0, vs, t)
            await ClockCycles(clk, t.hbp)
            r = ln - t.vs - t.vbp
            w = t.w
            if 0 <= r < nrows:
                if line_w and r in line_w:
                    w = line_w[r]
                base = self._tap(1, 0, 0, t)
                row = raw[r % raw.shape[0]]
                for x in range(w):
                    tap.value = base | int(row[x % raw.shape[1]])
                    await RisingEdge(clk)
                    if x == 0 and r == 0:
                        self.first_pts.append(int(self.dut.pts.value))
                    if cut_at == (r, x):
                        tap.value = self._tap(0, 0, 0, t)
                        self.sent += 1
                        return
                tap.value = self._tap(0, 0, 0, t)
                await ClockCycles(clk, t.h_total - t.hs - t.hbp - w)
            else:
                await ClockCycles(clk, t.h_total - t.hs - t.hbp)
        self.sent += 1


class Encoder:
    """Encoder-half model on the hand-off: takes frames (after `take_delay` clocks),
    snapshots the buffer from the DDR model, releases it after `hold` clocks (None: never,
    until release() is called). Checks the protocol: a handed-over buffer is not written
    until it is released."""

    def __init__(self, dut, hp, hold=0, take_delay=0, auto=True, clk=None):
        self.dut, self.hp, self.clk = dut, hp, (clk if clk is not None else dut.ps_clk)
        self.hold, self.take_delay, self.auto = hold, take_delay, auto
        self.frames = []           # dicts: buf, pts, mbw, mbh, flags, data
        self.drops = 0
        self.owned = {}            # buf -> size in bytes
        self.rel_q = []
        dut.frm_ready.value = 0
        dut.rel_valid.value = 0
        dut.rel_buf.value = 0
        cocotb.start_soon(self._run())
        cocotb.start_soon(self._watch())

    def snapshot(self, buf, size):
        base = IN_BASE + buf * STRIDE
        mem = self.hp.mem
        return bytes(mem.get(base + k, 0) for k in range(size))

    def release(self, buf):
        self.rel_q.append(buf)

    async def _run(self):
        dut = self.dut
        wait = 0
        cyc = 0
        timed = []
        while True:
            await RisingEdge(self.clk)
            cyc += 1
            dut.rel_valid.value = 0
            for item in list(timed):
                if item[0] <= cyc:
                    timed.remove(item)
                    self.rel_q.append(item[1])
            if self.rel_q:
                b = self.rel_q.pop(0)
                dut.rel_valid.value = 1
                dut.rel_buf.value = b
                self.owned.pop(b, None)
            if int(dut.drop_pulse.value):
                self.drops += 1
            if int(dut.frm_valid.value) and int(dut.frm_ready.value):
                f = dict(buf=int(dut.frm_buf.value), pts=int(dut.frm_pts.value), mbw=int(dut.frm_mbw.value),
                         mbh=int(dut.frm_mbh.value), flags=int(dut.frm_flags.value))
                size = f["mbw"] * f["mbh"] * 384
                assert f["buf"] < 3 and f["buf"] not in self.owned, f"buffer {f['buf']} handed over twice"
                f["data"] = self.snapshot(f["buf"], size)
                self.owned[f["buf"]] = size
                self.frames.append(f)
                if self.hold is not None:
                    timed.append((cyc + self.hold, f["buf"]))
                dut.frm_ready.value = 0
                wait = 0
            elif int(dut.frm_valid.value) and self.auto:
                wait += 1
                if wait > self.take_delay:
                    dut.frm_ready.value = 1
            else:
                dut.frm_ready.value = 0

    async def _watch(self):
        """No write may land in a buffer the encoder owns."""
        n = 0
        while True:
            await RisingEdge(self.clk)
            w = self.hp.writes
            while n < len(w):
                addr = w[n][0]
                b = (addr - IN_BASE) // STRIDE
                assert 0 <= b < 3, f"write outside the buffers: {addr:#x}"
                assert b not in self.owned, f"write {addr:#x} into buffer {b} owned by the encoder"
                n += 1


async def start(dut, cfg=1, enable=1, hp_kw=None, seed=1):
    """Clocks, reset, AXI slave. Returns (hp, rng)."""
    cocotb.start_soon(Clock(dut.vid_clk, VID_PS, "ps").start())
    cocotb.start_soon(Clock(dut.ps_clk, PS_PS, "ps").start())
    cocotb.start_soon(Clock(dut.sys_clk, SYS_PS, "ps").start())
    dut.vid_rst.value = 1
    dut.vid_tap.value = 0
    dut.vid_avi.value = 0
    dut.fe_enable.value = 0
    dut.fe_cfg.value = cfg
    dut.in_base.value = IN_BASE
    dut.frm_ready.value = 0
    dut.rel_valid.value = 0
    dut.rel_buf.value = 0
    hp = HpSlave(dut, dut.ps_clk, rng=random.Random(seed), **(hp_kw or {}))

    await ClockCycles(dut.vid_clk, 8)
    dut.vid_rst.value = 0
    await ClockCycles(dut.ps_clk, 60)
    dut.fe_enable.value = enable
    return hp, np.random.default_rng(seed)


async def settle(dut, hp, n=400):
    """Wait until the writer is idle (all bursts answered)."""
    for _ in range(100000):
        await ClockCycles(dut.ps_clk, n)
        if hp.idle() and not int(dut.hp_awvalid.value) and not int(dut.hp_wvalid.value):
            return
    raise AssertionError("AXI never idle")


def expect(frames, fmt_sel, is422):
    return [M.frame_bytes(f, fmt_sel, is422) for f in frames]


def match(enc_frames, expected):
    """Index in `expected` of each handed-over frame (content must match exactly)."""
    out = []
    for f in enc_frames:
        hits = [i for i, e in enumerate(expected) if e == f["data"]]
        if not hits:
            # report the first difference against the closest candidate of the same size
            for i, e in enumerate(expected):
                if len(e) == len(f["data"]):
                    d = [k for k in range(len(e)) if e[k] != f["data"][k]]
                    raise AssertionError(f"frame in buffer {f['buf']} matches no source frame; vs frame {i}: "
                                         f"{len(d)} bytes differ, first at {d[0]} (MB {d[0] // 384}, "
                                         f"offset {d[0] % 384}): got {f['data'][d[0]]:#x}, want {e[d[0]]:#x}")
            raise AssertionError("frame of unexpected size")
        out.append(hits[0])
    return out


# ---------------------------------------------------------------- FIFO entry level
K_DATA, K_HDR, K_EOF, K_ABORT = 0, 1, 2, 3


def entry(kind, data=0, lastrow=0):
    return (kind << 65) | (lastrow << 64) | data


def hdr_word(pts, mbw, mbh, vpad, disc=0, ycc=0, lim=0):
    return pts | (mbw << 33) | (mbh << 41) | (vpad << 49) | (disc << 53) | (ycc << 54) | (lim << 55)


def ds_rows(ycc):
    """(h, w, 3) YCbCr 4:4:4 -> what fe_ds emits: column-padded luma rows (h of them) and
    the chroma rows (ceil(h / 2)); from the model's pad16 + ds420."""
    h = ycc.shape[0]
    y, cb, cr = M.ds420(M.pad16(ycc))
    return y[:h], cb[:(h + 1) // 2], cr[:(h + 1) // 2]


def fifo_entries(ycc, pts=0, disc=0, ycc_flag=0, lim=0):
    """The luma and chroma FIFO contents fe_pack produces for one frame."""
    h, w, _ = ycc.shape
    y, cb, cr = ds_rows(ycc)
    hdr = entry(K_HDR, hdr_word(pts, (w + 15) // 16, (h + 15) // 16, -h % 16, disc, ycc_flag, lim))
    lu, ch = [hdr], [hdr]
    for r in range(h):
        row = y[r].tobytes()
        lu += [entry(K_DATA, int.from_bytes(row[k:k + 8], "little"), int(r == h - 1)) for k in range(0, len(row), 8)]
    for r in range(cb.shape[0]):
        b, c = cb[r].tobytes(), cr[r].tobytes()
        last = int(r == cb.shape[0] - 1)
        for k in range(0, len(b), 8):
            ch.append(entry(K_DATA, int.from_bytes(b[k:k + 8], "little"), last))
            ch.append(entry(K_DATA, int.from_bytes(c[k:k + 8], "little"), last))
    lu.append(entry(K_EOF))
    ch.append(entry(K_EOF))
    return lu, ch


def ycc_bytes(ycc):
    """Expected buffer contents for a YCbCr 4:4:4 picture (padding, 4:2:0, tiling)."""
    return M.tile(*M.to420(ycc))
