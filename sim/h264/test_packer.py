"""cocotb bench of rtl/h264/h264_packer.v + h264_pack_arb.v (Phase 6b R1).

Harness sim/h264/tb/packer_tb.v: three word sources -> arbiter -> packer.
Reference: an RBSP bit writer + h264hdr.ebsp (via models/bitstream.py):
each NAL is 00 00 00 01, the header byte, then EBSP(RBSP + trailing bits),
packed 4 bytes per word (first byte in bits 7:0), the last word partial
(nal_keep) with nal_last.

Stimulus: random word streams made to hit emulation prevention (runs of
zero words and short zero words across word boundaries, 00 00 0x
patterns at every alignment, 32-bit words, 1-bit words), NALs of random
size so the stop bit lands at every bit position; random source gaps,
random nal_ready back-pressure. Syntax-order mode (`allow` one-hot from
the bench, like the S3 sequencer) and free arbitration (transactions in
grant order). In-RTL checkers (port_owner_check with grants, vr_check on
every port, liveness) must report 0 errors.

Broken variants (must FAIL): sim/h264/run_variant.py packer BUG=1 (zero
count reset per byte group: EP missed across words), BUG=2 (a byte group
dropped when the output FIFO is full).
"""
import random
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly

sys.path.insert(0, str(Path(__file__).resolve().parent / "models"))
from bitstream import ebsp  # noqa: E402

DATA, NAL, END = 0, 1, 2


def v(s):
    return int(s.value)


def model_words(tokens):
    """tokens (cmd, bits, len) -> expected output words (data, keep, last)."""
    out = []
    nal_bytes, rbsp = None, None
    for cmd, bits, n in tokens:
        if cmd == NAL:
            assert rbsp is None
            nal_bytes = bytearray(b"\x00\x00\x00\x01" + bytes([bits & 0xFF]))
            rbsp = []
        elif cmd == DATA:
            rbsp.append(format(bits, "0%db" % n))
        else:
            s = "".join(rbsp) + "1"
            s += "0" * (-len(s) % 8)
            nal_bytes += ebsp(bytes(int(s[i:i + 8], 2) for i in range(0, len(s), 8)))
            for i in range(0, len(nal_bytes), 4):
                ch = nal_bytes[i:i + 4]
                out.append((int.from_bytes(bytes(ch) + b"\0" * (4 - len(ch)), "little"),
                            (1 << len(ch)) - 1, int(i + 4 >= len(nal_bytes))))
            rbsp = None
    return out


def rand_word(r):
    k = r.random()
    if k < 0.25:
        n = r.randint(1, 32)
        return n, 0                                 # zeros
    if k < 0.40:
        n = r.choice((24, 32, 25, 31, 17))
        b = r.choice((0x000001, 0x000002, 0x000003, 0x000000, 0x000004, 0x0003))
        return n, b & ((1 << n) - 1)
    if k < 0.50:
        n = r.randint(1, 8)
        return n, r.getrandbits(n)
    if k < 0.60:
        return 32, r.getrandbits(32)
    n = r.randint(1, 32)
    return n, r.getrandbits(n)


def make_nal(r, hdr, n_words):
    return [(NAL, hdr, 8)] + [(DATA, b, n) for n, b in (rand_word(r) for _ in range(n_words))] + [(END, 0, 1)]


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for s in range(3):
        for f, val in (("valid", 0), ("cmd", 0), ("bits", 0), ("len", 1), ("last", 0)):
            getattr(dut, f"s{s}_{f}").value = val
    dut.allow.value = 0
    dut.nal_ready.value = 0
    dut.rst.value = 1
    for _ in range(3):
        await FallingEdge(dut.clk)
    dut.rst.value = 0


async def run(dut, order, txns, rng, p_src=1.0, p_out=1.0, free=False, max_cycles=None):
    """order: list of (src, txn_index); txns[src][k] = list of tokens.
    free: allow every source whose next transaction is a DATA-only one
    (NAL/END transactions still in order). Returns (tokens in packer order,
    received words, cycles, input words fired)."""
    srcs = [list(t) for t in txns]
    pos = [0, 0, 0]                 # word index inside the current txn
    cur = [0, 0, 0]                 # txn index per source
    driving = [False] * 3
    started = []                    # (src, txn) in start order
    nxt = 0                         # next entry of `order` not started yet
    got, fired, cyc = [], 0, 0
    n_tok = sum(len(t) for s in srcs for t in s)
    want_words = None
    max_cycles = max_cycles or 1000 + int(40 * n_tok / min(p_src, p_out))
    last_out = last_in = 0
    while True:
        await FallingEdge(dut.clk)
        cyc += 1
        assert cyc < max_cycles, f"timeout after {cyc} cycles, {fired}/{n_tok} tokens in, {len(got)} words out"
        # allow: the next transaction in order (or any data-only one in free mode)
        if free:
            allow = 0
            if nxt < len(order):
                s, k = order[nxt]
                if all(t[0] == DATA for t in txns[s][k]):
                    for s2 in range(3):
                        if cur[s2] < len(srcs[s2]) and all(t[0] == DATA for t in srcs[s2][cur[s2]]):
                            allow |= 1 << s2
                else:
                    allow = 1 << s
        else:
            allow = (1 << order[nxt][0]) if nxt < len(order) else 0
        dut.allow.value = allow
        for s in range(3):
            if not driving[s] and cur[s] < len(srcs[s]) and rng.random() < p_src:
                driving[s] = True
            if driving[s]:
                t = srcs[s][cur[s]]
                cmd, bits, n = t[pos[s]]
                getattr(dut, f"s{s}_valid").value = 1
                getattr(dut, f"s{s}_cmd").value = cmd
                getattr(dut, f"s{s}_bits").value = bits
                getattr(dut, f"s{s}_len").value = n & 63
                getattr(dut, f"s{s}_last").value = int(pos[s] == len(t) - 1)
            else:
                getattr(dut, f"s{s}_valid").value = 0
        rdy = 1 if rng.random() < p_out else 0
        dut.nal_ready.value = rdy
        await ReadOnly()
        for s in range(3):
            if driving[s] and v(getattr(dut, f"s{s}_ready")):
                if pos[s] == 0:
                    started.append((s, cur[s]))
                    if free:
                        # the started transaction replaces the next entry of its kind in `order`
                        pass
                    nxt += 1
                fired += 1
                last_in = cyc
                driving[s] = False
                pos[s] += 1
                if pos[s] == len(srcs[s][cur[s]]):
                    pos[s] = 0
                    cur[s] += 1
        if rdy and v(dut.nal_valid):
            got.append((v(dut.nal_data), v(dut.nal_keep), v(dut.nal_last)))
            last_out = cyc
        if fired == n_tok and cyc - max(last_out, last_in) > 300:
            break                   # output stopped short: compare() reports it
        if fired == n_tok:
            if want_words is None:
                tokens = [t for s, k in started for t in txns[s][k]]
                want_words = len(model_words(tokens))
            if len(got) >= want_words:
                break
    await FallingEdge(dut.clk)
    for s in range(3):
        getattr(dut, f"s{s}_valid").value = 0
    tokens = [t for s, k in started for t in txns[s][k]]
    return tokens, got, cyc, fired


def check_errors(dut):
    e = {
        "arb_owner": v(dut.u_arb.u_chk_own.n_err), "arb_m": v(dut.u_arb.u_chk_m.n_err),
        "arb_s": sum(v(getattr(dut.u_arb, "g_chk")[i].u_chk_s.n_err) for i in range(3)),
        "pk_in": v(dut.u_pk.u_chk_in.n_err), "pk_nal": v(dut.u_pk.u_chk_out.n_err),
        "pk_live": v(dut.u_pk.u_chk_live.n_err),
    }
    assert all(x == 0 for x in e.values()), f"checker errors {e}"
    return e


def compare(tokens, got):
    want = model_words(tokens)
    bad = sum(1 for a, b in zip(want, got) if a != b) + abs(len(want) - len(got))
    if bad:
        for i, (a, b) in enumerate(zip(want, got)):
            if a != b:
                print(f"first mismatch at word {i}: want {a[0]:08x}/{a[1]:x}/{a[2]} got {b[0]:08x}/{b[1]:x}/{b[2]}")
                break
        print(f"{len(want)} words expected, {len(got)} received")
    return bad, len(want)


def syntax_order_stream(r, n_nals, words_per_txn=(1, 12), txns_per_nal=(1, 30)):
    """Like S3: slice header (src 0: NAL + words), then MB headers (src 1)
    and CAVLC blocks (src 2) interleaved, END from src 1."""
    txns = [[], [], []]
    order = []
    for i in range(n_nals):
        hdr = r.choice((0x65, 0x41, 0x25, 0x01))
        t0 = make_nal(r, hdr, r.randint(0, 6))[:-1]
        txns[0].append(t0)
        order.append((0, len(txns[0]) - 1))
        nt = r.randint(*txns_per_nal)
        for j in range(nt):
            s = r.choice((1, 2))
            t = [(DATA, b, n) for n, b in (rand_word(r) for _ in range(r.randint(*words_per_txn)))]
            if j == nt - 1:
                s = 1
                t.append((END, 0, 1))
            txns[s].append(t)
            order.append((s, len(txns[s]) - 1))
    return txns, order


@cocotb.test()
async def syntax_order_random(dut):
    """Random NALs in syntax order (allow one-hot), random gaps and back-pressure."""
    await setup(dut)
    r = random.Random(11)
    tot_words, tot_nals = 0, 0
    for p_src, p_out in ((1.0, 1.0), (0.6, 0.5), (1.0, 0.25), (0.3, 1.0), (0.9, 0.8)):
        txns, order = syntax_order_stream(r, 40)
        tokens, got, cyc, fired = await run(dut, order, txns, r, p_src, p_out)
        bad, n = compare(tokens, got)
        assert bad == 0
        tot_words += n
        tot_nals += 40
    e = check_errors(dut)
    print(f"packer syntax-order: {tot_nals} NALs, {tot_words} output words, "
          f"{v(dut.u_arb.u_chk_own.n_txn)} arbiter transactions, checkers {e}")


@cocotb.test()
async def free_arbitration(dut):
    """Data transactions of sources 1/2 granted in arbitration order."""
    await setup(dut)
    r = random.Random(12)
    for p_src, p_out in ((1.0, 1.0), (0.5, 0.5), (0.8, 0.3)):
        txns = [[], [], []]
        order = []
        for i in range(20):
            txns[0].append(make_nal(r, 0x65, r.randint(0, 3))[:-1])
            order.append((0, len(txns[0]) - 1))
            for j in range(r.randint(2, 20)):
                s = r.choice((1, 2))
                txns[s].append([(DATA, b, n) for n, b in (rand_word(r) for _ in range(r.randint(1, 8)))])
                order.append((s, len(txns[s]) - 1))
            txns[0].append([(END, 0, 1)])
            order.append((0, len(txns[0]) - 1))
        tokens, got, cyc, fired = await run(dut, order, txns, r, p_src, p_out, free=True)
        assert compare(tokens, got)[0] == 0
    check_errors(dut)


@cocotb.test()
async def ep_corners(dut):
    """Directed: every RBSP length 0..71 bits of all-zero data (stop bit at
    each position, EP before the stop byte), 00 00 00/01/02/03 at every bit
    alignment, long zero runs, 32-bit and 1-bit words."""
    await setup(dut)
    r = random.Random(13)
    txns = [[], [], []]
    order = []

    def add(toks):
        txns[1].append(toks)
        order.append((1, len(txns[1]) - 1))
    for n in range(72):
        toks = [(NAL, 0x65, 8)]
        k = n
        while k:
            m = min(k, r.randint(1, 32))
            toks.append((DATA, 0, m))
            k -= m
        add(toks + [(END, 0, 1)])
    for shift in range(32):
        for pat in (0x000000, 0x000001, 0x000002, 0x000003, 0x000004):
            toks = [(NAL, 0x41, 8)]
            if shift:
                toks.append((DATA, r.getrandbits(shift) | 1, shift))
            toks += [(DATA, pat, 24), (DATA, 0, 16), (DATA, 3, 8), (DATA, 0xFFFFFFFF, 32)]
            add(toks + [(END, 0, 1)])
    add([(NAL, 0x65, 8)] + [(DATA, 0, 32)] * 50 + [(DATA, 0, 1)] * 70 + [(END, 0, 1)])
    for p_src, p_out in ((1.0, 1.0), (0.7, 0.4)):
        tokens, got, cyc, fired = await run(dut, order, txns, r, p_src, p_out)
        assert compare(tokens, got)[0] == 0
    check_errors(dut)


@cocotb.test()
async def throughput(dut):
    """Steady state, one source always valid, nal_ready always 1."""
    await setup(dut)
    r = random.Random(14)
    print("packer throughput (1 source, no gaps, nal_ready = 1):")
    for name, gen in (("32-bit words, no EP", lambda: (32, r.getrandbits(32) | 0x01010101)),
                      ("random 1..32-bit words", lambda: (lambda n: (n, r.getrandbits(n)))(r.randint(1, 32))),
                      ("8-bit words", lambda: (8, r.getrandbits(8) | 0x10)),
                      ("all-zero 32-bit words (EP every 3rd byte)", lambda: (32, 0))):
        toks = [(NAL, 0x65, 8)] + [(DATA, b, n) for n, b in (gen() for _ in range(2000))] + [(END, 0, 1)]
        txns = [[], [toks], []]
        tokens, got, cyc, fired = await run(dut, [(1, 0)], txns, r)
        assert compare(tokens, got)[0] == 0
        nbytes = sum(bin(k).count("1") for _, k, _ in got)
        print(f"  {name:42s}: {len(toks) / cyc:5.3f} words/cycle in, {nbytes / cyc:5.3f} bytes/cycle out "
              f"({cyc} cycles, {len(toks)} tokens, {nbytes} bytes)")
    check_errors(dut)
