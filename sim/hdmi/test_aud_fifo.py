"""Audio FIFO (aud_fifo): block headers with the PTS of the block's first
sample, sequence numbers, B-alignment and fs_code, block breaks on fs_code
changes and write-side resets; overflow counted with the decoder never held
back (the write side has no ready); the reader sees every sample that was
not counted as dropped, in order; discontinuity flag and dropped count in
the next header; flush."""
import random
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, ClockCycles, Timer

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "sw/jtag"))
import audcap  # noqa: E402

DEPTH = 1024
BLK = 192


def v(s):
    return int(s.value)


class Bench:
    def __init__(self, dut):
        self.dut = dut
        self.pts = 0
        self.sent = []          # (l, r, flags, fs, pts_at_input)
        self.words = []
        self.ready_p = 1.0
        dut.s_valid.value = 0
        dut.wrst.value = 0
        dut.wclr.value = 0
        dut.rflush.value = 0
        dut.m_ready.value = 0
        dut.fs_code.value = 3
        dut.s_brk.value = 0
        dut.pts.value = 0
        cocotb.start_soon(Clock(dut.wclk, 6734, unit="ps").start())
        cocotb.start_soon(Clock(dut.rclk, 8000, unit="ps").start())
        cocotb.start_soon(self.pts_gen())
        cocotb.start_soon(self.reader())

    async def start(self):
        """State persists between tests in one simulation: cut the block, empty the FIFO, clear."""
        dut = self.dut
        await ClockCycles(dut.wclk, 5)
        dut.wrst.value = 1
        dut.wclr.value = 1
        await ClockCycles(dut.wclk, 3)
        dut.wrst.value = 0
        dut.wclr.value = 0
        await ClockCycles(dut.rclk, 10)
        dut.rflush.value = 1
        await RisingEdge(dut.rclk)
        dut.rflush.value = 0
        await ClockCycles(dut.rclk, 10)
        self.words.clear()

    async def pts_gen(self):
        # a fast PTS (every 20 pixel clocks) so the tagging is checked to the clock
        while True:
            await ClockCycles(self.dut.wclk, 20)
            self.pts = (self.pts + 1) % (1 << 33)
            self.dut.pts.value = self.pts

    async def reader(self):
        dut = self.dut
        while True:
            await RisingEdge(dut.rclk)
            await ReadOnly()                     # m_valid/m_data for the next edge
            valid = v(dut.m_valid)
            data = v(dut.m_data) if valid else None
            r = int(random.random() < self.ready_p)
            await Timer(1, unit="ps")
            dut.m_ready.value = r
            if valid and r:
                self.words.append(data)

    async def send(self, n, fs=3, gap=(20, 60), b_every=BLK, b_phase=0, burst=4):
        """n samples in bursts of 1..burst on consecutive clocks, like the decoder."""
        dut = self.dut
        k = 0
        while k < n:
            for _ in range(min(random.randint(1, burst), n - k)):
                idx = len(self.sent)
                l, r = random.getrandbits(24), random.getrandbits(24)
                fl = random.getrandbits(10) & ~1 | int((idx - b_phase) % b_every == 0)
                await RisingEdge(dut.wclk)
                dut.s_valid.value = 1
                dut.s_l.value = l
                dut.s_r.value = r
                dut.s_flags.value = fl
                dut.fs_code.value = fs
                self.sent.append((l, r, fl, fs, self.pts))
                k += 1
            await RisingEdge(dut.wclk)
            dut.s_valid.value = 0
            if gap[1]:
                await ClockCycles(dut.wclk, random.randint(*gap))

    async def drain(self):
        for _ in range(100000):
            await RisingEdge(self.dut.rclk)
            await ReadOnly()
            if not v(self.dut.m_valid) and v(self.dut.rlevel) == 0 and v(self.dut.wlevel) == 0:
                break
        await ClockCycles(self.dut.rclk, 20)


def check_stream(dut, words, sent):
    blocks = audcap.parse_words(words)
    flat = [s for b in blocks for s in b["samples"]]
    assert blocks[0]["seq"] is not None, "stream does not start with a header"
    seq = blocks[0]["seq"]
    for b in blocks:
        assert b["seq"] == seq & 0x7f, f"seq {b['seq']}, expected {seq & 0x7f}"
        seq += 1
    return blocks, flat


@cocotb.test()
async def block_tagging(dut):
    random.seed(1)
    tb = Bench(dut)
    await tb.start()
    await tb.send(500, fs=3, b_phase=37)
    await tb.send(437, fs=5, b_phase=37)        # fs change at sample 500: block break
    await tb.drain()
    blocks, flat = check_stream(dut, tb.words, tb.sent)
    assert [(l, r, f) for l, r, f in flat] == [s[:3] for s in tb.sent], "samples differ"
    exp_len = [192, 192, 116, 192, 192, 53]
    assert [len(b["samples"]) for b in blocks] == exp_len, [len(b["samples"]) for b in blocks]
    i = 0
    for k, b in enumerate(blocks):
        first = tb.sent[i]
        assert b["fs_code"] == first[3] and all(s[3] == first[3] for s in tb.sent[i:i + len(b["samples"])])
        # PTS of the first sample: the input-time value, or one tick later (skid latency < 20 clocks)
        assert b["pts"] in (first[4], first[4] + 1), f"block {k}: PTS {b['pts']}, sample at {first[4]}"
        assert b["b_first"] == first[2] & 1
        assert b["disc"] == (1 if k == 0 else 0) and b["dropped"] == 0, (k, b["disc"], b["dropped"])
        i += len(b["samples"])
    assert v(dut.ovf) == 0 and v(dut.blocks) == len(blocks)
    dut._log.info("%d samples in %d blocks %s, PTS and B/fs tags exact, no drops, max level %d",
                  len(flat), len(blocks), exp_len, v(dut.wmax))


@cocotb.test()
async def overflow(dut):
    random.seed(2)
    tb = Bench(dut)
    await tb.start()
    tb.ready_p = 0.0                              # reader stalled: FIFO fills
    await tb.send(1500, gap=(2, 6))
    await ClockCycles(dut.wclk, 50)
    wl = v(dut.wlevel)                            # full: the room flags keep up to 3 words of margin
    assert DEPTH - 3 <= wl <= DEPTH, wl
    ovf1 = v(dut.ovf)
    assert ovf1 > 0
    n1 = len(tb.sent)
    k0 = len(tb.words)                            # read before the stall took effect
    tb.ready_p = 0.7
    await tb.drain()
    await tb.send(600, gap=(5, 30))               # resumes: next header flags the discontinuity
    tb.ready_p = 1.0
    await tb.drain()
    blocks, flat = check_stream(dut, tb.words, tb.sent)
    ovf = v(dut.ovf)
    assert len(flat) + ovf == len(tb.sent), (len(flat), ovf, len(tb.sent))
    # in order: the stream is a subsequence of what was sent
    it = iter([s[:3] for s in tb.sent])
    assert all(any(s == t for t in it) for s in flat), "stream is not an ordered subsequence of the input"
    dsc = [b for b in blocks if b["disc"]]
    assert len(dsc) == 2, [(b["seq"], b["disc"], b["dropped"]) for b in blocks]   # first block + after the drops
    assert dsc[1]["dropped"] == ovf, (dsc[1]["dropped"], ovf)
    # the block after the drop starts with the first sample sent after the FIFO had room
    start = sum(len(b["samples"]) for b in blocks[:blocks.index(dsc[1])])
    assert flat[start] == tb.sent[start + ovf][:3]
    assert all(len(b["samples"]) == BLK for b in blocks[blocks.index(dsc[1]):-1])
    # phase 1 delivered exactly the FIFO's capacity (RAM + the 2-word read buffer); the rest was counted
    assert ovf1 == ovf == n1 - sum(1 for w in tb.words[:k0 + wl + 2] if not w >> 63)
    dut._log.info("reader stalled: FIFO full at %d words, %d of %d samples dropped and counted, all others "
                  "delivered in order; next header: disc=1, dropped=%d", wl, ovf, len(tb.sent), dsc[1]["dropped"])
    dut.wclr.value = 1
    await RisingEdge(dut.wclk)
    dut.wclr.value = 0
    await ClockCycles(dut.wclk, 2)
    assert v(dut.ovf) == 0 and v(dut.wmax) == 0


@cocotb.test()
async def reset_and_flush(dut):
    random.seed(3)
    tb = Bench(dut)
    await tb.start()
    await tb.send(250)
    dut.wrst.value = 1                            # RX reset mid-block
    await ClockCycles(dut.wclk, 5)
    dut.wrst.value = 0
    await tb.send(100)
    await tb.drain()
    blocks, flat = check_stream(dut, tb.words, tb.sent)
    assert [len(b["samples"]) for b in blocks] == [192, 58, 100]
    assert [b["disc"] for b in blocks] == [1, 0, 1]
    assert [s[:3] for s in flat] == [s[:3] for s in tb.sent]
    # flush: stall the reader, write, flush from the read side -> empty, next words start at a header
    tb.ready_p = 0.0
    await tb.send(300)
    await ClockCycles(dut.rclk, 20)
    assert v(dut.rlevel) > 0
    await RisingEdge(dut.rclk)
    dut.rflush.value = 1
    await RisingEdge(dut.rclk)
    dut.rflush.value = 0
    await ClockCycles(dut.rclk, 5)
    await ReadOnly()
    assert v(dut.rlevel) == 0 and not v(dut.m_valid)
    await Timer(1, unit="ps")
    n = len(tb.words)
    tb.ready_p = 1.0
    await tb.send(200)
    await tb.drain()
    # the write side continues its block (16 + 176 samples, header, 24): the reader resyncs at the header
    assert tb.words[n] >> 63 == 0 and len(tb.words) - n == 201 and tb.words[n + 176] >> 63 == 1
    dut._log.info("write-side reset: block cut at 58 samples, next header disc=1; flush empties the FIFO")
