"""cap_audio (Phase 5 capture engine): aud_fifo stream -> DDR ring over an AXI3 HP slave model,
index FIFO and registers over a GP0 master model. Every test checks the ring contents
word for word against the input stream and the index entries field by field."""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer

from axi_models import Gp0Master, HpSlave
from capdrv import *  # noqa: F401,F403

BASE = 0x0A000000


async def setup(dut, seed, aw_stall=0.3, w_stall=0.3, b_delay=(0, 30), gap=0.3):
    rng = random.Random(seed)
    cocotb.start_soon(Clock(dut.aclk, 10, unit="ns").start())
    dut.pts_now.value = 0
    dut.aresetn.value = 0
    gp = Gp0Master(dut, dut.aclk, rng=random.Random(seed + 1))
    hp = HpSlave(dut, dut.aclk, rng=random.Random(seed + 2), aw_stall=aw_stall, w_stall=w_stall, b_delay=b_delay)
    drv = StreamDriver(dut, dut.aclk, random.Random(seed + 3), gap=gap)
    for _ in range(5):
        await RisingEdge(dut.aclk)
    dut.aresetn.value = 1
    for _ in range(3):
        await RisingEdge(dut.aclk)
    assert await gp.read(MAGIC) == MAGIC_VAL
    return rng, gp, hp, drv


async def wait_until(dut, cond, limit=2_000_000, what=""):
    for _ in range(limit):
        if cond():
            return
        await RisingEdge(dut.aclk)
    raise AssertionError(f"timeout waiting for {what}")


async def configure(gp, base=BASE, size=1 << 20, ctrl=CTRL_EN):
    await gp.write(CTRL, 0)
    await gp.write(RING_BASE, base)
    await gp.write(RING_SIZE, size)
    await gp.write(CTRL, CTRL_RESET)
    while (await gp.read(STATUS)) & ST_RST_BUSY:
        pass
    await gp.write(CTRL, ctrl)


async def run_stream(dut, gp, hp, drv, blocks, cons, settle=3000):
    for b in blocks:
        drv.push(b)
    total = sum(len(b) for b in blocks)
    stop = [False]
    t = cocotb.start_soon(cons.run(lambda: stop[0]))
    await wait_until(dut, lambda: drv.sent == total, what="stream sent")
    # let the last bursts and entries through
    for _ in range(settle):
        await RisingEdge(dut.aclk)
    await wait_until(dut, hp.idle, what="HP idle")
    for _ in range(settle):
        await RisingEdge(dut.aclk)
    stop[0] = True
    await t
    # the last block stays open until the next header (or a full block): close it
    await gp.write(CTRL, 0)
    await wait_until(dut, hp.idle, what="HP idle after disable")
    for _ in range(200):
        await RisingEdge(dut.aclk)
    while await cons.take_one():
        pass


@cocotb.test()
async def registers_and_defaults(dut):
    """Magic, version, reset defaults, RW registers, ring base alignment, RD_PTR alignment."""
    rng, gp, hp, drv = await setup(dut, 10)
    v = await gp.read(VERSION)
    assert v & 0xFFFF == 1 and (v >> 16) & 0xFF == int(dut.IDX_AW.value), hex(v)
    assert await gp.read(RING_BASE) == BASE
    assert await gp.read(RING_SIZE) == 1 << 20
    assert await gp.read(CTRL) == 0x00030000          # AWCACHE 3, AWPROT 0, disabled
    assert await gp.read(STATUS) == 0
    await gp.write(RING_BASE, 0x12345FFF)
    assert await gp.read(RING_BASE) == 0x12345000
    await gp.write(RD_PTR, 0x1007)
    assert await gp.read(RD_PTR) == 0x1000
    await gp.write(CTRL, CTRL_EN | CTRL_IRQ_EN | (0xF << 16) | (5 << 20))
    assert await gp.read(CTRL) == CTRL_EN | CTRL_IRQ_EN | (0xF << 16) | (5 << 20)
    assert await gp.read(STATUS) & ST_ACTIVE
    # aliasing: the 256-byte window repeats
    assert await gp.read(0x100 + MAGIC) == MAGIC_VAL
    # PTS now: reading the low word latches bit 32 for the high word
    dut.pts_now.value = (1 << 32) | 0x12345678
    await RisingEdge(dut.aclk)
    assert await gp.read(PTS_LO) == 0x12345678
    dut.pts_now.value = 0x00000042
    await RisingEdge(dut.aclk)
    assert await gp.read(PTS_HI) == 1                 # latched with the low word
    assert await gp.read(PTS_LO) == 0x42 and await gp.read(PTS_HI) == 0


@cocotb.test()
async def stream_exact(dut):
    """60 blocks (full and early-ended), random stream gaps and HP0 stalls/B latency: every
    block delivered in order, ring bytes exact, entries exact, WR_PTR, BLOCKS, IRQ."""
    rng, gp, hp, drv = await setup(dut, 20)
    await configure(gp, ctrl=CTRL_EN | CTRL_IRQ_EN)
    assert int(dut.irq.value) == 0
    blocks = make_blocks(rng, 60, first_pts=1000)
    cons = Consumer(gp, hp, BASE)
    # first check the IRQ before the consumer runs
    for b in blocks[:3]:
        drv.push(b)
    await wait_until(dut, lambda: int(dut.irq.value) == 1, what="irq")
    await run_stream(dut, gp, hp, drv, blocks[3:], cons)
    got = check_entries(cons.entries, blocks)
    assert got == list(range(60)), got
    assert cons.entries[0]["disc"] and cons.entries[0]["drop"] == 0
    assert await gp.read(WR_PTR) == cons.rd
    assert await gp.read(BLOCKS) == 60
    assert await gp.read(DROP_RING) == 0 and await gp.read(DROP_IDX) == 0 and await gp.read(SKIP_WORDS) == 0
    assert await gp.read(FILL) == 0
    assert await gp.read(IN_WORDS) == sum(len(b) for b in blocks)
    assert int(dut.irq.value) == 0
    # every burst stayed inside a 128-byte line (so never crosses 4 KiB); count bursts
    for a, n in hp.bursts:
        assert (a % 128) + 8 * n <= 128, (hex(a), n)
    dut._log.info(f"{len(hp.bursts)} bursts, {hp.beats} beats, "
                  f"{sum(1 for a, n in hp.bursts if n == 16)} of 16 beats")


async def _full_block_flush(dut, seed, lengths):
    rng, gp, hp, drv = await setup(dut, seed, aw_stall=0.0, w_stall=0.0, b_delay=(0, 4), gap=0.7)
    await configure(gp)
    blocks = make_blocks(rng, len(lengths), first_pts=7000 + seed, lengths=lengths)
    cons = Consumer(gp, hp, BASE)
    stop = [False]
    t = cocotb.start_soon(cons.run(lambda: stop[0]))
    for b in blocks:
        drv.push(b)
    await wait_until(dut, lambda: drv.sent == sum(len(b) for b in blocks), what="stream sent")
    # the full (last) block closes by itself: its entry must arrive with the input idle
    await wait_until(dut, lambda: len(cons.entries) == len(blocks), limit=20000,
                     what="entry of the full block with the input idle")
    stop[0] = True
    await t
    assert check_entries(cons.entries, blocks) == list(range(len(blocks)))
    assert await gp.read(WR_PTR) == 8 * sum(len(b) for b in blocks)
    assert all((a % 128) + 8 * n <= 128 for a, n in hp.bursts)


@cocotb.test()
async def full_block_flush(dut):
    """A full block (BLK samples, 193 words = 12 * 16 + 1) at ring offset 0, then no more
    input: its last word is the only one not covered by a burst when the block closes, and
    the close must flush it by itself (no following header, no disable). Ring data, entry,
    WR_PTR exact. Guards cap_audio's flush count fl at a full block's close (e5b22ed)."""
    await _full_block_flush(dut, 40, [192])


@cocotb.test()
async def full_block_flush_after(dut):
    """As full_block_flush, the full block after a 16-word block (it starts on a 128-byte
    line, so it again ends one word past one)."""
    await _full_block_flush(dut, 41, [15, 192])


@cocotb.test()
async def back_to_back(dut):
    """Stream at one word per clock (s_ready back-pressure from the data FIFO under HP0
    stalls): nothing lost or reordered."""
    rng, gp, hp, drv = await setup(dut, 30, aw_stall=0.5, w_stall=0.5, b_delay=(5, 60), gap=0.0)
    await configure(gp)
    blocks = make_blocks(rng, 40, first_pts=5000)
    cons = Consumer(gp, hp, BASE)
    await run_stream(dut, gp, hp, drv, blocks, cons)
    assert check_entries(cons.entries, blocks) == list(range(40))


@cocotb.test()
async def ring_wrap(dut):
    """4 KiB ring (the minimum: 2.6 blocks), consumer keeping up: >20 wraps, every block exact
    across the wrap, offsets follow RD_PTR."""
    rng, gp, hp, drv = await setup(dut, 40, gap=0.1)
    base = 0x1F000000
    await configure(gp, base=base, size=4096)
    blocks = make_blocks(rng, 80, first_pts=9000)
    cons = Consumer(gp, hp, base, size=4096)
    await run_stream(dut, gp, hp, drv, blocks, cons)
    got = check_entries(cons.entries, blocks)
    wraps = cons.rd // 4096
    dut._log.info(f"{len(got)}/80 blocks delivered, {wraps} wraps, "
                  f"dropped ring {await gp.read(DROP_RING)}")
    assert wraps >= 20
    assert all(base <= a < base + 4096 for a, n in hp.bursts)
    # the consumer runs concurrently over GP0; with a 4 KiB ring some blocks may be dropped
    # when it falls behind: they must be accounted for exactly (check_entries) and counted
    assert await gp.read(DROP_RING) == 80 - len(got)


@cocotb.test()
async def full_ring_drops(dut):
    """Consumer stops: the ring fills, whole blocks are dropped (never overwriting unreleased
    data), counted; after release, the next entry carries disc + the dropped count. Also a
    run of > 255 dropped blocks saturates the count."""
    rng, gp, hp, drv = await setup(dut, 50)
    size = 16384
    await configure(gp, size=size)
    blocks = make_blocks(rng, 30, first_pts=100, lengths=[192])     # 1544 bytes each
    cons = Consumer(gp, hp, BASE, size=size)
    for b in blocks:
        drv.push(b)
    await wait_until(dut, lambda: drv.sent == sum(len(b) for b in blocks), what="sent")
    await wait_until(dut, hp.idle, what="idle")
    for _ in range(200):
        await RisingEdge(dut.aclk)
    st = await gp.read(STATUS)
    n_in = st >> 16
    # room for a max block (1560 B with margin) is needed at each header: 16384 B take 10 blocks
    assert n_in == 10, n_in
    assert await gp.read(DROP_RING) == 20
    assert await gp.read(FILL) == 10 * 1544
    # unreleased data intact: nothing written past the 10 blocks
    assert hp.beats == 10 * 193
    # read all, releasing as we go; then more blocks: first one flagged
    while await cons.take_one():
        pass
    more = make_blocks(rng, 300, first_pts=200, lengths=[0])         # header-only blocks
    more2 = make_blocks(rng, 5, first_pts=600, lengths=[192])
    cons.hold = True
    # fill again without releasing: 300 tiny blocks fit, so stop releasing and use a
    # 2-block ring to force > 255 drops
    await gp.write(CTRL, 0)
    await configure(gp, size=4096)
    cons.rd = 0
    cons.size = 4096
    big = make_blocks(rng, 3, first_pts=700, lengths=[192])
    for b in big + more + more2:
        drv.push(b)
    total = sum(len(b) for b in big + more + more2)
    await wait_until(dut, drv.empty, what="sent 2")
    await wait_until(dut, hp.idle, what="idle 2")
    for _ in range(200):
        await RisingEdge(dut.aclk)
    assert (await gp.read(STATUS)) >> 16 == 2          # 4096 B: two max blocks
    assert await gp.read(DROP_RING) == 1 + 300 + 5
    e1 = await cons.take_one()
    e2 = await cons.take_one()
    # release: now new blocks are accepted, the next one carries drop = 255 (saturated)
    last = make_blocks(rng, 2, first_pts=800, lengths=[10])
    for b in last:
        drv.push(b)
    await wait_until(dut, drv.empty, what="sent 3")
    await gp.write(CTRL, 0)                      # the last block stays open until disabled
    await wait_until(dut, hp.idle, what="idle 3")
    for _ in range(200):
        await RisingEdge(dut.aclk)
    e3 = await cons.take_one()
    e4 = await cons.take_one()
    allb = big + more + more2 + last
    check_entries([e1, e2], allb)
    assert e3["hdr"] == last[0][0] and e3["words"] == last[0]
    assert e3["disc"] and e3["drop"] == 255, (e3["disc"], e3["drop"])
    assert e4["hdr"] == last[1][0] and not e4["disc"] and e4["drop"] == 0
    assert e1["off"] == 0 and e2["off"] == 1544 and e3["off"] == 3088 % 4096


@cocotb.test()
async def index_overflow(dut):
    """Index FIFO full (consumer never pops): blocks are dropped whole and counted in DROP_IDX,
    never lost after their data is written; the entries that are in are exact."""
    rng, gp, hp, drv = await setup(dut, 60, gap=0.5, b_delay=(0, 10))
    await configure(gp)
    depth = 1 << int(dut.IDX_AW.value)
    n = depth + 40
    blocks = make_blocks(rng, n, first_pts=20000, lengths=[0, 1, 2])
    for b in blocks:
        drv.push(b)
    total = sum(len(b) for b in blocks)
    await wait_until(dut, lambda: drv.sent == total, what="sent")
    await wait_until(dut, hp.idle, what="idle")
    for _ in range(200):
        await RisingEdge(dut.aclk)
    st = await gp.read(STATUS)
    assert st >> 16 == depth, (st >> 16, depth)
    assert await gp.read(DROP_IDX) == n - depth
    assert await gp.read(DROP_RING) == 0
    cons = Consumer(gp, hp, BASE)
    while await cons.take_one():
        pass
    assert check_entries(cons.entries, blocks) == list(range(depth))
    # space again: the next block is flagged with the drops
    nb = make_blocks(rng, 1, first_pts=90000, lengths=[3])
    drv.push(nb[0])
    await wait_until(dut, drv.empty, what="sent 2")
    await gp.write(CTRL, 0)                      # the last block stays open until disabled
    await wait_until(dut, hp.idle, what="idle 2")
    for _ in range(100):
        await RisingEdge(dut.aclk)
    e = await cons.take_one()
    assert e["hdr"] == nb[0][0] and e["disc"] and e["drop"] == min(n - depth, 255)


@cocotb.test()
async def write_errors(dut):
    """SLVERR/DECERR on chosen bursts: AXI_ERR counted, STATUS sticky bit, the entry committed
    next carries the error flag; the stream keeps going."""
    rng, gp, hp, drv = await setup(dut, 70)
    await configure(gp)
    hp.err_bursts = {5: 2, 40: 3}
    blocks = make_blocks(rng, 12, first_pts=300, lengths=[192])
    cons = Consumer(gp, hp, BASE)
    for b in blocks:
        drv.push(b)
    total = sum(len(b) for b in blocks)
    await wait_until(dut, lambda: drv.sent == total, what="sent")
    await wait_until(dut, hp.idle, what="idle")
    for _ in range(300):
        await RisingEdge(dut.aclk)
    while await cons.take_one():
        pass
    assert len(cons.entries) == 12
    assert await gp.read(AXI_ERR) == 2
    assert (await gp.read(STATUS)) & ST_AXI_ERR
    # flagged = exactly the blocks overlapping a failed burst; all others exact
    bad = set()
    for k in hp.err_bursts:
        a, n = hp.bursts[k]
        w0 = (a - BASE) // 8
        for w in range(w0, w0 + n):
            bad.add(w // 193)
    errs = [k for k, e in enumerate(cons.entries) if e["err"]]
    assert errs == sorted(bad), (errs, sorted(bad))
    for k, e in enumerate(cons.entries):
        assert e["hdr"] == blocks[k][0] or k in bad
        assert e["len"] == 193
        if k not in bad:
            assert e["words"] == blocks[k]
    # soft reset clears the sticky bit and counters
    await gp.write(CTRL, CTRL_RESET)
    while (await gp.read(STATUS)) & ST_RST_BUSY:
        pass
    assert (await gp.read(STATUS)) & ST_AXI_ERR == 0 and await gp.read(AXI_ERR) == 0


@cocotb.test()
async def reset_and_disable(dut):
    """Soft reset mid-stream with bursts outstanding (waits for AXI idle, then clears
    pointers/FIFOs/counters; never a broken AXI transaction), disable mid-block (the open
    block is closed and committed truncated), words outside blocks skipped and counted,
    discontinuity on the first block after a restart."""
    rng, gp, hp, drv = await setup(dut, 80, aw_stall=0.6, w_stall=0.6, b_delay=(20, 80), gap=0.0)
    await configure(gp)
    blocks = make_blocks(rng, 6, first_pts=400, lengths=[192])
    for b in blocks:
        drv.push(b)
    await wait_until(dut, lambda: drv.sent >= 500, what="partway")
    await gp.write(CTRL, CTRL_RESET | CTRL_EN)
    saw_busy = False
    while True:
        st = await gp.read(STATUS)
        if st & ST_RST_BUSY:
            saw_busy = True
            assert not st & ST_ACTIVE
        else:
            break
    assert saw_busy
    assert await gp.read(WR_PTR) == 0 and await gp.read(RD_PTR) == 0 and await gp.read(BLOCKS) == 0
    assert (await gp.read(STATUS)) >> 16 == 0
    total = sum(len(b) for b in blocks)
    await wait_until(dut, lambda: drv.sent == total, what="rest sent")
    await wait_until(dut, hp.idle, what="idle")
    for _ in range(300):
        await RisingEdge(dut.aclk)
    cons = Consumer(gp, hp, BASE)
    while await cons.take_one():
        pass
    # after the reset: the remainder of the cut block was skipped, then whole blocks follow
    assert cons.entries, "nothing after reset"
    first = cons.entries[0]
    assert first["off"] == 0 and first["disc"]
    k0 = check_entries(cons.entries, blocks)[0]
    assert await gp.read(SKIP_WORDS) > 0 or k0 == 0

    # disable mid-block: truncated entry, then restart flagged
    more = make_blocks(rng, 3, first_pts=500, lengths=[192])
    drv.push(more[0][:100])
    await wait_until(dut, lambda: drv.empty(), what="partial sent")
    await wait_until(dut, hp.idle, what="idle 2")
    await gp.write(CTRL, 0)                       # disable: block of 100 words closes
    drv.push(more[0][100:])                       # discarded while disabled
    await wait_until(dut, lambda: drv.empty(), what="discard")
    await gp.write(CTRL, CTRL_EN)
    drv.push(more[1] + more[2])
    await wait_until(dut, lambda: drv.empty(), what="more sent")
    await wait_until(dut, hp.idle, what="idle 3")
    for _ in range(300):
        await RisingEdge(dut.aclk)
    n0 = len(cons.entries)
    while await cons.take_one():
        pass
    tail = cons.entries[n0:]
    assert len(tail) == 3, len(tail)
    assert tail[0]["hdr"] == more[0][0] and tail[0]["len"] == 100 and tail[0]["words"] == more[0][:100]
    assert tail[1]["hdr"] == more[1][0] and tail[1]["disc"] and tail[1]["words"] == more[1]
    assert tail[2]["words"] == more[2] and not tail[2]["disc"]

    # oversize block (more than BLK samples) and samples before any header
    skip0 = await gp.read(SKIP_WORDS)
    over = make_blocks(rng, 2, first_pts=600, lengths=[195])
    drv.push([sample(1, 2), sample(3, 4)] + over[0] + over[1][:50])
    await wait_until(dut, lambda: drv.empty(), what="over sent")
    await gp.write(CTRL, 0)
    await wait_until(dut, hp.idle, what="idle 4")
    for _ in range(300):
        await RisingEdge(dut.aclk)
    n1 = len(cons.entries)
    while await cons.take_one():
        pass
    tail = cons.entries[n1:]
    assert await gp.read(SKIP_WORDS) - skip0 == 2 + 3     # 2 before the header, 3 beyond 193 words
    assert len(tail) == 2
    assert tail[0]["len"] == 193 and tail[0]["words"] == over[0][:193]
    assert tail[1]["disc"] and tail[1]["words"] == over[1][:50]
