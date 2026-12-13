"""fe_pack: entries of both FIFOs for whole frames, and the framing guarantees under full
FIFOs and aborts (same frame sequence in both FIFOs, always a terminator)."""
import cocotb
import numpy as np
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge

from fe_tb import K_ABORT, K_DATA, K_EOF, K_HDR, ds_rows, fifo_entries, hdr_word

HDR = hdr_word(0x123456789, 3, 2, 5, 1, 0, 1)


def xint(v):
    """Unknown bits (don't-care data of headers and terminators) read as 0."""
    return int(str(v).lower().replace("x", "0").replace("z", "0"), 2)


def norm(e, luma=False):
    """Terminators and the luma header carry no data (the bits are whatever was there)."""
    k = e >> 65
    if k == K_HDR and not luma:
        return e & ~((1 << 64) | (3 << 56))    # (the last-row bit of a header means nothing; tag)
    return e if k == K_DATA else k << 65


class Bench:
    def __init__(self, dut):
        self.dut = dut
        self.lu, self.ch = [], []
        self.ovf = 0
        self.l_full = lambda cyc: 0
        self.c_full = lambda cyc: 0
        self.cyc = 0
        self.tags = {"l": [], "c": []}  # header tags (bits 57:56), checked in step and counting
        self.block = None          # (fifo, entries, clocks): full for `clocks` once it holds `entries`
        self.block_until = 0
        cocotb.start_soon(self._run())

    async def _run(self):
        dut = self.dut
        while True:
            await RisingEdge(dut.clk)
            self.cyc += 1
            for n, log in (("l", self.lu), ("c", self.ch)):
                if int(getattr(dut, n + "_push").value):
                    assert not int(getattr(dut, n + "_full").value), f"push into a full {n} FIFO"
                    e = xint(getattr(dut, n + "_din").value)
                    if e >> 65 == K_HDR:
                        self.tags[n].append((e >> 56) & 3)
                    log.append(norm(e, luma=n == "l"))
            lt, ct = self.tags["l"], self.tags["c"]
            k = min(len(lt), len(ct)) - 1
            if k >= 0:
                assert lt[k] == ct[k], f"header tags differ: luma {lt}, chroma {ct}"
                assert k == 0 or lt[k] == (lt[k - 1] + 1) % 4, f"header tags do not count: {lt}"
            self.ovf += int(dut.ovf.value)
            lf, cf = self.l_full(self.cyc), self.c_full(self.cyc)
            if self.block:
                which, n, dur = self.block
                if len(self.lu if which == "l" else self.ch) == n:
                    self.block_until, self.block_which, self.block = self.cyc + dur, which, None
            if self.cyc < self.block_until:
                lf |= self.block_which == "l"
                cf |= self.block_which == "c"
            dut.l_full.value = int(lf)
            dut.c_full.value = int(cf)

    async def frame(self, ycc, abort_at=None, hblank=6):
        """Plays fe_ds's output streams for one frame (chroma two clocks behind the luma)."""
        dut = self.dut
        y, cb, cr = ds_rows(ycc)
        h, pw = y.shape
        odd_h = h & 1
        pend = {}                                  # clock offset -> chroma sample
        t = 0

        async def tick():
            nonlocal t
            c = pend.pop(t, None)
            dut.c_v.value = int(c is not None)
            if c is not None:
                dut.c_cb.value, dut.c_cr.value, dut.c_eol.value, dut.c_lastrow.value = c
            await RisingEdge(dut.clk)
            t += 1
        for r in range(h):
            emits = (r & 1) or (r == h - 1)
            for x in range(pw):
                dut.y_v.value = 1
                dut.y.value = int(y[r, x])
                dut.y_sof.value = int(r == 0 and x == 0)
                dut.y_eol.value = int(x == pw - 1)
                dut.y_lastrow.value = int(r == h - 1)
                if emits and (x & 1):
                    pend[t + 2] = (int(cb[r >> 1, x >> 1]), int(cr[r >> 1, x >> 1]), int(x == pw - 1),
                                   int(r >> 1 == cb.shape[0] - 1))
                if abort_at == (r, x):
                    dut.i_abort.value = 1
                await tick()
                dut.i_abort.value = 0
                if abort_at == (r, x):
                    dut.y_v.value = 0
                    dut.c_v.value = 0
                    await ClockCycles(dut.clk, 4)
                    return
            dut.y_v.value = 0
            dut.y_sof.value = 0
            for _ in range(hblank):
                await tick()
        for _ in range(8):
            await tick()


def split(log):
    """Entry log -> list of frames [(kinds...)], checking header / data* / terminator."""
    frames, cur = [], None
    for e in log:
        k = e >> 65
        if k == K_HDR:
            assert cur is None, "header inside a frame"
            cur = [e]
        else:
            assert cur is not None, "entry outside a frame"
            cur.append(e)
            if k in (K_EOF, K_ABORT):
                frames.append(cur)
                cur = None
    assert cur is None, "frame without terminator"
    return frames


async def init(dut):
    cocotb.start_soon(Clock(dut.clk, 6734, "ps").start())
    for s in ("y_v", "y", "y_sof", "y_eol", "y_lastrow", "c_v", "c_cb", "c_cr", "c_eol", "c_lastrow", "i_abort",
              "l_full", "c_full"):
        getattr(dut, s).value = 0
    dut.hdr.value = HDR
    dut.rst.value = 1
    await ClockCycles(dut.clk, 4)
    dut.rst.value = 0
    await ClockCycles(dut.clk, 2)
    return Bench(dut)


def want(ycc):
    lu, ch = fifo_entries(ycc)
    return [K_HDR << 65] + lu[1:], [(K_HDR << 65) | HDR] + ch[1:]


@cocotb.test()
async def frames(dut):
    """Whole frames: header, data beats (first sample in bits 7:0, last-row flag), end of
    frame, in both FIFOs; odd heights; frames back to back."""
    b = await init(dut)
    rng = np.random.default_rng(1)
    wl, wc = [], []
    for (w, h) in ((16, 2), (32, 4), (48, 5), (16, 1), (64, 6)):
        ycc = rng.integers(0, 256, (h, w, 3), dtype=np.uint8)
        await b.frame(ycc)
        a, c = want(ycc)
        wl += a
        wc += c
    assert b.lu == wl, "luma entries"
    d = next((i for i, (x, y) in enumerate(zip(b.ch, wc)) if x != y), None)
    assert b.ch == wc, f"chroma entries: {len(b.ch)} vs {len(wc)}, first difference at {d}: " \
        f"{b.ch[d]:#x} vs {wc[d]:#x}" if d is not None else "chroma entries: length"
    assert b.ovf == 0


@cocotb.test()
async def full_at_header(dut):
    """Either FIFO full when the frame starts: no header in either FIFO, nothing of the
    frame, one ovf pulse; the next frame is complete."""
    b = await init(dut)
    rng = np.random.default_rng(2)
    ycc = rng.integers(0, 256, (4, 32, 3), dtype=np.uint8)
    for which in ("l", "c"):
        n0 = (len(b.lu), len(b.ch), b.ovf)
        setattr(b, which + "_full", lambda cyc, c0=b.cyc: int(cyc < c0 + 8))
        await ClockCycles(dut.clk, 2)
        await b.frame(ycc)
        assert (len(b.lu), len(b.ch)) == n0[:2] and b.ovf == n0[2] + 1, which
        await b.frame(ycc)
        a, c = want(ycc)
        assert b.lu[n0[0]:] == a and b.ch[n0[1]:] == c


@cocotb.test()
async def full_in_data(dut):
    """A data entry finds its FIFO full: the frame gets abort terminators in both FIFOs
    (as soon as there is room), one ovf pulse, no further data; then a clean frame."""
    b = await init(dut)
    rng = np.random.default_rng(3)
    ycc = rng.integers(0, 256, (6, 32, 3), dtype=np.uint8)
    for which in ("l", "c"):
        o0 = b.ovf
        setattr(b, which + "_full", lambda cyc, c0=b.cyc: int(c0 + 60 <= cyc < c0 + 150))
        await b.frame(ycc)
        await ClockCycles(dut.clk, 40)
        await b.frame(ycc)
        fl, fc = split(b.lu), split(b.ch)
        assert len(fl) == len(fc)
        assert fl[-2][-1] >> 65 == K_ABORT and fc[-2][-1] >> 65 == K_ABORT, which
        a, c = want(ycc)
        assert fl[-2][:-1] == a[:len(fl[-2]) - 1] and fc[-2][:-1] == c[:len(fc[-2]) - 1]   # a clean prefix
        assert len(fl[-2]) < len(a) and fl[-1] == a and fc[-1] == c
        assert b.ovf == o0 + 1, b.ovf - o0


@cocotb.test()
async def terminator_waits(dut):
    """FIFO full only when the end-of-frame entry is due: it is pushed later, not lost, and
    no overflow is reported. A frame starting while it still waits is not opened (ovf)."""
    b = await init(dut)
    rng = np.random.default_rng(4)
    ycc = rng.integers(0, 256, (2, 16, 3), dtype=np.uint8)
    a, c = want(ycc)
    b.block = ("l", len(a) - 1, 40)                             # full once the last data entry is in
    await b.frame(ycc)
    assert b.lu == a[:-1] and b.ch == c and b.ovf == 0
    await ClockCycles(dut.clk, 40)
    assert b.lu == a and b.ovf == 0
    b.block = ("c", 2 * len(c) - 1, 90)
    await b.frame(ycc)
    await b.frame(ycc)                                          # chroma terminator still waiting
    assert b.ovf == 1
    await ClockCycles(dut.clk, 60)
    assert b.lu == a + a and b.ch == c + c
    await b.frame(ycc)
    assert b.lu == a * 3 and b.ch == c * 3


@cocotb.test()
async def abort_and_restart(dut):
    """i_abort at various points: abort terminators in both FIFOs (none if the abort hits
    the header clock), no ovf. A frame start in the middle of a frame cuts the first and is
    itself not opened. Both FIFOs always carry the same frames."""
    b = await init(dut)
    rng = np.random.default_rng(5)
    ycc = rng.integers(0, 256, (4, 32, 3), dtype=np.uint8)
    for at in ((0, 0), (0, 1), (0, 7), (0, 8), (1, 31), (2, 5), (3, 30), (3, 31)):
        n = (len(split(b.lu)), len(split(b.ch)))
        await b.frame(ycc, abort_at=at)
        await b.frame(ycc)
        fl, fc = split(b.lu), split(b.ch)
        assert len(fl) == len(fc), at
        a, c = want(ycc)
        assert fl[-1] == a and fc[-1] == c, at
        if len(fl) == n[0] + 2:
            assert fl[-2][-1] >> 65 == K_ABORT and fc[-2][-1] >> 65 == K_ABORT, at
        else:
            assert at == (0, 0) and len(fl) == n[0] + 1, at
    assert b.ovf == 0
    # restart: the first rows of a frame, then a new frame without a terminator
    part = ycc[:2]
    y, _, _ = ds_rows(part)
    for r in range(2):
        for x in range(32):
            dut.y_v.value = 1
            dut.y.value = int(y[r, x])
            dut.y_sof.value = int(r == 0 and x == 0)
            dut.y_eol.value = int(x == 31)
            dut.y_lastrow.value = 0
            await RisingEdge(dut.clk)
        dut.y_v.value = 0
        await ClockCycles(dut.clk, 4)
    k = len(split(b.lu + [K_ABORT << 65]))        # frames so far, the open one included
    await b.frame(ycc)          # cuts the open frame, is not opened itself
    await b.frame(ycc)
    fl, fc = split(b.lu), split(b.ch)
    assert len(fl) == len(fc) == k + 1 and fl[-2][-1] >> 65 == K_ABORT and fc[-2][-1] >> 65 == K_ABORT
    a, c = want(ycc)
    assert fl[-1] == a and fc[-1] == c and b.ovf == 1
