"""Shared harness for the enc_top benches (enc_stub, enc_core): clocks, the PS (GP0 register
access as the pump does it: sw/pump/venc_pl.c), DDR behind the four AXI channel sets, and a
behavioural video half on the docs/frontend-interface.md boundary."""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, FallingEdge

from axi import Ddr, AxiRd, AxiWr
from axi_models import Gp0Master

# register offsets (sw/pump/venc_regs.h)
MAGIC, VERSION, CTRL, STATUS, RING_BASE, RING_SIZE, RD_PTR, WR_PTR = 0x00, 0x04, 0x08, 0x0C, 0x10, 0x14, 0x18, 0x1C
NEXT, IDR_INTERVAL, SIZE, WD_LIMIT = 0x20, 0x24, 0x28, 0x2C
IDX_OFFSET, IDX_LEN, IDX_PTS_LO, IDX_INFO, IDX_ID, IDX_BITS, IDX_CYCLES, IDX_MBCYC, IDX_COUNTS, IDX_POP = \
    0x30, 0x34, 0x38, 0x3C, 0x40, 0x44, 0x48, 0x4C, 0x50, 0x54
FRAMES, DROP_IN, ABORTS, AXI_ERR, FILL, PTS_LO, PTS_HI = 0x58, 0x5C, 0x60, 0x64, 0x68, 0x6C, 0x70
IN_BASE, REF_BASE, FE_CFG, FE_STATUS = 0x74, 0x78, 0x7C, 0x80
CTRL_EN, CTRL_IRQ_EN, CTRL_RESET = 1, 2, 1 << 8
ST_ACTIVE, ST_RST_BUSY, ST_AXI_ERR, ST_IRQ, ST_BUSY, ST_RING_WAIT = 1, 2, 4, 8, 16, 32
NEXT_FORCE_IDR = 1 << 8
MAGIC_VAL = 0x56454E43
BASE = 0x43C10000
RING, IN0, REF0 = 0x0B000000, 0x0E000000, 0x0A800000
STRIDE = 0x400000


def v(s):
    return int(s.value)


class Video:
    """The video half's side of the boundary: three buffers, a queue of complete frames,
    drops when no buffer is free, all buffers back when fe_enable is low."""

    def __init__(self, dut, ddr, rng):
        self.dut, self.ddr, self.rng = dut, ddr, rng
        self.state = ["free"] * 3
        self.queue = []
        self.handed = []            # frames in hand-over order
        self.released = []
        self.drops = 0
        self.flag_next = False
        self.in_base = IN0
        self.errors = []
        self._drop = False
        for s in (dut.frm_valid, dut.frm_buf, dut.frm_pts, dut.frm_mbw, dut.frm_mbh, dut.frm_flags,
                  dut.drop_pulse, dut.fe_err):
            s.value = 0
        cocotb.start_soon(self._run())

    def capture(self, mbw, mbh, data, pts, flags=0, pick=None):
        """A frame arrives from the source. -> the frame record, or None if dropped."""
        if not v(self.dut.fe_enable):
            return None
        free = [i for i in range(3) if self.state[i] == "free"]
        if not free:
            self._drop = True
            self.drops += 1
            self.flag_next = True
            return None
        b = self.rng.choice(free) if pick is None else pick
        self.ddr.write(self.in_base + STRIDE * b, data)
        f = dict(buf=b, mbw=mbw, mbh=mbh, data=data, pts=pts, flags=flags | int(self.flag_next))
        self.flag_next = False
        self.state[b] = "queued"
        self.queue.append(f)
        return f

    async def _run(self):
        d = self.dut
        hs = False
        while True:
            await RisingEdge(d.aclk)
            if hs:
                f = self.queue.pop(0)
                self.state[f["buf"]] = "enc"
                self.handed.append(f)
            en = v(d.fe_enable)
            if not en:
                self.state = ["free"] * 3
                self.queue.clear()
                self.flag_next = False
            if v(d.rel_valid) and en:
                b = v(d.rel_buf)
                if self.state[b] != "enc":
                    self.errors.append(f"rel_valid for buffer {b} in state {self.state[b]}")
                self.state[b] = "free"
                self.released.append(b)
            d.drop_pulse.value = int(self._drop)
            self._drop = False
            if self.queue:
                f = self.queue[0]
                d.frm_valid.value = 1
                d.frm_buf.value, d.frm_pts.value = f["buf"], f["pts"]
                d.frm_mbw.value, d.frm_mbh.value, d.frm_flags.value = f["mbw"], f["mbh"], f["flags"]
            else:
                d.frm_valid.value = 0
            await ReadOnly()
            hs = bool(self.queue) and bool(v(d.frm_ready)) and bool(v(d.frm_valid))


class EncTb:
    def __init__(self, dut, seed=1, core_ps=13954, video_model=True):
        """video_model = False: the real video half is in the design (bench `pl`); the bench
        drives the tap, and the mode detector and PTS counter drive src_* / pts_now."""
        self.dut = dut
        self.video_model = video_model
        self.rng = random.Random(seed)
        self.ddr = Ddr()
        cocotb.start_soon(Clock(dut.aclk, 10000, unit="ps").start())
        cocotb.start_soon(Clock(dut.clk, core_ps, unit="ps").start())
        r = lambda: random.Random(self.rng.random())      # noqa: E731
        self.gp = Gp0Master(dut, dut.aclk, "", r())
        self.ref = AxiRd(dut, dut.clk, "ref_", self.ddr, rng=r())
        self.inp = AxiRd(dut, dut.clk, "in_", self.ddr, rng=r(), max_out=6)
        self.nal = AxiWr(dut, dut.clk, "nal_", self.ddr, rng=r())
        self.rec = AxiWr(dut, dut.clk, "rec_", self.ddr, rng=r())
        self.video = None           # started by hard_reset()
        self._vrng = r()
        if video_model:
            dut.pts_now.value = 0
            dut.src_w.value = 0
            dut.src_h.value = 0
        self.rd_count = 0
        self.ring_size = 1 << 24

    def stalls(self, p=0.0, lat=(1, 4), b_delay=(0, 0)):
        for m in (self.ref, self.inp):
            m.ar_stall, m.gap, m.lat = p, p, lat
        for m in (self.nal, self.rec):
            m.aw_stall, m.w_stall, m.b_delay = p, p, b_delay

    def axi_idle(self):
        return self.ref.idle() and self.inp.idle() and self.nal.idle() and self.rec.idle()

    async def hard_reset(self):
        d = self.dut
        d.aresetn.value = 0
        d.rst.value = 1
        for _ in range(8):
            await RisingEdge(d.clk)
        d.rst.value = 0
        for _ in range(4):
            await RisingEdge(d.aclk)
        d.aresetn.value = 1
        for _ in range(4):
            await RisingEdge(d.aclk)
        if self.video_model:
            self.video = Video(d, self.ddr, self._vrng)

    async def rd(self, off):
        return await self.gp.read(BASE + off)

    async def wr(self, off, val):
        assert await self.gp.write(BASE + off, val) == 0

    async def clocks(self, n, clk=None):
        for _ in range(n):
            await RisingEdge(clk or self.dut.aclk)

    async def soft_reset(self, ctrl=0x30000, limit=3000):
        """CTRL = RESET, then poll STATUS[1] as venc_pl_enable does. -> aclk clocks waited."""
        await self.wr(CTRL, ctrl | CTRL_RESET)
        n = 0
        while (await self.rd(STATUS)) & ST_RST_BUSY:
            n += 1
            assert n < limit, "soft reset does not finish"
        self.rd_count = 0
        return n

    async def start(self, qp=26, idr_interval=10, wd_limit=0, ring_size=1 << 24, irq=False, force=True):
        """The Start sequence of docs/encoder-interface.md (venc_pl_start + venc_pl_enable)."""
        self.ring_size = ring_size
        await self.wr(CTRL, 0)
        await self.wr(RING_BASE, RING)
        await self.wr(RING_SIZE, ring_size)
        await self.wr(IDR_INTERVAL, idr_interval)
        await self.wr(WD_LIMIT, wd_limit)
        await self.wr(NEXT, qp | (NEXT_FORCE_IDR if force else 0))
        await self.soft_reset()
        await self.wr(CTRL, 0x30000 | CTRL_EN | (CTRL_IRQ_EN if irq else 0))
        await self.clocks(4)

    async def entries(self):
        return (await self.rd(STATUS)) >> 16

    async def get(self, limit=60000, pop=True, release=True):
        """The head index entry as venc_pl's pl_get reads it (waits for one), its NAL bytes
        from the ring; then pop and release."""
        n = 0
        while not (await self.rd(IDX_ID)) & (1 << 31):
            n += 1
            await self.clocks(20)
            assert n * 20 < limit, "no index entry: " + self.state()
        e = {}
        e["id"] = (await self.rd(IDX_ID)) & 0xFFFF
        info = await self.rd(IDX_INFO)
        e["off"] = await self.rd(IDX_OFFSET)
        e["len"] = await self.rd(IDX_LEN)
        e["pts"] = (info & 1) << 32 | await self.rd(IDX_PTS_LO)
        e["idr"], e["err"], e["axi"] = (info >> 1) & 1, (info >> 2) & 1, (info >> 3) & 1
        e["qp"], e["fn"], e["dropped"] = (info >> 8) & 0x3F, (info >> 16) & 0xF, info >> 24
        e["bits"] = await self.rd(IDX_BITS)
        e["cycles"] = await self.rd(IDX_CYCLES)
        e["mbcyc"] = await self.rd(IDX_MBCYC)
        c = await self.rd(IDX_COUNTS)
        e["intra"], e["skip"] = c & 0xFFFF, c >> 16
        assert e["off"] % 8 == 0 and e["off"] < self.ring_size
        e["nal"] = self.ring(e["off"], e["len"])
        if pop:
            await self.wr(IDX_POP, 1)
        if release:
            await self.release((e["len"] + 7) // 8 * 8)
        return e

    def state(self):
        d = getattr(self.dut, "enc", self.dut)
        return (f"seq st {v(d.seq.st)}, core busy {v(d.core_busy)}, feeder st {v(d.feeder.st)}, nalwr fs "
                f"{v(d.nalwr.fs)} f_done {v(d.nw_f_done)}, rr_idle {v(d.rr_idle)} rw_idle {v(d.rw_idle)}, "
                f"idx_room {v(d.seq.idx_room)}, slot_idle {v(d.regs.slot_idle)}, fe_enable {v(d.fe_enable)}"
                + (f", queue {len(self.video.queue)} state {self.video.state}" if self.video else ""))

    def ring(self, off, n):
        off %= self.ring_size
        if off + n <= self.ring_size:
            return self.ddr.read(RING + off, n)
        k = self.ring_size - off
        return self.ddr.read(RING + off, k) + self.ddr.read(RING, n - k)

    async def release(self, n):
        self.rd_count = (self.rd_count + n) & 0xFFFFFFFF
        await self.wr(RD_PTR, self.rd_count)

    def tile_bytes(self, n):
        return bytes(self.rng.getrandbits(8) for _ in range(n))
