"""Shared helpers for the capture benches: register map (mirrors sw/pump/capture_regs.h),
aud_fifo-format stream builder and driver, and a PS-side consumer model."""
import random

import cocotb
from cocotb.triggers import RisingEdge, ReadOnly, NextTimeStep

# register offsets (sw/pump/capture_regs.h)
MAGIC, VERSION, CTRL, STATUS = 0x00, 0x04, 0x08, 0x0C
RING_BASE, RING_SIZE, RD_PTR, WR_PTR = 0x10, 0x14, 0x18, 0x1C
IDX_OFFSET, IDX_INFO, IDX_HDR_LO, IDX_HDR_HI, IDX_POP = 0x20, 0x24, 0x28, 0x2C, 0x30
DROP_RING, DROP_IDX, SKIP_WORDS, BLOCKS, AXI_ERR, FILL, IN_WORDS = 0x34, 0x38, 0x3C, 0x40, 0x44, 0x48, 0x4C
PTS_LO, PTS_HI = 0x50, 0x54
HDMI_ST, HDMI_MODE, HDMI_TOTAL, HDMI_CLK = 0x58, 0x5C, 0x60, 0x64      # cap_audio EXT_ST
CTRL_EN, CTRL_IRQ_EN, CTRL_RESET = 1 << 0, 1 << 1, 1 << 8
ST_ACTIVE, ST_RST_BUSY, ST_AXI_ERR, ST_IRQ = 1 << 0, 1 << 1, 1 << 2, 1 << 3
INFO_VALID, INFO_ERR, INFO_DISC = 1 << 31, 1 << 25, 1 << 24
MAGIC_VAL = 0x56434150


def header(seq, pts, fs=3, disc=0, b=1, dropped=0):
    return (1 << 63) | ((seq & 0x7F) << 56) | ((dropped & 0xFFFF) << 40) | (disc << 38) | (b << 37) \
        | ((fs & 7) << 33) | (pts & ((1 << 33) - 1))


def sample(l, r, flags=0):
    return ((flags & 0x7FF) << 48) | ((r & 0xFFFFFF) << 24) | (l & 0xFFFFFF)


def make_blocks(rng, n, first_pts=0, lengths=None, blk=192):
    """n blocks; block k: header with PTS first_pts + k (unique id), then samples."""
    blocks = []
    for k in range(n):
        ns = lengths[k % len(lengths)] if lengths else (blk if rng.random() < 0.6 else rng.randint(1, blk))
        pts = first_pts + k
        words = [header(pts, pts, fs=rng.randrange(8), disc=rng.randrange(2), dropped=rng.randrange(4))]
        words += [sample(rng.getrandbits(24), rng.getrandbits(24), rng.getrandbits(11)) for _ in range(ns)]
        blocks.append(words)
    return blocks


class StreamDriver:
    """aud_fifo-style FWFT source on s_valid/s_data/s_ready; `gap` = chance of an idle clock."""

    def __init__(self, dut, clk, rng, gap=0.0):
        self.dut, self.clk, self.rng, self.gap = dut, clk, rng, gap
        self.q = []
        self.sent = 0
        self.pushed = 0
        dut.s_valid.value = 0
        dut.s_data.value = 0
        cocotb.start_soon(self._run())

    def push(self, words):
        self.q.extend(words)
        self.pushed += len(words)

    async def _run(self):
        dut = self.dut
        cur = None
        hs = False
        while True:
            await RisingEdge(self.clk)
            if hs:
                cur = None
                self.sent += 1
            if cur is None and self.q and self.rng.random() >= self.gap:
                cur = self.q.pop(0)
            dut.s_valid.value = int(cur is not None)
            dut.s_data.value = cur if cur is not None else 0
            await ReadOnly()
            hs = cur is not None and bool(int(dut.s_ready.value))

    def empty(self):
        return not self.q and self.sent == self.pushed


class Consumer:
    """The PS: polls STATUS, reads the head entry, pops it, reads the block from the ring and
    releases it through RD_PTR."""

    def __init__(self, gp, mem, base, regs=0, size=1 << 20):
        self.gp, self.mem, self.regs = gp, mem, regs
        self.base, self.size = base, size
        self.rd = 0
        self.entries = []
        self.hold = False

    async def r(self, off):
        return await self.gp.read(self.regs + off)

    async def w(self, off, v):
        return await self.gp.write(self.regs + off, v)

    async def take_one(self, release=True):
        st = await self.r(STATUS)
        if (st >> 16) == 0:
            return None
        off = await self.r(IDX_OFFSET)
        info = await self.r(IDX_INFO)
        lo = await self.r(IDX_HDR_LO)
        hi = await self.r(IDX_HDR_HI)
        assert info & INFO_VALID, f"STATUS count {st >> 16} but entry not valid"
        await self.w(IDX_POP, 1)
        n = info & 0xFFFF
        mask = self.size - 1
        assert off == self.rd & mask, f"entry offset {off:#x}, expected {self.rd & mask:#x}"
        words = [self.mem.read64(self.base + ((off + 8 * i) & mask)) for i in range(n)]
        e = {"off": off, "len": n, "drop": (info >> 16) & 0xFF, "disc": bool(info & INFO_DISC),
             "err": bool(info & INFO_ERR), "hdr": (hi << 32) | lo, "words": words}
        self.entries.append(e)
        self.rd = (self.rd + 8 * n) & 0xFFFFFFFF
        if release:
            await self.w(RD_PTR, self.rd)
        return e

    async def run(self, stop):
        while not stop():
            if self.hold or await self.take_one() is None:
                for _ in range(20):
                    await RisingEdge(self.gp.clk)


def check_entries(entries, blocks, allow_trunc=False):
    """Entries are blocks of `blocks` in order (identified by PTS), data exact, dropped count =
    blocks skipped since the previous entry (saturating 255), disc set iff something skipped
    (or first entry). Returns the list of block indices delivered."""
    idx = {b[0] & ((1 << 33) - 1): k for k, b in enumerate(blocks)}
    prev = -1
    got = []
    for n, e in enumerate(entries):
        k = idx[e["hdr"] & ((1 << 33) - 1)]
        assert k > prev, f"entry {n}: block {k} after {prev}"
        exp = blocks[k]
        assert e["hdr"] == exp[0], f"entry {n}: header {e['hdr']:#x} != {exp[0]:#x}"
        if allow_trunc and e["len"] < len(exp):
            assert e["words"] == exp[:e["len"]], f"entry {n}: truncated block {k} data mismatch"
        else:
            assert e["len"] == len(exp), f"entry {n}: block {k} length {e['len']} != {len(exp)}"
            assert e["words"] == exp, f"entry {n}: block {k} data mismatch"
        skipped = k - prev - 1
        if n > 0:
            assert e["drop"] == min(skipped, 255), f"entry {n}: dropped {e['drop']}, skipped {skipped}"
            assert e["disc"] == (skipped > 0), f"entry {n}: disc {e['disc']} with {skipped} skipped"
        prev = k
        got.append(k)
    return got
