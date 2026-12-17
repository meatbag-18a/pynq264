"""cocotb bench of rtl/h264/h264_cavlc.v (Phase 6b R1, S3 CAVLC engine, K = 4).

Reference: the independent CAVLC model sim/hardh264/cocotb/cavlc_model.py
(through sim/h264/models/bitstream.py). Every block's output words are
concatenated and compared bit for bit with the model; words are split at
out_last.

Stimulus (HH-1 lessons): all three kinds (16 coefficients, 15 AC with
junk in the ignored DC slot, chroma DC), every nC class (0-1, 2-3, 4-7,
>= 8, -1), all-zero blocks, single trailing +-1, 3+ trailing ones, long
zero runs followed by short dense blocks, full blocks, max-magnitude
levels (level_prefix 14/15 escapes, suffixLength escalation 0..6).
Random input bubbles and random output back-pressure; one coroutine
drives on the falling edge and checks, after the signals settle, what
transfers the next rising edge will make. The in-RTL checkers
(vr_check on both ports, liveness) must report 0 errors.

Test slmap: the composed suffixLength maps (stage Q) end to end: every
start suffixLength 0..6 of a token times every magnitude class of its 1..4
levels (classes split at the thresholds 3 << (s - 1)), ~11k blocks.
Test ltedge: levelCodes at limit(sl) - 1 and limit(sl) on every lane and
suffixLength (W's levelCode class, U's compare), ~3k blocks.

Broken-variant self-test (must FAIL): build with the DUT parameter BUG=1
(suffixLength escalation capped at 3), BUG=2 (a stalled coeff_token
word is overwritten by the next token), ... BUG=6 (lane 3 gets lane 2's
suffixLength), BUG=7 (the second pass of a big token, a level
pair over 32 bits, loses lane 3), BUG=8 (levelCode limit 30 taken
as 32), e.g. with
sim/h264/run_variant.py cavlc BUG=1. CAVLC_BLOCKS sets the block count.
"""
import itertools
import os
import random
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly

sys.path.insert(0, str(Path(__file__).resolve().parent / "models"))
from bitstream import encode_block, ZIGZAG  # noqa: E402

N_BLOCKS = int(os.environ.get("CAVLC_BLOCKS", "100000"))
NC_CHOICES = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 12, 16]


def v(s):
    return int(s.value)


def codable(levels, nc):
    try:
        encode_block(levels, nc)
        return True
    except AssertionError:
        return False


class BlockGen:
    """Adversarial block generator (scan-order levels)."""

    def __init__(self, rng):
        self.r = rng
        self.prev_long_run = False

    def mag(self):
        r = self.r.random()
        if r < 0.5:
            return 1
        if r < 0.75:
            return self.r.randint(2, 3)
        if r < 0.88:
            return self.r.randint(4, 15)
        if r < 0.95:
            return self.r.randint(16, 100)
        return self.r.randint(100, 2063)

    def levels(self, n):
        r = self.r
        out = [0] * n
        shape = r.randrange(11)
        if self.prev_long_run and r.random() < 0.5:
            shape = 5                               # short dense block after a long run
        self.prev_long_run = False
        sgn = lambda: r.choice((1, -1))
        if shape == 0:
            pass                                    # all zero
        elif shape == 1:                            # single trailing +-1
            out[r.randrange(n)] = sgn()
        elif shape == 2:                            # >= 3 trailing ones then larger
            k = r.randint(3, n)
            pos = sorted(r.sample(range(n), k), reverse=True)
            for i, p in enumerate(pos):
                out[p] = sgn() * (1 if i < 3 or r.random() < 0.3 else self.mag())
        elif shape == 3:                            # long zero runs (>= 8 when possible)
            k = r.randint(1, 3)
            pos = r.sample(range(n), k)
            for p in pos:
                out[p] = sgn() * self.mag()
            out[n - 1] = sgn() * self.mag() if r.random() < 0.5 else out[n - 1]
            self.prev_long_run = True
        elif shape == 4:                            # full block
            for i in range(n):
                out[i] = sgn() * self.mag()
        elif shape == 5:                            # short dense at low frequencies
            for i in range(r.randint(1, min(n, 6))):
                out[i] = sgn() * self.mag()
        elif shape == 6:                            # escalating magnitudes: suffixLength 0..6
            k = r.randint(4, n)
            pos = sorted(r.sample(range(n), k), reverse=True)
            m = 2
            for p in pos:
                out[p] = sgn() * min(m + r.randint(0, m), 2063)
                m = m * 2 + 1
        elif shape == 7:                            # escapes at suffixLength 0 (levelCode 14..29, >= 30)
            k = r.randint(1, 4)
            for p in r.sample(range(n), k):
                out[p] = sgn() * r.choice((8, 9, 15, 16, 17, 30, 500, 2063))
        elif shape == 8:                            # many coefficients, TotalCoeff > 10
            k = r.randint(11, n) if n > 10 else n
            for p in r.sample(range(n), k):
                out[p] = sgn() * (1 if r.random() < 0.4 else self.mag())
        else:                                       # random density
            p = r.random()
            for i in range(n):
                if r.random() < p:
                    out[i] = sgn() * self.mag()
        return out

    def block(self):
        r = self.r
        kind = r.choices((0, 1, 2), weights=(5, 3, 2))[0]
        n = (16, 15, 4)[kind]
        nc = -1 if kind == 2 else r.choice(NC_CHOICES)
        while True:
            lv = self.levels(n)
            if codable(lv, nc):
                break
        return kind, nc, lv


def beats(kind, lv, rng):
    """Input beats (64-bit ints) for scan-order levels lv."""
    if kind == 2:
        return [sum((c & 0xFFFF) << (16 * i) for i, c in enumerate(lv))]
    scan = ([rng.randint(-2000, 2000)] + lv) if kind == 1 else lv     # junk DC for AC blocks
    raster = [0] * 16
    for i, c in enumerate(scan):
        raster[ZIGZAG[i]] = c
    return [sum((raster[4 * y + x] & 0xFFFF) << (16 * x) for x in range(4)) for y in range(4)]


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.in_valid.value = 0
    dut.in_data.value = 0
    dut.in_kind.value = 0
    dut.in_nc.value = 0
    dut.out_ready.value = 0
    dut.rst.value = 1
    for _ in range(3):
        await FallingEdge(dut.clk)
    dut.rst.value = 0


async def run(dut, blocks, p_in=1.0, p_out=1.0, rng=None, max_cycles=None):
    """Feed blocks (kind, nc, levels, beats); returns (words per block, cycle
    of each block's first input beat and last output word)."""
    rng = rng or random.Random(0)
    q = [(k, nc, b) for k, nc, _, bt in blocks for b in [bt]]
    flat = []
    for bi, (k, nc, bt) in enumerate(q):
        for j, d in enumerate(bt):
            flat.append((bi, k, nc & 31 if nc >= 0 else 0, d, j))
    got = [[] for _ in blocks]
    t_first_in = [None] * len(blocks)
    t_last_out = [None] * len(blocks)
    if max_cycles is None:
        max_cycles = 200 + 40 * len(blocks) / min(p_in, p_out)
    ib, ob, cyc = 0, 0, 0
    drive_valid = False
    while ob < len(blocks):
        await FallingEdge(dut.clk)
        cyc += 1
        if max_cycles and cyc > max_cycles:
            raise AssertionError(f"timeout: {ob}/{len(blocks)} blocks out")
        # input: hold the beat while valid and not accepted (vr rules)
        if not drive_valid and ib < len(flat) and rng.random() < p_in:
            drive_valid = True
        if drive_valid:
            bi, k, nc, d, j = flat[ib]
            dut.in_valid.value = 1
            dut.in_kind.value = k
            dut.in_nc.value = nc
            dut.in_data.value = d
        else:
            dut.in_valid.value = 0
        rdy = 1 if rng.random() < p_out else 0
        dut.out_ready.value = rdy
        await ReadOnly()
        if drive_valid and v(dut.in_ready):
            bi = flat[ib][0]
            if flat[ib][4] == 0:
                t_first_in[bi] = cyc
            ib += 1
            drive_valid = False
        if rdy and v(dut.out_valid):
            n = v(dut.out_len)
            assert 1 <= n <= 32, f"out_len {n}"
            bits = v(dut.out_bits)
            assert bits >> n == 0, f"bits above out_len: {bits:#x} len {n}"
            got[ob].append(format(bits, "0%db" % n))
            if v(dut.out_last):
                t_last_out[ob] = cyc
                ob += 1
    await FallingEdge(dut.clk)
    dut.in_valid.value = 0
    return got, t_first_in, t_last_out


def check_errors(dut):
    e = {n: v(getattr(dut, n).n_err) for n in ("u_chk_in", "u_chk_out", "u_chk_live")}
    e["level_range"] = v(dut.n_lvl_err)
    assert all(x == 0 for x in e.values()), f"checker errors {e}"
    return e


def compare(blocks, got):
    bad = 0
    for i, ((k, nc, lv, _), words) in enumerate(zip(blocks, got)):
        want = encode_block(lv, nc)
        if "".join(words) != want:
            bad += 1
            if bad <= 5:
                print(f"MISMATCH block {i} kind {k} nC {nc} levels {lv}\n  want {want}\n  got  {'|'.join(words)}")
    return bad


@cocotb.test()
async def random_blocks(dut):
    """>= 100k adversarial blocks, random bubbles and back-pressure."""
    await setup(dut)
    rng = random.Random(int(os.environ.get("CAVLC_SEED", "1")))
    gen = BlockGen(rng)
    total_bad, total = 0, 0
    stats = {}
    chunk = 1000
    phases = [(1.0, 1.0), (0.7, 0.5), (1.0, 0.3), (0.3, 1.0), (0.9, 0.9)]
    for c in range(0, N_BLOCKS, chunk):
        blocks = []
        for _ in range(min(chunk, N_BLOCKS - c)):
            k, nc, lv = gen.block()
            blocks.append((k, nc, lv, beats(k, lv, rng)))
        p_in, p_out = phases[(c // chunk) % len(phases)]
        got, _, _ = await run(dut, blocks, p_in, p_out, rng)
        total_bad += compare(blocks, got)
        total += len(blocks)
        for k, nc, lv, _ in blocks:
            cls = "cdc" if nc < 0 else ("0-1", "0-1", "2-3", "2-3", "4-7", "4-7", "4-7", "4-7")[nc] if nc < 8 else ">=8"
            key = (k, cls)
            stats[key] = stats.get(key, 0) + 1
    e = check_errors(dut)
    xin, xout = v(dut.u_chk_in.n_xfer), v(dut.u_chk_out.n_xfer)
    print(f"cavlc random: {total} blocks, {total_bad} mismatches, {xin} beats in, {xout} words out, "
          f"checkers {e}; blocks per (kind, nC class): {sorted(stats.items())}")
    assert total_bad == 0


@cocotb.test()
async def directed_corners(dut):
    """Corner blocks: all-zero of every kind/nC, 16 nonzero, max escapes,
    suffixLength escalation to 6, TotalCoeff 15/16 (no total_zeros)."""
    await setup(dut)
    rng = random.Random(7)
    blocks = []
    for nc in NC_CHOICES:
        blocks.append((0, nc, [0] * 16))
        blocks.append((1, nc, [0] * 15))
        blocks.append((0, nc, [1] * 16))
        blocks.append((0, nc, [-2063] + [1] * 15))
        blocks.append((1, nc, [5] * 15))
        blocks.append((0, nc, [2063, -2063, 2063, -2063] + [0] * 12))
        blocks.append((0, nc, [0] * 15 + [1]))
        blocks.append((0, nc, [1] + [0] * 15))
        blocks.append((0, nc, [1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, -1]))
        blocks.append((0, nc, [3, 6, 12, 24, 48, 96, 200, 400, 800, 1600, 2000, 0, 0, 0, 1, -1]))
        blocks.append((1, nc, [0] * 14 + [-1]))
    for lv in ([0, 0, 0, 0], [1, 0, 0, 0], [0, 0, 0, -1], [1, -1, 1, -1], [2063, 2, -3, 1], [7, 0, 0, 1]):
        blocks.append((2, -1, lv))
    # +-2063 (S2's clamp) coded at every suffixLength 0..6: a ramp of levels
    # (highest frequency first) brings suffixLength to s, then +-2063
    ramps = {0: [], 1: [2], 2: [4], 3: [4, 7], 4: [4, 7, 13], 5: [4, 7, 13, 25], 6: [4, 7, 13, 25, 49]}
    n2063 = 0
    for s, ramp in ramps.items():
        for sign in (1, -1):
            for t1 in (0, 3):
                for kind, n in ((0, 16), (1, 15)):
                    seq = [1] * t1 + ramp + [sign * 2063]          # descending frequency
                    lv = [0] * n
                    for i, c in enumerate(seq):
                        lv[n - 1 - 2 * i if 2 * len(seq) <= n else n - 1 - i] = c
                    for nc in (0, 5, 9):
                        blocks.append((kind, nc, lv))
                        n2063 += 1
    blocks = [(k, nc, lv, beats(k, lv, rng)) for k, nc, lv in blocks if codable(lv, nc)]
    assert sum(1 for b in blocks if 2063 in map(abs, b[2])) >= n2063
    for p_in, p_out in ((1.0, 1.0), (0.5, 0.4)):
        got, _, _ = await run(dut, blocks, p_in, p_out, rng)
        assert compare(blocks, got) == 0
    check_errors(dut)


@cocotb.test()
async def throughput(dut):
    """Cycles per block vs TotalCoeff, input always valid, output always ready
    (steady state over 200 blocks per point), and latency of an isolated block."""
    await setup(dut)
    rng = random.Random(3)
    print("cavlc throughput (kind 0, nC 0, levels +-1..3 or larger):")
    print("  TC  T1  words/block  cycles/block  (input bound: 4)  latency in->first word")
    for tc in (0, 1, 2, 3, 4, 6, 8, 10, 12, 14, 16):
        for big in (False, True):
            blocks = []
            for _ in range(200):
                lv = [0] * 16
                for p in rng.sample(range(16), tc):
                    lv[p] = rng.choice((1, -1)) * (rng.randint(20, 300) if big else rng.randint(1, 3))
                blocks.append((0, 0, lv, beats(0, lv, rng)))
            got, tin, tout = await run(dut, blocks, 1.0, 1.0, rng)
            assert compare(blocks, got) == 0
            words = sum(len(g) for g in got) / len(got)
            cpb = (tout[-1] - tout[19]) / (len(blocks) - 20)
            # isolated block latency
            got1, tin1, tout1 = await run(dut, blocks[:1], 1.0, 1.0, rng)
            if tc == 0 and big:
                continue
            print(f"  {tc:2d} {'big' if big else 'small':5s} {words:6.2f}       {cpb:6.2f}"
                  f"                         {tout1[0] - tin1[0] - (len(got1[0]) - 1)}")
    check_errors(dut)


def sl_after(mags, init):
    """suffixLength after coding levels of these magnitudes (9.2.2.1)."""
    sl = init
    for a in mags:
        if sl == 0:
            sl = 1
        if a > (3 << (sl - 1)) and sl < 6:
            sl += 1
    return sl


MAG_CLASSES = [(2, 3), (4, 6), (7, 12), (13, 24), (25, 48), (49, 200)]


@cocotb.test()
async def slmap(dut):
    """Every token start suffixLength 0..6 x every magnitude class of the
    token's 1..4 levels (the composed maps of stage Q, end to end)."""
    await setup(dut)
    rng = random.Random(11)
    reps = [lo for lo, _ in MAG_CLASSES] + [hi for _, hi in MAG_CLASSES]
    prefixes = {}           # (start, init, length) -> prefix magnitudes
    for _ in range(20000):
        n = rng.choice((0, 4, 8))
        mags = [rng.choice(reps) for _ in range(n)]
        for init in (0, 1):
            prefixes.setdefault((sl_after(mags, init), init, n), mags)
    blocks, seen = [], set()
    for start in range(7):
        for nt in range(1, 5):
            for cls in itertools.product(range(len(MAG_CLASSES)), repeat=nt):
                pre = None
                for n in (0, 4, 8):
                    init = 1 if n + nt > 10 else 0
                    if (start, init, n) in prefixes:
                        pre = prefixes[(start, init, n)]
                        break
                if pre is None:
                    continue
                mags = pre + [rng.randint(*MAG_CLASSES[c]) for c in cls]
                lv = [0] * 16
                for i, a in enumerate(mags):        # highest frequency first, no trailing ones
                    lv[15 - i] = rng.choice((1, -1)) * a
                nc = rng.choice(NC_CHOICES)
                if codable(lv, nc):
                    blocks.append((0, nc, lv, beats(0, lv, rng)))
                    seen.add((start, nt))
    assert len(seen) == 28, f"starts x lane counts covered: {sorted(seen)}"
    got, _, _ = await run(dut, blocks, 0.9, 0.7, rng)
    bad = compare(blocks, got)
    print(f"cavlc slmap: {len(blocks)} blocks, {bad} mismatches")
    assert bad == 0
    check_errors(dut)


@cocotb.test()
async def ltedge(dut):
    """levelCode on both sides of every limit (stage W's class, U's compare):
    limit(sl) - 1 and limit(sl) for sl 1..6 on every lane, 13/14 and 29/30
    at sl 0, with and without the first level's -2 (T1 < 3)."""
    await setup(dut)
    rng = random.Random(13)
    blocks, seen = [], set()
    for _ in range(3000):
        t1 = rng.choice((0, 1, 2, 3))
        nl = rng.randint(1, 16 - t1)
        sl = 1 if t1 + nl > 10 and t1 < 3 else 0
        mags = []
        for i in range(nl):
            adj = 2 if i == 0 and t1 < 3 else 0
            if rng.random() < 0.6:                  # a levelCode at a limit's edge
                lim = rng.choice((14, 30)) if sl == 0 else 15 << sl
                lc = lim - rng.randint(0, 1)
                neg = lc & 1                        # lc = 2|level| - 2 + neg - adj
                a = (lc + 2 + adj - neg) // 2
                seen.add((sl, i % 4, lc, adj))
                mags.append(-a if neg else a)
            else:                                   # a level that keeps sl
                a = rng.randint(2, max(2, 3 << (sl - 1)) if sl else 2)
                mags.append(rng.choice((1, -1)) * a)
            if sl == 0:
                sl = 1
            if abs(mags[-1]) > (3 << (sl - 1)) and sl < 6:
                sl += 1
        seq = [rng.choice((1, -1)) for _ in range(t1)] + mags     # highest frequency first
        lv = [0] * 16
        for p, c in zip(sorted(rng.sample(range(16), len(seq)), reverse=True), seq):
            lv[p] = c
        nc = rng.choice(NC_CHOICES)
        if codable(lv, nc):
            blocks.append((0, nc, lv, beats(0, lv, rng)))
    want = {(0, 0, lc, adj) for lc in (13, 14, 29, 30) for adj in (0, 2)}
    want |= {(s, ln, (15 << s) - d, 0) for s in range(1, 7) for ln in range(4) for d in (0, 1)}
    want |= {(1, 0, 29 + d, 2) for d in (0, 1)}
    assert want <= seen, f"limit edges not covered: {sorted(want - seen)}"
    got, _, _ = await run(dut, blocks, 0.9, 0.7, rng)
    bad = compare(blocks, got)
    print(f"cavlc ltedge: {len(blocks)} blocks, {bad} mismatches")
    assert bad == 0
    check_errors(dut)
