"""fe_inwr alone: FIFO entries in, DDR model and hand-off out. Tiled addresses and row
padding against the model, buffers / drop / release, the hand-off queue, every way a frame
can fail (abort, framing errors, AXI error, disable, video reset), throughput."""
import random

import cocotb
import numpy as np
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge

from fe_tb import (IN_BASE, STRIDE, K_ABORT, K_DATA, K_EOF, K_HDR, Encoder, HpSlave, entry, fifo_entries,
                   hdr_word, ycc_bytes)


class Feed:
    """The read sides of the two FIFOs: entries become visible `lag` clocks apart at most
    (rate), heads fall through."""

    def __init__(self, dut, rng, p_valid=1.0):
        self.dut, self.rng, self.p = dut, rng, p_valid
        self.q = {"l": [], "c": []}
        self.popped = {"l": 0, "c": 0}
        dut.l_valid.value = 0
        dut.c_valid.value = 0
        dut.l_more.value = 0
        cocotb.start_soon(self._run())

    def push(self, lu, ch):
        self.q["l"] += lu
        self.q["c"] += ch

    def clear(self):
        self.q = {"l": [], "c": []}
        self.head = {"l": None, "c": None}

    head = {"l": None, "c": None}

    async def _run(self):
        dut = self.dut
        self.head = {"l": None, "c": None}
        while True:
            await RisingEdge(dut.clk)
            for n in ("l", "c"):
                if self.head[n] is not None and int(getattr(dut, n + "_pop").value):
                    self.head[n] = None
                    self.popped[n] += 1
                if self.head[n] is None and self.q[n] and self.rng.random() < self.p:
                    self.head[n] = self.q[n].pop(0)
                getattr(dut, n + "_valid").value = int(self.head[n] is not None)
                if self.head[n] is not None:
                    getattr(dut, n + "_dout").value = self.head[n]
            dut.l_more.value = int(bool(self.q["l"]))

    async def drained(self):
        for _ in range(200000):
            await RisingEdge(self.dut.clk)
            if not self.q["l"] and not self.q["c"] and self.head["l"] is None and self.head["c"] is None:
                return
        raise AssertionError("FIFO entries not consumed")


async def init(dut, hp_kw=None, enc_kw=None, p_valid=1.0, seed=1):
    cocotb.start_soon(Clock(dut.clk, 10000, "ps").start())
    dut.en.value = 0
    dut.vflush.value = 0
    dut.in_base.value = IN_BASE
    hp = HpSlave(dut, dut.clk, rng=random.Random(seed), **(hp_kw or {}))
    feed = Feed(dut, random.Random(seed + 1), p_valid)
    enc = Encoder(dut, hp, clk=dut.clk, **(enc_kw or {}))
    await ClockCycles(dut.clk, 5)
    dut.en.value = 1
    await ClockCycles(dut.clk, 2)
    return hp, feed, enc, np.random.default_rng(seed)


async def idle(dut, hp, feed):
    await feed.drained()
    for _ in range(100000):
        await ClockCycles(dut.clk, 20)
        if hp.idle() and not int(dut.hp_awvalid.value) and not int(dut.hp_wvalid.value):
            await ClockCycles(dut.clk, 10)
            return
    raise AssertionError("AXI never idle")


def pic(rng, w, h):
    return rng.integers(0, 256, (h, w, 3), dtype=np.uint8)


async def good_frame(dut, hp, feed, enc, rng, w=32, h=20, flags=None, pts=77):
    """One frame through; checks it is handed over with the right bytes."""
    n = len(enc.frames)
    ycc = pic(rng, w, h)
    feed.push(*fifo_entries(ycc, pts=pts))
    await idle(dut, hp, feed)
    assert len(enc.frames) == n + 1, "frame not handed over"
    f = enc.frames[-1]
    assert f["data"] == ycc_bytes(ycc), "buffer contents"
    assert (f["mbw"], f["mbh"], f["pts"]) == ((w + 15) // 16, (h + 15) // 16, pts)
    if flags is not None:
        assert f["flags"] == flags, f["flags"]
    return f


@cocotb.test()
async def sizes(dut):
    """Tiled layout and row padding for several sizes (vpad 0, even, odd, 15; one MB; 120
    MBs wide), AXI stalls and B latency; header fields pass through; only whole 16-byte
    aligned bursts of 1 or 2 beats."""
    hp, feed, enc, rng = await init(dut, hp_kw=dict(aw_stall=0.3, w_stall=0.3, b_delay=(0, 12)), p_valid=0.7)
    pts = 0x1_2345_6789
    for (w, h) in ((16, 16), (64, 48), (48, 20), (32, 17), (16, 1), (80, 33), (1920, 4), (1920, 30)):
        ycc = pic(rng, w, h)
        n = len(enc.frames)
        flag = dict(disc=int(rng.integers(2)), ycc_flag=int(rng.integers(2)), lim=int(rng.integers(2)))
        feed.push(*fifo_entries(ycc, pts=pts, **flag))
        await idle(dut, hp, feed)
        assert len(enc.frames) == n + 1, (w, h)
        f = enc.frames[-1]
        want = ycc_bytes(ycc)
        assert len(f["data"]) == len(want)
        if f["data"] != want:
            d = [k for k in range(len(want)) if want[k] != f["data"][k]]
            raise AssertionError(f"{w}x{h}: {len(d)} bytes differ, first at MB {d[0] // 384} offset {d[0] % 384}")
        assert (f["mbw"], f["mbh"], f["pts"]) == ((w + 15) // 16, (h + 15) // 16, pts)
        assert f["flags"] == (flag["disc"] | (n == 0)) | (flag["ycc_flag"] << 1) | (flag["lim"] << 2), f["flags"]
        pts = (pts + 3000) & ((1 << 33) - 1)
    for addr, beats in hp.bursts:
        assert beats in (1, 2) and addr % (8 * beats) == 0
    assert int(dut.err_axi.value) == 0 and int(dut.err_frame.value) == 0 and enc.drops == 0


@cocotb.test()
async def buffers_and_drop(dut):
    """Three buffers: with the encoder holding all three the next frame is dropped whole
    (drop_pulse, nothing written); after a release the next frame goes into the released
    buffer and carries frm_flags[0]. A release of a buffer the encoder does not hold is
    ignored."""
    hp, feed, enc, rng = await init(dut, enc_kw=dict(hold=None))
    for k in range(3):
        f = await good_frame(dut, hp, feed, enc, rng, flags=int(k == 0))
        assert f["buf"] == k
    nb = hp.nburst
    feed.push(*fifo_entries(pic(rng, 32, 20)))
    await idle(dut, hp, feed)
    assert enc.drops == 1 and len(enc.frames) == 3 and hp.nburst == nb
    feed.push(*fifo_entries(pic(rng, 32, 20)))
    await idle(dut, hp, feed)
    assert enc.drops == 2 and hp.nburst == nb
    enc.release(1)
    await ClockCycles(dut.clk, 4)
    f = await good_frame(dut, hp, feed, enc, rng, flags=1)
    assert f["buf"] == 1
    enc.release(1)
    enc.release(0)
    await ClockCycles(dut.clk, 6)
    f = await good_frame(dut, hp, feed, enc, rng, flags=0)
    assert f["buf"] == 0
    # buffer 1 was released above before it was handed over again? no: it is owned by the
    # encoder again, so that release was valid; buffer 2 is still held
    f = await good_frame(dut, hp, feed, enc, rng, flags=0)
    assert f["buf"] == 1
    dut.rel_valid.value = 0
    enc.release(3)                                    # not a buffer
    await ClockCycles(dut.clk, 4)
    feed.push(*fifo_entries(pic(rng, 32, 20)))
    await idle(dut, hp, feed)
    assert enc.drops == 3


@cocotb.test()
async def handoff_queue(dut):
    """The encoder takes nothing for a while: three complete frames wait and are then
    handed over in capture order, each with its own header."""
    hp, feed, enc, rng = await init(dut, enc_kw=dict(auto=False, hold=None))
    pics = [pic(rng, 32, 20) for _ in range(4)]
    for k, p in enumerate(pics):
        feed.push(*fifo_entries(p, pts=1000 + k))
    await idle(dut, hp, feed)
    assert enc.drops == 1 and not enc.frames
    enc.auto = True
    await ClockCycles(dut.clk, 20)
    assert [f["pts"] for f in enc.frames] == [1000, 1001, 1002]
    assert [f["buf"] for f in enc.frames] == [0, 1, 2]
    for f, p in zip(enc.frames, pics):
        assert f["data"] == ycc_bytes(p)


@cocotb.test()
async def aborted_frames(dut):
    """Abort terminator in the luma FIFO, the chroma FIFO or both: the frame is not handed
    over, no error flag, its buffer is free again (five in a row do not use up the
    buffers), and the next frame carries frm_flags[0]."""
    hp, feed, enc, rng = await init(dut, enc_kw=dict(hold=None))
    await good_frame(dut, hp, feed, enc, rng, flags=1)
    for k in range(5):
        lu, ch = fifo_entries(pic(rng, 32, 20))
        cut = 1 + int(rng.integers(len(lu) - 2))
        if k % 3 != 1:
            lu = lu[:cut] + [entry(K_ABORT)]
        if k % 3 != 0:
            ch = ch[:max(1, cut // 2)] + [entry(K_ABORT)]
        feed.push(lu, ch)
        await idle(dut, hp, feed)
        assert len(enc.frames) == 1
    assert int(dut.err_frame.value) == 0 and enc.drops == 0
    f = await good_frame(dut, hp, feed, enc, rng, flags=1)
    assert f["buf"] == 1
    f = await good_frame(dut, hp, feed, enc, rng, flags=0)
    assert f["buf"] == 2 and enc.drops == 0


@cocotb.test()
async def framing_errors(dut):
    """Streams that fe_pack never produces: a row missing, a row too many, the last-row flag
    on the wrong row, half a luma pair, a header inside a frame. Each
    sets err_frame, the broken frame is not handed over, and frames pass afterwards."""
    hp, feed, enc, rng = await init(dut)
    n_ok = 0

    def missing_row(lu, ch):
        return lu[:-5] + lu[-1:], ch

    def extra_row(lu, ch):
        return lu[:-1] + lu[-5:-1] + lu[-1:], ch

    def early_last(lu, ch):
        k = 1 + 4 * 3
        return lu[:k] + [e | (1 << 64) for e in lu[k:k + 4]] + lu[k + 4:], ch

    def half_pair(lu, ch):
        return lu[:-2] + lu[-1:], ch

    def chroma_short(lu, ch):
        return lu, ch[:-3] + ch[-1:]

    def chroma_early_last(lu, ch):
        return lu, ch[:1] + [e | (1 << 64) for e in ch[1:5]] + ch[5:]

    for fn in (missing_row, extra_row, early_last, half_pair, chroma_short, chroma_early_last):
        lu, ch = fn(*fifo_entries(pic(rng, 32, 20)))
        n = len(enc.frames)
        feed.push(lu, ch)
        await idle(dut, hp, feed)
        assert int(dut.err_frame.value) == 1, fn.__name__
        assert len(enc.frames) == n, fn.__name__
        dut.en.value = 0
        await ClockCycles(dut.clk, 3)
        assert int(dut.err_frame.value) == 0
        dut.en.value = 1
        enc.owned.clear()
        await ClockCycles(dut.clk, 3)
        await good_frame(dut, hp, feed, enc, rng, flags=1)
    # a header inside a frame (a lost terminator): the cut frame is given up with err_frame,
    # the frame that the header starts is written and handed over
    lu, ch = fifo_entries(pic(rng, 32, 20))
    p2 = pic(rng, 32, 20)
    lu2, ch2 = fifo_entries(p2)
    n = len(enc.frames)
    feed.push(lu[:9] + lu2, ch[:5] + ch2)
    await idle(dut, hp, feed)
    assert int(dut.err_frame.value) == 1 and len(enc.frames) == n + 1
    assert enc.frames[-1]["data"] == ycc_bytes(p2) and enc.frames[-1]["flags"] == 1


@cocotb.test()
async def fifo_desync(dut):
    """The two FIFOs out of step (one lost a whole frame; fe_pack never does that): the
    header tags differ, err_frame is set, nothing is written for the stream that is ahead
    until the other has dropped its stale frame, then the frame both hold is written and
    handed over (frm_flags[0]) with the right bytes. Both directions."""
    hp, feed, enc, rng = await init(dut)
    await good_frame(dut, hp, feed, enc, rng, flags=1)
    for lost in ("l", "c"):
        p1, p2 = pic(rng, 32, 20), pic(rng, 48, 20)
        lu1, ch1 = fifo_entries(p1, pts=1)
        lu2, ch2 = fifo_entries(p2, pts=2)
        lu2[0] |= 1 << 56                                     # tags: frame 1 -> 0, frame 2 -> 1
        ch2[0] |= 1 << 56
        if lost == "l":
            feed.push(lu2, ch1 + ch2)
        else:
            feed.push(lu1 + lu2, ch2)
        n = len(enc.frames)
        await idle(dut, hp, feed)
        assert int(dut.err_frame.value) == 1, lost
        assert len(enc.frames) == n + 1, lost
        f = enc.frames[-1]
        assert f["data"] == ycc_bytes(p2) and f["pts"] == 2 and f["flags"] == 1, lost
        assert enc.drops == 0
        dut.en.value = 0
        await ClockCycles(dut.clk, 3)
        dut.en.value = 1
        enc.owned.clear()
        await ClockCycles(dut.clk, 3)
        await good_frame(dut, hp, feed, enc, rng, flags=1)
        assert int(dut.err_frame.value) == 0


@cocotb.test()
async def axi_error(dut):
    """SLVERR / DECERR on a burst (first, middle, the very last with late B responses): the
    frame is not handed over, err_axi is set and stays until disable, the buffer is free
    again, later frames pass with frm_flags[0] on the first."""
    hp, feed, enc, rng = await init(dut, hp_kw=dict(b_delay=(20, 40)), enc_kw=dict(hold=None))
    f = await good_frame(dut, hp, feed, enc, rng, flags=1)
    per_frame = hp.nburst
    for k, (which, resp) in enumerate(((0, 2), (per_frame // 2, 3), (per_frame - 1, 2))):
        hp.err_bursts[hp.nburst + which] = resp
        n = len(enc.frames)
        feed.push(*fifo_entries(pic(rng, 32, 20)))
        await idle(dut, hp, feed)
        assert len(enc.frames) == n, f"frame with a failed burst ({which}) handed over"
        assert int(dut.err_axi.value) == 1
        f = await good_frame(dut, hp, feed, enc, rng, flags=1)
        assert int(dut.err_axi.value) == 1
        enc.release(f["buf"])
        await ClockCycles(dut.clk, 4)
    assert enc.drops == 0
    dut.en.value = 0
    await ClockCycles(dut.clk, 2)
    assert int(dut.err_axi.value) == 0


@cocotb.test()
async def disable_and_video_reset(dut):
    """en = 0 in the middle of a frame: no new burst after it, nothing handed over, waiting
    frames are discarded, all buffers free afterwards (three frames in a row are accepted),
    entries arriving while disabled are consumed. vflush in the middle of a frame: the frame
    is given up, the next one is handed over with frm_flags[0]."""
    hp, feed, enc, rng = await init(dut, hp_kw=dict(b_delay=(2, 6)), enc_kw=dict(auto=False, hold=None))
    feed.push(*fifo_entries(pic(rng, 32, 20)))             # completes, waits in the queue
    await idle(dut, hp, feed)
    assert int(dut.frm_valid.value) == 1
    feed.push(*fifo_entries(pic(rng, 64, 40)))
    while feed.popped["l"] < 150:
        await RisingEdge(dut.clk)
    dut.en.value = 0
    await ClockCycles(dut.clk, 3)
    nb = hp.nburst
    assert int(dut.frm_valid.value) == 0
    feed.push(*fifo_entries(pic(rng, 32, 20)))             # consumed while disabled
    await idle(dut, hp, feed)
    assert hp.nburst == nb, "bursts issued while disabled"
    assert not enc.frames and enc.drops == 0
    dut.en.value = 1
    enc.auto = True
    await ClockCycles(dut.clk, 3)
    for k in range(3):
        f = await good_frame(dut, hp, feed, enc, rng, flags=int(k == 0))
        assert f["buf"] == k
    for b in range(3):
        enc.release(b)
    await ClockCycles(dut.clk, 8)
    # video reset mid-frame
    feed.push(*fifo_entries(pic(rng, 64, 40)))
    p0 = feed.popped["l"]
    while feed.popped["l"] < p0 + 150:
        await RisingEdge(dut.clk)
    feed.clear()
    dut.l_valid.value = 0
    dut.c_valid.value = 0
    dut.l_more.value = 0
    dut.vflush.value = 1
    await ClockCycles(dut.clk, 5)
    dut.vflush.value = 0
    await idle(dut, hp, feed)
    assert len(enc.frames) == 3
    f = await good_frame(dut, hp, feed, enc, rng, flags=1)
    assert enc.drops == 0 and int(dut.err_frame.value) == 0


@cocotb.test()
async def throughput(dut):
    """Entries always available, DDR always ready: clocks per macroblock line segment. A
    1080p60 source delivers 16 pixels (one 2-beat luma burst, plus two 1-beat chroma bursts
    on every second line) per 10.77 FCLK0 clocks; the writer must be clearly faster."""
    hp, feed, enc, rng = await init(dut)
    ycc = pic(rng, 1920, 32)
    lu, ch = fifo_entries(ycc)
    feed.push(lu, ch)
    c0 = hp.cycle
    await feed.drained()
    cyc = hp.cycle - c0
    await idle(dut, hp, feed)
    assert enc.frames[-1]["data"] == ycc_bytes(ycc)
    segs = 120 * 32                      # 16-pixel luma segments
    per = cyc / segs
    dut._log.info(f"throughput: {cyc} clocks for {segs} luma + {segs} chroma bursts: {per:.2f} clocks per "
                  f"16 pixels of picture (source: 10.77 at 148.5 MHz)")
    assert per < 6.0, per
