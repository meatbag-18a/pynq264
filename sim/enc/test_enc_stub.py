"""Bench `enc_stub`: rtl/enc/enc_top.v around the behavioural core stand-in (tb/core_stub.v),
with the PS on GP0 (the pump's sequences, docs/encoder-interface.md "Control sequences"), a
video-half model on the docs/frontend-interface.md boundary, and DDR behind the four AXI
channel sets. FCLK0 10 ns, core clock 13.954 ns (unrelated phases).

A Python model of the sequencer (IDR decision, frame_num, idr_pic_id, QP, ping-pong) and of
the stand-in core predicts every index entry, the NAL bytes in the ring and the
reconstruction buffer contents.

t1_regs          MAGIC / VERSION / reset values, read-back of every RW register, RO registers
                 unchanged by writes, 256-byte aliasing, burst -> SLVERR, SIZE and PTS_LO/HI,
                 the outputs to the video half (fe_cfg, in_base, cache / prot), empty index.
t2_frames        Start sequence, 14 frames, IDR every 5: entries, NAL bytes, recon in DDR
                 (ping-pong), WR_PTR / FRAMES / FILL / STATUS / IRQ, one release per frame.
t3_idr_qp        FORCE_IDR (reads back until an IDR starts), frm_flags[0], NEXT written while
                 a frame runs applies to the next one, interval 1, interval 0 with frame_num
                 wrapping at 16, max_mb_cycles saturation, PTS bit 32.
t4_watchdog      a hung frame is dropped by the core's watchdog: error entry (bytes so far),
                 ABORTS, buffer released, the next frame an IDR with the next idr_pic_id.
t5_backpressure  random AXI stalls and latency on every channel, slow PS: index full (32
                 entries) stalls the encoder, input frames are dropped and counted
                 (DROP_IN, `dropped` in the next entry, IDR); a small ring fills (STATUS[5])
                 and nothing unreleased is overwritten.
t6_soft_reset    soft resets at random points in a frame, with frozen AXI responses and with
                 a hung core: STATUS[1] until every AXI burst has completed, counters and
                 pointers cleared, configuration kept, all input buffers back; then exact
                 frames from idr_pic_id 0.
t7_axi_errors    an error response on each of the four channels: entry flag, STATUS[2],
                 AXI_ERR, next frame IDR.
t8_stop          CTRL = 0 in mid-frame: the frame completes, no further frame is taken,
                 fe_enable falls only then; enabling again: first frame an IDR.
t9_bad_frames    0 or > 120 x 68 MBs: released without an entry, next frame IDR; a frame
                 larger than the ring: error entry, the stream continues.
"""
import os
import random

import cocotb
from cocotb.triggers import RisingEdge, ReadOnly, FallingEdge

from enctb import *     # noqa: F401,F403
from enctb import EncTb, v

SEED = int(os.environ.get("ENC_SEED", "1"))
M32 = 0xFFFFFFFF


def rotl(x, n):
    return ((x << n) | (x >> (32 - n))) & M32


class Model:
    """Sequencer + core stand-in."""

    def __init__(self, idr_interval=10):
        self.idr_interval = idr_interval
        self.first, self.need_idr, self.pp = True, False, 0
        self.since, self.idr_cnt, self.fn_prev = 0, 0, 0
        self.force = False
        self.ref = {}               # buffer base -> tile bytes of the last picture written
        self.end = 0                # ring allocation count

    def frame(self, f, qp, nal_extra=0, abort_mb=None, first_en=False):
        """-> expected entry fields and NAL; updates the state (commit)."""
        mbw, mbh, data = f["mbw"], f["mbh"], f["data"]
        per = self.idr_interval != 0 and self.since >= self.idr_interval
        idr = self.first or self.need_idr or bool(f["flags"] & 1) or self.force or per or first_en
        fn = 0 if idr else (self.fn_prev + 1) & 15
        idr_id = self.idr_cnt
        if idr:
            self.force = False
        rec_base, ref_base = REF0 + STRIDE * self.pp, REF0 + STRIDE * (1 - self.pp)
        words = [(idr_id << 16) | (fn << 8) | qp, (int(not idr) << 17) | (int(idr) << 16) | (mbh << 8) | mbw]
        nmb = mbw * mbh
        rec = bytearray()
        done_mb = 0
        for k in range(nmb):
            if abort_mb == k:
                break
            t = data[384 * k:384 * k + 384]
            cs = 0
            for i in range(96):
                cs = rotl(cs, 1) ^ int.from_bytes(t[4 * i:4 * i + 4], "little")
            rs = 0
            if not idr:
                rt = self.ref.get(ref_base, b"")[384 * k:384 * k + 384].ljust(384, b"\0")
                for i in range(48):
                    rs = rotl(rs, 3) ^ int.from_bytes(rt[8 * i:8 * i + 4], "little") \
                        ^ int.from_bytes(rt[8 * i + 4:8 * i + 8], "little")
            rec += bytes(b ^ (qp + 1) for b in t)
            words.append(cs ^ rs)
            words += [(cs + j) & M32 for j in range(nal_extra)]
            done_mb += 1
        nal = b"".join(w.to_bytes(4, "little") for w in words)
        aborted = abort_mb is not None
        if not aborted:
            nal += (0xE0F00000 | nmb).to_bytes(4, "little")[:1 + fn % 4]
        e = dict(off=self.end, len=len(nal), nal=nal, pts=f["pts"], idr=int(idr), err=int(aborted), axi=0,
                 qp=qp, fn=fn, id=idr_id, bits=8 * len(nal), rec_base=rec_base, rec=bytes(rec),
                 intra=nmb if idr else 1, skip=fn, mbcyc=0xFFFF if qp == 51 else mbw)
        self.commit(e, rec_base, bytes(rec))
        return e

    def commit(self, e, rec_base=None, rec=None, err=False):
        self.need_idr = bool(e["err"]) or err
        self.first = False
        self.fn_prev = e["fn"]
        self.pp ^= 1
        if e["idr"]:
            self.since = 1
            self.idr_cnt = (self.idr_cnt + 1) & 0xFFFF
        else:
            self.since = min(self.since + 1, 0xFFFF)
        self.end += (e["len"] + 7) // 8 * 8
        if rec_base is not None:
            # the buffer keeps older, larger pictures' tiles beyond this one's
            old = self.ref.get(rec_base, b"")
            self.ref[rec_base] = rec + old[len(rec):]


def check_entry(tb, e, x, name, ring_size=None, recon=True):
    """recon = False when later frames may already have overwritten the reference buffer."""
    for k in ("len", "pts", "idr", "err", "axi", "qp", "fn", "id"):
        assert e[k] == x[k], f"{name}: {k} = {e[k]:#x}, want {x[k]:#x} (entry {e})"
    assert e["off"] == x["off"] % (ring_size or tb.ring_size), f"{name}: offset {e['off']:#x}"
    assert e["nal"] == x["nal"], f"{name}: NAL bytes in the ring differ"
    assert e["bits"] == x["bits"], f"{name}: bits {e['bits']}"
    if not x["err"]:
        assert (e["intra"], e["skip"], e["mbcyc"]) == (x["intra"], x["skip"], x["mbcyc"]), f"{name}: counts"
        assert e["cycles"] > 0
        assert not recon or tb.ddr.read(x["rec_base"], len(x["rec"])) == x["rec"], f"{name}: reconstruction buffer"


async def new_tb(dut, seed):
    tb = EncTb(dut, seed)
    dut.core.nal_extra.value = 0
    dut.core.hang_mb.value = -1
    dut.core.slow.value = 0
    await tb.hard_reset()
    return tb


def feed(tb, mbw=3, mbh=2, pts=None, flags=0):
    tb.pts = getattr(tb, "pts", 1000) + 3000
    return tb.video.capture(mbw, mbh, tb.tile_bytes(384 * mbw * mbh), tb.pts if pts is None else pts, flags)


async def good(tb, m, qp, name, ring_size=None):
    """One frame through the encoder, checked against the model. -> its entry."""
    x = m.frame(feed(tb), qp)
    e = await tb.get()
    check_entry(tb, e, x, name, ring_size)
    return e


def final_checks(tb):
    assert not tb.video.errors, tb.video.errors
    assert v(tb.dut.sim_n_err) == 0, "core stand-in saw unexpected input"


@cocotb.test()
async def t1_regs(dut):
    tb = await new_tb(dut, SEED)
    assert await tb.rd(MAGIC) == MAGIC_VAL
    assert await tb.rd(VERSION) == 0x00050002
    reset = {CTRL: 0x30000, STATUS: 0, RING_BASE: 0x0B000000, RING_SIZE: 0x01000000, RD_PTR: 0, WR_PTR: 0,
             NEXT: 26, IDR_INTERVAL: 10, SIZE: 0, WD_LIMIT: 0, IDX_OFFSET: 0, IDX_LEN: 0, IDX_PTS_LO: 0,
             IDX_INFO: 0, IDX_ID: 0, IDX_BITS: 0, IDX_CYCLES: 0, IDX_MBCYC: 0, IDX_COUNTS: 0, IDX_POP: 0,
             FRAMES: 0, DROP_IN: 0, ABORTS: 0, AXI_ERR: 0, FILL: 0, PTS_LO: 0, PTS_HI: 0,
             IN_BASE: 0x0E000000, REF_BASE: 0x0A800000, FE_CFG: 1, FE_STATUS: 0x10}
    for off, val in reset.items():
        got = await tb.rd(off)
        assert got == val, f"reset value of {off:#x}: {got:#x}, want {val:#x}"
    for off in range(0x84, 0x100, 4):
        assert await tb.rd(off) == 0
    assert v(dut.fe_enable) == 0 and v(dut.fe_cfg) == 1 and v(dut.in_base) == 0x0E000000
    assert v(dut.axi_cache) == 3 and v(dut.axi_prot) == 0 and v(dut.irq) == 0
    # RW registers: written value & mask reads back
    rw = {RING_BASE: 0xFFFFF000, RING_SIZE: M32, RD_PTR: 0xFFFFFFF8, IDR_INTERVAL: 0xFFFF, WD_LIMIT: 0xFFFFFF,
          IN_BASE: 0xFFFFF000, REF_BASE: 0xFF800000, FE_CFG: M32, NEXT: 0x3F}
    for off, mask in rw.items():
        for val in (M32, 0x5A5A5A5A, 0xA5A5A5A5, 0):
            if off == NEXT:
                val &= ~NEXT_FORCE_IDR      # bit 8 is a request (t3)
            await tb.wr(off, val)
            assert await tb.rd(off) == val & mask, f"{off:#x} <- {val:#x}"
            assert await tb.rd(off + 0x300) == val & mask, "no alias at +0x300"
    await tb.wr(FE_CFG + 0x100, 0x12345678)
    await tb.clocks(2)
    assert v(dut.fe_cfg) == 0x12345678
    await tb.wr(IN_BASE, 0x0C123000)
    await tb.clocks(2)
    assert v(dut.in_base) == 0x0C123000
    # CTRL: cache / prot (bit 21, non-secure, always reads 0), enable; never active without the bits
    await tb.wr(CTRL, 0x007F0000)
    assert await tb.rd(CTRL) == 0x005F0000 and v(dut.axi_cache) == 0xF and v(dut.axi_prot) == 0b101
    await tb.wr(CTRL, 0x30000)
    # RO registers ignore writes
    for off in (MAGIC, VERSION, STATUS, WR_PTR, SIZE, FRAMES, DROP_IN, ABORTS, AXI_ERR, FILL, FE_STATUS, 0x84):
        before = await tb.rd(off)
        await tb.wr(off, M32)
        assert await tb.rd(off) == before, f"RO register {off:#x} changed"
    await tb.wr(IDX_POP, 1)         # pop on an empty index: ignored
    assert (await tb.rd(STATUS)) >> 16 == 0
    # bursts are refused
    assert await tb.gp.write(BASE + RING_SIZE, 0x1234, length=1) == 2
    assert await tb.rd(RING_SIZE) == 0
    # SIZE follows the mode detector (through the synchroniser), PTS_LO latches bit 32
    dut.src_w.value, dut.src_h.value = 1920, 1080
    await tb.clocks(8)
    assert await tb.rd(SIZE) == (1080 << 16) | 1920
    dut.pts_now.value = (1 << 32) | 0x89ABCDEF
    await tb.clocks(2)
    assert await tb.rd(PTS_LO) == 0x89ABCDEF
    dut.pts_now.value = 0x11111111
    assert await tb.rd(PTS_HI) == 1
    assert await tb.rd(PTS_LO) == 0x11111111 and await tb.rd(PTS_HI) == 0
    final_checks(tb)


@cocotb.test()
async def t2_frames(dut):
    tb = await new_tb(dut, SEED + 1)
    m = Model(5)
    await tb.start(qp=30, idr_interval=5, irq=True)
    assert await tb.rd(STATUS) == ST_ACTIVE and v(dut.fe_enable) == 1
    assert (await tb.rd(NEXT)) == 30 | NEXT_FORCE_IDR
    m.force = True
    shapes = [(3, 2)] * 6 + [(1, 1), (5, 1), (1, 4), (2, 2), (2, 2), (4, 3), (4, 3), (4, 3)]
    for i, (mbw, mbh) in enumerate(shapes):
        qp = (30 + 3 * i) % 52
        await tb.wr(NEXT, qp)
        await tb.clocks(12)
        f = feed(tb, mbw, mbh)
        assert f is not None
        x = m.frame(f, qp)
        assert v(dut.irq) == 0
        e = await tb.get(pop=False, release=False)
        check_entry(tb, e, x, f"frame {i}")
        assert e["idr"] == int(i % 5 == 0) and e["dropped"] == 0
        assert v(dut.irq) == 1
        st = await tb.rd(STATUS)
        assert st >> 16 == 1 and st & ST_IRQ and not st & (ST_AXI_ERR | ST_RST_BUSY)
        assert await tb.rd(WR_PTR) == m.end and await tb.rd(FRAMES) == i + 1
        assert await tb.rd(FILL) == m.end - tb.rd_count
        await tb.wr(IDX_POP, 1)
        await tb.release((e["len"] + 7) // 8 * 8)
        assert await tb.rd(FILL) == 0 and (await tb.rd(IDX_ID)) == 0
        await tb.clocks(10)
        assert tb.video.released == [g["buf"] for g in tb.video.handed], "one release per frame, in order"
        assert not (await tb.rd(STATUS)) & ST_BUSY
        assert (await tb.rd(FE_STATUS)) >> 8 == (f["flags"] << 16) | (mbh << 8) | mbw
    assert not (await tb.rd(NEXT)) & NEXT_FORCE_IDR
    # recon writes ping-pong between REF_BASE and REF_BASE + 4 MiB; reads only in P pictures
    bases = sorted({a & ~(STRIDE - 1) for a, n in tb.rec.bursts})
    assert bases == [REF0, REF0 + STRIDE], [hex(b) for b in bases]
    assert tb.ref.nburst == 3 * sum(w * h for i, (w, h) in enumerate(shapes) if i % 5), "reference reads"
    assert await tb.rd(DROP_IN) == 0 and await tb.rd(ABORTS) == 0 and await tb.rd(AXI_ERR) == 0
    assert tb.axi_idle()
    final_checks(tb)


@cocotb.test()
async def t3_idr_qp(dut):
    tb = await new_tb(dut, SEED + 2)
    m = Model(0)
    await tb.start(qp=20, idr_interval=0, force=False)
    kinds = []

    async def one(qp, name, **kw):
        f = feed(tb, 2, 1, **kw)
        x = m.frame(f, qp)
        e = await tb.get()
        check_entry(tb, e, x, name)
        kinds.append(e["idr"])
        return e
    e = await one(20, "first")
    assert e["idr"] and e["id"] == 0
    # interval 0: no periodic IDR; frame_num wraps at 16
    fns = [(await one(20, f"p{i}"))["fn"] for i in range(18)]
    assert fns == [(i + 1) & 15 for i in range(18)], fns
    # FORCE_IDR: reads back 1 until the IDR has started
    await tb.wr(NEXT, 22 | NEXT_FORCE_IDR)
    assert (await tb.rd(NEXT)) == 22 | NEXT_FORCE_IDR
    m.force = True
    await tb.clocks(12)
    e = await one(22, "forced")
    assert e["idr"] and e["id"] == 1 and (await tb.rd(NEXT)) == 22
    e = await one(22, "after forced")
    assert not e["idr"] and e["fn"] == 1
    # frm_flags[0] (first frame after a mode change or a drop), PTS bit 32, other flag bits ignored
    e = await one(22, "flagged", flags=1, pts=(1 << 32) | 0x1234)
    assert e["idr"] and e["id"] == 2 and e["pts"] == (1 << 32) | 0x1234
    e = await one(22, "flags 6", flags=6)
    assert not e["idr"]
    # NEXT written while a frame runs applies to the next frame (the running one keeps its QP)
    dut.core.slow.value = 1
    f1 = feed(tb, 4, 2)
    x1 = m.frame(f1, 22)
    while not (await tb.rd(STATUS)) & ST_BUSY:
        pass
    await tb.wr(NEXT, 51)
    f2 = feed(tb, 2, 1)
    x2 = m.frame(f2, 51)
    check_entry(tb, await tb.get(), x1, "qp held")
    e = await tb.get()
    check_entry(tb, e, x2, "qp next")
    assert e["mbcyc"] == 0xFFFF, "max_mb_cycles saturates"
    dut.core.slow.value = 0
    # interval 1: every frame an IDR, idr_pic_id counts on
    await tb.start(qp=10, idr_interval=1, force=False)
    m = Model(1)
    ids = []
    for i in range(5):
        e = await one(10, f"all-intra {i}")
        ids.append((e["idr"], e["id"], e["fn"]))
    assert ids == [(1, i, 0) for i in range(5)], ids
    assert tb.ref.nburst == tb.ref.nburst and tb.axi_idle()
    final_checks(tb)


@cocotb.test()
async def t4_watchdog(dut):
    tb = await new_tb(dut, SEED + 3)
    m = Model(10)
    await tb.start(qp=28, idr_interval=10, wd_limit=300)
    m.force = True
    for i in range(3):
        await good(tb, m, 28, f"good {i}")
    for hang in (0, 4, 2):
        dut.core.hang_mb.value = hang
        f = feed(tb)
        x = m.frame(f, 28, abort_mb=hang)
        e = await tb.get()
        check_entry(tb, e, x, f"hung at MB {hang}")
        assert e["err"] and not e["axi"]
        dut.core.hang_mb.value = -1
        g = feed(tb)
        y = m.frame(g, 28)
        e = await tb.get()
        check_entry(tb, e, y, f"after the abort at MB {hang}")
        assert e["idr"], "the frame after an aborted one must be an IDR"
        await good(tb, m, 28, "P after recovery")
    assert await tb.rd(ABORTS) == 3 and await tb.rd(FRAMES) == 12
    await tb.clocks(20)
    assert tb.video.released == [g["buf"] for g in tb.video.handed] and len(tb.video.released) == 12
    assert tb.axi_idle()
    final_checks(tb)


@cocotb.test()
async def t5_backpressure(dut):
    tb = await new_tb(dut, SEED + 4)
    rng = tb.rng
    tb.stalls(0.4, lat=(1, 40), b_delay=(0, 40))
    dut.core.slow.value = 1
    m = Model(7)
    await tb.start(qp=33, idr_interval=7)
    m.force = True
    exp = []
    # (a) the PS does not read: after 32 entries the encoder stops, frames queue, then drop
    fed = 0
    while tb.video.drops < 5:
        f = feed(tb, 2, 1)
        if f is not None:
            fed += 1
            exp.append(f)
        await tb.clocks(rng.randint(600, 1500))
        assert fed < 60
    assert await tb.entries() == 32
    assert await tb.rd(DROP_IN) == tb.video.drops == 5
    assert len(tb.video.handed) == 33, "one frame waits in the encoder for index room"
    await tb.clocks(3000)
    assert await tb.rd(FRAMES) == 32 and (await tb.rd(STATUS)) & ST_BUSY
    # the PS starts reading; the source keeps coming (more drops while the backlog drains)
    done = 0
    total_dropped = 0
    flagged = 0

    async def take():
        nonlocal done, total_dropped, flagged
        e = await tb.get()
        x = m.frame(exp[done], 33)
        check_entry(tb, e, x, f"backlog {done}", recon=False)
        if exp[done]["flags"] & 1:
            # (the count can be 0: drops between an earlier flagged frame's capture and its
            # hand-over are counted on that one; the sum is checked below)
            assert e["idr"], f"frame after a drop: {e}"
            flagged += 1
        else:
            assert e["dropped"] == 0, f"unflagged frame with a drop count: {e}"
        total_dropped += e["dropped"]
        done += 1
    for i in range(45):
        f = feed(tb, 2, 1)
        if f is not None:
            exp.append(f)
        await take()
    while done < len(exp):
        await take()
    await tb.clocks(20)
    f = feed(tb, 2, 1)              # after the last drop: carries what is left of the count
    exp.append(f)
    await take()
    assert flagged >= 2 and tb.video.drops > 5
    assert total_dropped == tb.video.drops == await tb.rd(DROP_IN), \
        f"dropped: entries {total_dropped}, video half {tb.video.drops}"
    assert await tb.rd(FRAMES) == len(exp)
    # (b) a small ring and big frames: the writer waits for the PS, nothing is overwritten
    dut.core.nal_extra.value = 180
    await tb.start(qp=12, idr_interval=3, ring_size=4096)
    m = Model(3)
    m.force = True
    waits = 0
    pend = []
    for i in range(10):
        f = feed(tb, 2, 1)
        x = m.frame(f, 12, nal_extra=180)       # ~1.5 KiB per frame
        pend.append(x)
        if len(pend) == 3:
            # two frames fill most of the ring: the third must wait
            for _ in range(2000):
                if await tb.entries() == 2:
                    break
                await tb.clocks(50)
            for _ in range(100):
                waits += bool((await tb.rd(STATUS)) & ST_RING_WAIT)
                await tb.clocks(50)
            assert await tb.entries() == 2
            for _ in range(2):
                check_entry(tb, await tb.get(), pend.pop(0), f"small ring {i}", 4096, recon=False)
    while pend:
        check_entry(tb, await tb.get(), pend.pop(0), "small ring tail", 4096, recon=False)
    assert waits > 10, f"STATUS[5] seen {waits} times"
    assert m.end > 3 * 4096, "the ring did not wrap"
    assert await tb.rd(AXI_ERR) == 0 and await tb.rd(ABORTS) == 0
    dut._log.info("ring wait polls %d, max in_ bursts outstanding %d, ref_ %d", waits, tb.inp.max_seen,
                  tb.ref.max_seen)
    final_checks(tb)


@cocotb.test()
async def t6_soft_reset(dut):
    tb = await new_tb(dut, SEED + 5)
    rng = tb.rng
    tb.stalls(0.3, lat=(1, 30), b_delay=(0, 30))
    for k in range(24):
        m = Model(4)
        await tb.start(qp=20 + k, idr_interval=4, wd_limit=0)
        m.force = True
        for i in range(rng.randint(0, 3)):
            await good(tb, m, 20 + k, f"run {k} frame {i}")
        mode = k % 4
        if mode == 3:
            dut.core.hang_mb.value = rng.randrange(6)       # a hung core, watchdog off
        f = feed(tb)
        feed(tb)
        for _ in range(rng.randint(0, 2200)):
            await RisingEdge(dut.aclk)
        if mode in (1, 3):
            tb.ref.hold_r = tb.inp.hold_r = tb.nal.hold_b = tb.rec.hold_b = True
            await tb.clocks(100)
        await tb.wr(CTRL, 0x30000 | CTRL_EN | CTRL_RESET)       # reset with enable still set
        if mode in (1, 3):
            outstanding = not tb.axi_idle()
            await tb.clocks(300)
            if outstanding:
                assert (await tb.rd(STATUS)) & ST_RST_BUSY, "reset done with AXI bursts outstanding"
                assert v(dut.fe_enable) == 0
            tb.ref.hold_r = tb.inp.hold_r = tb.nal.hold_b = tb.rec.hold_b = False
        n = 0
        while (await tb.rd(STATUS)) & ST_RST_BUSY:
            n += 1
            assert n < 3000, "soft reset does not finish"
        tb.rd_count = 0
        dut.core.hang_mb.value = -1
        assert tb.axi_idle(), "AXI bursts open after the soft reset"
        for off in (STATUS, RD_PTR, WR_PTR, FRAMES, DROP_IN, ABORTS, AXI_ERR, FILL, IDX_ID):
            exp = ST_ACTIVE if off == STATUS else 0
            assert await tb.rd(off) == exp, f"{off:#x} after reset: {await tb.rd(off):#x}"
        assert await tb.rd(CTRL) == 0x30000 | CTRL_EN and await tb.rd(IDR_INTERVAL) == 4
        assert await tb.rd(RING_BASE) == RING and await tb.rd(NEXT) & 0x3F == 20 + k
        await tb.clocks(5)
        assert tb.video.state == ["free"] * 3 and v(dut.fe_enable) == 1
        # the encoder runs again (enable was left set): exact frames from idr_pic_id 0
        m = Model(4)
        for i in range(2):
            e = await good(tb, m, 20 + k, f"after reset {k} frame {i}")
            assert e["idr"] == (i == 0) and (i or e["id"] == 0)
    assert tb.rec.null_beats > 0, "no reset fell into an open reconstruction burst"
    dut._log.info("%d strobe-less recon beats over the resets", tb.rec.null_beats)
    final_checks(tb)


@cocotb.test()
async def t7_axi_errors(dut):
    tb = await new_tb(dut, SEED + 6)
    m = Model(0)
    await tb.start(qp=25, idr_interval=0)
    m.force = True
    await good(tb, m, 25, "f0")
    await good(tb, m, 25, "f1")
    n_err = 0
    for chan, model in (("in", tb.inp), ("ref", tb.ref), ("rec", tb.rec), ("nal", tb.nal), ("ref", tb.ref)):
        model.err_bursts[model.nburst + (0 if chan == "nal" else 2)] = 2
        f = feed(tb)
        x = m.frame(f, 25)
        e = await tb.get()
        n_err += 1
        assert e["axi"] and not e["err"] and not e["idr"], f"{chan} error: entry {e}"
        assert (e["len"], e["fn"], e["off"]) == (x["len"], x["fn"], x["off"])
        m.need_idr = True
        assert (await tb.rd(STATUS)) & ST_AXI_ERR and await tb.rd(AXI_ERR) == n_err
        y = m.frame(feed(tb), 25)
        e = await tb.get()
        check_entry(tb, e, y, f"after the {chan} error")
        assert e["idr"]
        await good(tb, m, 25, "P")      # so that `ref` is read next
    await tb.clocks(20)
    assert tb.video.released == [g["buf"] for g in tb.video.handed]
    # the sticky flag goes with the soft reset
    await tb.soft_reset()
    assert not (await tb.rd(STATUS)) & ST_AXI_ERR
    final_checks(tb)


@cocotb.test()
async def t8_stop(dut):
    tb = await new_tb(dut, SEED + 7)
    m = Model(10)
    dut.core.slow.value = 1
    await tb.start(qp=31, idr_interval=10)
    m.force = True
    await good(tb, m, 31, "f0")
    f = feed(tb, 4, 2)
    g = feed(tb, 4, 2)                  # queued in the video half, never taken
    while not (await tb.rd(STATUS)) & ST_BUSY:
        pass
    await tb.wr(CTRL, 0x30000)          # Stop
    await tb.clocks(4)
    assert v(dut.fe_enable) == 1, "fe_enable must stay up while the encoder holds a buffer"
    assert not (await tb.rd(STATUS)) & ST_ACTIVE
    x = m.frame(f, 31)
    e = await tb.get()
    check_entry(tb, e, x, "frame in progress at the stop")
    await tb.clocks(30)
    assert v(dut.fe_enable) == 0 and len(tb.video.handed) == 2 and await tb.rd(FRAMES) == 2
    await tb.clocks(3000)
    assert await tb.entries() == 0 and len(tb.video.handed) == 2
    # enable again without a reset: pointers and idr_pic_id continue, the first frame is an IDR
    await tb.wr(CTRL, 0x30000 | CTRL_EN)
    await tb.clocks(4)
    y = m.frame(feed(tb), 31, first_en=True)
    e = await tb.get()
    check_entry(tb, e, y, "first after enable")
    assert e["idr"] and e["id"] == 1
    await good(tb, m, 31, "P")
    final_checks(tb)


@cocotb.test()
async def t9_bad_frames(dut):
    tb = await new_tb(dut, SEED + 8)
    m = Model(0)
    await tb.start(qp=40, idr_interval=0, ring_size=4096)
    m.force = True
    await good(tb, m, 40, "f0", 4096)
    await good(tb, m, 40, "f1", 4096)
    for mbw, mbh in ((0, 2), (2, 0), (121, 1), (1, 69), (255, 255)):
        n = len(tb.video.released)
        tb.video.capture(mbw, mbh, b"", 77)
        await tb.clocks(60)
        assert len(tb.video.released) == n + 1, f"{mbw}x{mbh}: buffer not released"
        assert await tb.entries() == 0
        m.need_idr = True
        e = await good(tb, m, 40, f"after {mbw}x{mbh}", 4096)
        assert e["idr"]
        await good(tb, m, 40, "P", 4096)
    assert await tb.rd(FRAMES) == 12
    # a frame larger than the ring
    dut.core.nal_extra.value = 400
    f = feed(tb, 3, 1)
    e = await tb.get()
    assert e["err"] and e["len"] <= 4096 and e["len"] >= 4096 - 80, f"oversize frame: {e}"
    x = m.frame(f, 40, nal_extra=400)
    assert e["nal"] == x["nal"][:e["len"]] and e["off"] == x["off"] % 4096
    m.end += (e["len"] + 7) // 8 * 8 - (x["len"] + 7) // 8 * 8
    m.need_idr = True
    dut.core.nal_extra.value = 0
    e = await good(tb, m, 40, "after the oversize frame", 4096)
    assert e["idr"] and await tb.rd(ABORTS) == 1
    assert tb.axi_idle()
    final_checks(tb)
