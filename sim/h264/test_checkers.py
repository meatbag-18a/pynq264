"""Phase 6b simulation checkers (rtl/h264/sim/): each rule is violated on
purpose by a broken producer and the checker must flag it (with the exact
error count, and not before the cycle it should); correct traffic with
random stalls (10k transfers / transactions / items) must raise nothing.

Inputs are driven on the falling edge; the checkers sample on the rising
edge; their counters are read on the next falling edge."""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge
from cocotb.types import LogicArray, Logic

N_LIVE = 20     # liveness_check N in checkers_tb
DEPTH = 4       # liveness_check DEPTH in checkers_tb
N_RAND = 10000


def v(s):
    return int(s.value)


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for s in (dut.valid, dut.ready, dut.data, dut.we, dut.req, dut.gnt, dut.done,
              dut.start, dut.fin, dut.busy, dut.progress):
        s.value = 0
    dut.rst.value = 1
    for _ in range(3):
        await FallingEdge(dut.clk)
    dut.rst.value = 0


async def cycles(dut, n=1):
    for _ in range(n):
        await FallingEdge(dut.clk)


def errs(dut):
    return {k: v(getattr(dut, k + "_n_err")) for k in ("vr", "po", "wo", "lv")}


def only(dut, **want):
    """Error counts of all checkers; those not named must be 0."""
    got = errs(dut)
    exp = {k: want.get(k, 0) for k in got}
    assert got == exp, f"error counts {got}, expected {exp}"
    for k, n in exp.items():
        assert v(getattr(dut, k + "_error")) == (n > 0)


# ---------------------------------------------------------------- valid/ready

@cocotb.test()
async def vr_random_ok(dut):
    """10k transfers, random producer bubbles and consumer stalls, data X
    while not valid: no flag; transfer count and data order match."""
    await setup(dut)
    rng = random.Random(1)
    nxt = 0
    pend = None             # word on the bus, held until transferred
    rdy = 0
    got = []
    while len(got) < N_RAND:
        await FallingEdge(dut.clk)
        if pend is not None and rdy:            # what was driven last cycle transferred
            got.append(pend)
            pend = None
        if pend is None and rng.random() < 0.7:
            pend = nxt & 0xFFFF
            nxt += 1
        if pend is None:
            dut.valid.value = 0
            dut.data.value = LogicArray("X" * 16) if rng.random() < 0.3 else rng.getrandbits(16)
        else:
            dut.valid.value = 1
            dut.data.value = pend
        rdy = int(rng.random() < 0.55)
        dut.ready.value = rdy
    dut.valid.value = 0
    await cycles(dut, 2)
    assert got == [i & 0xFFFF for i in range(N_RAND)]
    assert v(dut.vr_n_xfer) == N_RAND, v(dut.vr_n_xfer)
    only(dut)
    dut._log.info("vr: %d transfers, 0 errors", N_RAND)


@cocotb.test()
async def vr_drop_valid(dut):
    """valid dropped while stalled: flagged on the edge that sees it."""
    await setup(dut)
    dut.valid.value = 1
    dut.data.value = 0x1234
    await cycles(dut, 3)                     # stalled 3 cycles: legal
    only(dut)
    dut.valid.value = 0
    await cycles(dut)
    only(dut, vr=1)
    await cycles(dut, 5)
    only(dut, vr=1)


@cocotb.test()
async def vr_data_change(dut):
    """data changed while stalled: flagged once."""
    await setup(dut)
    dut.valid.value = 1
    dut.data.value = 0x1234
    await cycles(dut, 2)
    dut.data.value = 0x1235
    await cycles(dut)
    only(dut, vr=1)
    dut.ready.value = 1                      # the new word then transfers fine
    await cycles(dut)
    dut.valid.value = 0
    dut.ready.value = 0
    await cycles(dut, 3)
    only(dut, vr=1)
    assert v(dut.vr_n_xfer) == 1


@cocotb.test()
async def vr_change_after_transfer_ok(dut):
    """Back-to-back transfers with data changing every cycle, and valid
    dropping right after a transfer: legal."""
    await setup(dut)
    dut.ready.value = 1
    for i in range(10):
        dut.valid.value = 1
        dut.data.value = i
        await cycles(dut)
    dut.valid.value = 0
    await cycles(dut, 2)
    only(dut)
    assert v(dut.vr_n_xfer) == 10


@cocotb.test()
async def vr_x(dut):
    """X on valid, on ready, and on data while valid: each flagged."""
    await setup(dut)
    dut.valid.value = Logic("X")
    await cycles(dut)
    only(dut, vr=1)
    dut.valid.value = 0
    dut.ready.value = Logic("Z")
    await cycles(dut)
    only(dut, vr=2)
    dut.ready.value = 1
    dut.valid.value = 1
    dut.data.value = LogicArray("0000X00000000000")
    await cycles(dut)
    only(dut, vr=3)
    dut.valid.value = 0
    await cycles(dut, 3)
    only(dut, vr=3)


# ---------------------------------------------------------------- shared port

@cocotb.test()
async def port_random_ok(dut):
    """10k arbitrated transactions (1-6 cycles, random requesters, gaps,
    owner writing on random cycles): no flag."""
    await setup(dut)
    rng = random.Random(2)
    owner, left, txns = None, 0, 0
    while txns < N_RAND:
        await FallingEdge(dut.clk)
        req = rng.getrandbits(4)
        if owner is None and req and rng.random() < 0.8:
            owner = rng.choice([i for i in range(4) if req >> i & 1])
            left = rng.randint(1, 6)
        if owner is None:
            dut.req.value = req
            dut.gnt.value = dut.we.value = dut.done.value = 0
            continue
        dut.req.value = req
        dut.gnt.value = 1 << owner
        dut.we.value = (1 << owner) if rng.random() < 0.6 else 0
        left -= 1
        dut.done.value = (1 << owner) if left == 0 else 0
        if left == 0:
            owner = None
            txns += 1
    await FallingEdge(dut.clk)
    dut.req.value = dut.gnt.value = dut.we.value = dut.done.value = 0
    await cycles(dut, 2)
    assert v(dut.po_n_txn) == N_RAND, v(dut.po_n_txn)
    only(dut)
    dut._log.info("port: %d transactions, 0 errors", N_RAND)


@cocotb.test()
async def port_two_writers(dut):
    """Two write enables in one cycle: flagged (writers-only checker counts
    exactly that; the grant checker also sees a write without grant)."""
    await setup(dut)
    dut.we.value = 0b0001
    await cycles(dut)
    dut.we.value = 0b0100
    await cycles(dut)
    dut.we.value = 0
    await cycles(dut)
    assert v(dut.wo_n_err) == 0
    dut.we.value = 0b0101
    await cycles(dut)
    dut.we.value = 0
    await cycles(dut, 2)
    assert v(dut.wo_n_err) == 1 and v(dut.wo_error) == 1
    assert v(dut.vr_n_err) == 0 and v(dut.lv_n_err) == 0


async def txn(dut, i, n, req=None):
    """A clean n-cycle transaction for writer i."""
    for k in range(n):
        dut.req.value = (1 << i) if req is None else req
        dut.gnt.value = 1 << i
        dut.we.value = 1 << i
        dut.done.value = (1 << i) if k == n - 1 else 0
        await cycles(dut)
    dut.req.value = dut.gnt.value = dut.we.value = dut.done.value = 0


@cocotb.test()
async def port_grant_non_requester(dut):
    """Grant to a writer that is not requesting: flagged once."""
    await setup(dut)
    await txn(dut, 2, 3)
    only(dut)
    await txn(dut, 1, 3, req=0b0001)
    await cycles(dut)
    only(dut, po=1)
    assert v(dut.po_n_txn) == 2


@cocotb.test()
async def port_grant_moved(dut):
    """Grant moved to another writer before done: flagged once."""
    await setup(dut)
    dut.req.value = 0b0011
    dut.gnt.value = 0b0001
    await cycles(dut, 2)
    only(dut)
    dut.gnt.value = 0b0010
    await cycles(dut)
    only(dut, po=1)
    dut.done.value = 0b0010
    await cycles(dut)
    dut.req.value = dut.gnt.value = dut.done.value = 0
    await cycles(dut, 2)
    only(dut, po=1)


@cocotb.test()
async def port_grant_dropped(dut):
    """Grant withdrawn before the end pulse: flagged once."""
    await setup(dut)
    dut.req.value = 0b1000
    dut.gnt.value = 0b1000
    await cycles(dut, 3)
    dut.gnt.value = 0
    await cycles(dut, 3)
    only(dut, po=1)


@cocotb.test()
async def port_write_without_grant(dut):
    """Non-owner writes during another's grant; done from a non-owner:
    each flagged."""
    await setup(dut)
    dut.req.value = 0b0001
    dut.gnt.value = 0b0001
    dut.we.value = 0b0100
    await cycles(dut)
    only(dut, po=1)
    dut.we.value = 0
    dut.done.value = 0b0010
    await cycles(dut)
    only(dut, po=2)
    dut.done.value = 0b0001
    await cycles(dut)
    dut.req.value = dut.gnt.value = dut.done.value = 0
    await cycles(dut, 2)
    only(dut, po=2)
    assert v(dut.po_n_txn) == 1


# ---------------------------------------------------------------- liveness

@cocotb.test()
async def live_random_ok(dut):
    """10k items, up to DEPTH open, in-order dones at latency 0..N (zero-
    latency items included), plus busy/progress with gaps up to N: no flag."""
    await setup(dut)
    rng = random.Random(3)
    q = []                  # done cycle of each open item
    last = -1
    started = 0
    gap = 0
    cyc = 0
    while started < N_RAND or q:
        await FallingEdge(dut.clk)
        head_done = bool(q) and q[0] == cyc
        st = 0
        if started < N_RAND and len(q) - head_done < DEPTH and rng.random() < 0.3:
            at = max(cyc + rng.choice([0, 0, rng.randint(0, N_LIVE), N_LIVE]), last + 1)
            if at <= cyc + N_LIVE:
                q.append(at)
                last = at
                st = 1
                started += 1
        fin = int(bool(q) and q[0] == cyc)
        if fin:
            q.pop(0)
        dut.start.value = st
        dut.fin.value = fin
        # busy/progress: progress at most every N+1 cycles while busy
        busy = int(rng.random() < 0.9)
        prog = 0
        if busy:
            prog = int(gap == N_LIVE or rng.random() < 0.05)
            gap = 0 if prog else gap + 1
        else:
            gap = 0
        dut.busy.value = busy
        dut.progress.value = prog
        cyc += 1
    await FallingEdge(dut.clk)                # let the edge sample the last done
    dut.start.value = dut.fin.value = dut.busy.value = dut.progress.value = 0
    await cycles(dut, 2)
    assert v(dut.lv_n_done) == N_RAND, v(dut.lv_n_done)
    assert v(dut.lv_open) == 0
    assert v(dut.lv_max_lat) == N_LIVE, v(dut.lv_max_lat)
    only(dut)
    dut._log.info("live: %d items, max latency %d, 0 errors", N_RAND, v(dut.lv_max_lat))


@cocotb.test()
async def live_stuck_mb(dut):
    """An MB that never finishes: no flag for N cycles, flagged on the
    (N+1)th, reported only once."""
    await setup(dut)
    dut.start.value = 1
    await cycles(dut)
    dut.start.value = 0
    await cycles(dut, N_LIVE)                 # N edges after the start edge
    only(dut)
    await cycles(dut)
    only(dut, lv=1)
    await cycles(dut, 100)
    only(dut, lv=1)
    assert v(dut.lv_open) == 1


@cocotb.test()
async def live_late_vs_on_time(dut):
    """done exactly N cycles after start passes; N+1 is flagged."""
    await setup(dut)
    for lat, want in ((N_LIVE, 0), (N_LIVE + 1, 1)):
        dut.start.value = 1
        await cycles(dut)
        dut.start.value = 0
        await cycles(dut, lat - 1)
        dut.fin.value = 1
        await cycles(dut)
        dut.fin.value = 0
        await cycles(dut, 2)
        only(dut, lv=want)
    assert v(dut.lv_n_done) == 2 and v(dut.lv_open) == 0


@cocotb.test()
async def live_second_of_two_stuck(dut):
    """Two MBs in flight; the first finishes, the second never does: flagged
    on the (N+1)th edge after its own start, not the first one's."""
    await setup(dut)
    dut.start.value = 1                       # item A at edge e0
    await cycles(dut)
    dut.start.value = 0
    await cycles(dut, 2)
    dut.start.value = 1                       # item B at edge e0+3
    await cycles(dut)
    dut.start.value = 0
    await cycles(dut)
    dut.fin.value = 1                         # A done at edge e0+5
    await cycles(dut)
    dut.fin.value = 0
    await cycles(dut, N_LIVE - 2)             # B's N-th edge after its start
    only(dut)
    await cycles(dut)
    only(dut, lv=1)
    assert v(dut.lv_open) == 1 and v(dut.lv_n_done) == 1


@cocotb.test()
async def live_done_without_start_and_overflow(dut):
    """done with nothing open; DEPTH+1 items open: each flagged once."""
    await setup(dut)
    dut.fin.value = 1
    await cycles(dut)
    dut.fin.value = 0
    await cycles(dut)
    only(dut, lv=1)
    dut.start.value = 1
    await cycles(dut, DEPTH)
    only(dut, lv=1)
    await cycles(dut)                         # DEPTH+1th start
    dut.start.value = 0
    await cycles(dut)
    only(dut, lv=2)
    assert v(dut.lv_open) == DEPTH


@cocotb.test()
async def live_no_progress(dut):
    """busy with no progress pulse: N cycles pass, N+1 flagged once; progress
    re-arms the check."""
    await setup(dut)
    dut.busy.value = 1
    await cycles(dut, N_LIVE)
    only(dut)
    await cycles(dut)
    only(dut, lv=1)
    await cycles(dut, 50)
    only(dut, lv=1)
    dut.progress.value = 1
    await cycles(dut)
    dut.progress.value = 0
    await cycles(dut, N_LIVE)
    only(dut, lv=1)
    await cycles(dut)
    only(dut, lv=2)
    dut.busy.value = 0
    await cycles(dut, 2 * N_LIVE)
    only(dut, lv=2)
