"""hdmi_island_dec fed directly with tap-style nibble streams (isl,
isl_start, {ch2, ch1, ch0}) built with hdmi_model.packet_nibbles: audio
samples (1-4 per packet, B flags, channel status blocks, V/U, parity),
ACR with the sample-rate estimate, AVI / Audio InfoFrames, null and other
packets; single-bit errors in every header and subpacket bit position
(corrected, counted, data exact), double-bit errors (detected, counted,
packet dropped or marked), IEC 60958 parity and InfoFrame checksum errors,
framing errors (truncated island, missing / stray packet-start marker),
and islands of up to 18 packets marked only on their first character, as
real sources send them (no framing error)."""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly

import hdmi_model as m

AF_B, AF_PERR_L, AF_PERR_R, AF_FLAT, AF_ECC = 0, 4, 8, 9, 10
REF_KHZ = 148500


def parity(v):
    return bin(v).count("1") & 1


def b3(v):
    return [v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff]


# ---- packet builders: (hb, sbs, expected samples)
def audio_packet(frames, positions, bad_par=()):
    """frames: list of (l, r, vl, ul, cl, vr, ur, cr, b) placed at the given
    subpacket positions. Returns hb, sbs and the expected aud_* outputs."""
    sbs = [[0] * 7 for _ in range(4)]
    present = bflags = 0
    exp = []
    for (l, r, vl, ul, cl, vr, ur, cr, b), pos in zip(frames, positions):
        pl = parity(l) ^ vl ^ ul ^ cl
        pr = parity(r) ^ vr ^ ur ^ cr
        if (pos, "l") in bad_par:
            pl ^= 1
        if (pos, "r") in bad_par:
            pr ^= 1
        sb6 = vl | ul << 1 | cl << 2 | pl << 3 | vr << 4 | ur << 5 | cr << 6 | pr << 7
        sbs[pos] = b3(l) + b3(r) + [sb6]
        present |= 1 << pos
        bflags |= b << pos
        flags = (b | vl << 1 | ul << 2 | cl << 3 | ((pos, "l") in bad_par) << 4 |
                 vr << 5 | ur << 6 | cr << 7 | ((pos, "r") in bad_par) << 8)
        exp.append((l, r, flags))
    return [0x02, present, bflags << 4], sbs, exp


def acr_packet(n, cts):
    sb = [0, (cts >> 16) & 0xf, (cts >> 8) & 0xff, cts & 0xff, (n >> 16) & 0xf, (n >> 8) & 0xff, n & 0xff]
    return [0x01, 0, 0], [list(sb) for _ in range(4)], []


def infoframe(typ, ver, pbs, rnd, bad_sum=False):
    """pbs: PB1..PB[len]; bytes after the length are junk (not in the checksum)."""
    hb = [typ, ver, len(pbs)]
    pb = [0] + list(pbs) + [rnd.getrandbits(8) for _ in range(27 - len(pbs))]
    pb[0] = (-(sum(hb) + sum(pbs))) & 0xff
    if bad_sum:
        pb[0] ^= 0x01
    return hb, [pb[7 * i:7 * i + 7] for i in range(4)], []


def pb_int(sbs):
    return sum(b << (8 * i) for i, b in enumerate(x for sb in sbs for x in sb))


def hdr_int(hb):
    return hb[0] | hb[1] << 8 | hb[2] << 16


# ---- error injection on the nibble list
def flip_hdr(nib, k):
    c0, c1, c2 = nib[k]
    nib[k] = (c0 ^ 4, c1, c2)


def flip_sub(nib, i, j):
    k, ch = j // 2, 1 + (j & 1)
    t = list(nib[k])
    t[ch] ^= 1 << i
    nib[k] = tuple(t)


# ---- stimulus
class Stim:
    def __init__(self, rnd):
        self.rnd = rnd
        self.items = []     # per clock (isl, isl_start, nib12)

    def gap(self, n=None):
        n = n if n is not None else self.rnd.randint(12, 40)
        for _ in range(n):
            self.items.append((0, 0, self.rnd.getrandbits(12)))

    def island(self, nibs_list, cut=None):
        """One island of the given packets' nibble lists; cut = number of
        characters after which the island ends early."""
        chars = [c for nib in nibs_list for c in nib]
        if cut is not None:
            chars = chars[:cut]
        for k, (c0, c1, c2) in enumerate(chars):
            self.items.append((1, int(k == 0), c0 | c1 << 4 | c2 << 8))
        self.gap()


async def run(dut, stim):
    out = []

    async def mon():
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            if int(dut.aud_valid.value):
                out.append((int(dut.aud_l.value), int(dut.aud_r.value), int(dut.aud_flags.value)))

    await RisingEdge(dut.clk)     # out of a previous ReadOnly phase
    task = cocotb.start_soon(mon())
    for isl, st, nib in stim.items:
        dut.isl.value = isl
        dut.isl_start.value = st
        dut.isl_nib.value = nib
        await RisingEdge(dut.clk)
    dut.isl.value = 0
    dut.isl_start.value = 0
    for _ in range(200):          # let the ACR rate calculation finish
        await RisingEdge(dut.clk)
    await ReadOnly()
    task.cancel()
    return out


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 6734, unit="ps").start())
    dut.isl.value = 0
    dut.isl_start.value = 0
    dut.isl_nib.value = 0
    dut.clr.value = 1                # counters survive rst (RX resets): clear them explicitly
    dut.ref_khz.value = REF_KHZ
    dut.rst.value = 1
    for _ in range(4):
        await RisingEdge(dut.clk)
    dut.rst.value = 0
    dut.clr.value = 0
    await RisingEdge(dut.clk)


def cnt(dut, name):
    return int(getattr(dut, name).value)


def audio_stream(rnd, nframes, cs_l, cs_r):
    """Packets carrying frames 0..nframes-1 (B at multiples of 192), 1-4 per packet."""
    pkts, f = [], 0
    while f < nframes:
        n = min(rnd.randint(1, 4), nframes - f)
        positions = sorted(rnd.sample(range(4), n))
        frames = []
        for _ in range(n):
            frames.append((rnd.getrandbits(24), rnd.getrandbits(24), rnd.getrandbits(1), rnd.getrandbits(1),
                           cs_l[f % 192], rnd.getrandbits(1), rnd.getrandbits(1), cs_r[f % 192],
                           int(f % 192 == 0)))
            f += 1
        pkts.append(audio_packet(frames, positions))
    return pkts


def bits_int(bits):
    return sum(b << i for i, b in enumerate(bits))


def make_stream(rnd):
    """A mixed stream: audio packets with InfoFrames, ACR, null and other packets interleaved."""
    cs_l = [rnd.getrandbits(1) for _ in range(192)]
    cs_r = [rnd.getrandbits(1) for _ in range(192)]
    aud = audio_stream(rnd, 400, cs_l, cs_r)
    avi = infoframe(0x82, 2, [0x10, 0x28, 0x08, 16, 0, 0, 0, 0, 0, 0, 0, 0, 0x5a], rnd)
    aif = infoframe(0x84, 1, [0x01, 0x00, 0x00, 0x00, 0x00, 0, 0, 0, 0, 0x33], rnd)
    acr = acr_packet(6144, 148500)
    null = ([0, 0, 0], [[0] * 7 for _ in range(4)], [])
    gcp = ([0x03, 0, 0], [[0x10, 0, 0, 0, 0, 0, 0] for _ in range(4)], [])
    spd = infoframe(0x83, 1, list(range(1, 26)), rnd)
    extra = [acr, avi, aif, null, gcp, spd, null, null]
    seq = []
    for i, p in enumerate(aud):
        seq.append(p)
        if i % 8 == 3:
            seq.append(extra[(i // 8) % len(extra)])
    return seq, cs_l, cs_r, avi, aif


def pack_islands(stim, seq, rnd, nibs):
    """Group packets 1-3 per island."""
    i = 0
    while i < len(seq):
        n = rnd.randint(1, 3)
        stim.island(nibs[i:i + n])
        i += n


def check_stream(dut, out, seq, cs_l, cs_r, avi, aif):
    exp = [e for p in seq for e in p[2]]
    assert len(out) == len(exp), f"{len(out)} samples, expected {len(exp)}"
    for i, (o, e) in enumerate(zip(out, exp)):
        assert o == e, f"sample {i}: got {o[0]:06x} {o[1]:06x} {o[2]:03x} expected {e[0]:06x} {e[1]:06x} {e[2]:03x}"
    assert cnt(dut, "cs_valid") == 1
    assert cnt(dut, "cs_l") == bits_int(cs_l) and cnt(dut, "cs_r") == bits_int(cs_r), "channel status"
    assert (cnt(dut, "acr_n"), cnt(dut, "acr_cts")) == (6144, 148500)
    assert cnt(dut, "fs_hz") == 48000 and cnt(dut, "fs_code") == 3, (cnt(dut, "fs_hz"), cnt(dut, "fs_code"))
    assert cnt(dut, "avi_valid") and cnt(dut, "aif_valid")
    assert cnt(dut, "avi_hdr") == hdr_int(avi[0]) and cnt(dut, "avi_pb") == pb_int(avi[1]), "AVI bytes"
    assert cnt(dut, "aif_hdr") == hdr_int(aif[0]) and cnt(dut, "aif_pb") == pb_int(aif[1]), "AIF bytes"
    types = [p[0][0] for p in seq]
    assert cnt(dut, "cnt_pkt") == len(seq)
    assert cnt(dut, "cnt_smp") == len(exp)
    assert cnt(dut, "cnt_acr") == types.count(0x01)
    assert cnt(dut, "cnt_avi") == types.count(0x82) and cnt(dut, "cnt_aif") == types.count(0x84)
    assert cnt(dut, "cnt_null") == types.count(0x00)
    assert cnt(dut, "cnt_other") == types.count(0x03) + types.count(0x83)
    assert cnt(dut, "other_type") in (0x03, 0x83)
    for c in ("cnt_frm", "cnt_hdr_bad", "cnt_sub_bad", "cnt_perr", "cnt_blk_err", "cnt_aud_l1",
              "cnt_acr_bad", "cnt_avi_bad", "cnt_aif_bad"):
        assert cnt(dut, c) == 0, f"{c} = {cnt(dut, c)}"


@cocotb.test()
async def clean_stream(dut):
    await setup(dut)
    rnd = random.Random(10)
    seq, cs_l, cs_r, avi, aif = make_stream(rnd)
    stim = Stim(rnd)
    pack_islands(stim, seq, rnd, [m.packet_nibbles(p[0], p[1]) for p in seq])
    out = await run(dut, stim)
    check_stream(dut, out, seq, cs_l, cs_r, avi, aif)
    assert cnt(dut, "cnt_hdr_corr") == 0 and cnt(dut, "cnt_sub_corr") == 0
    dut._log.info("%d packets, %d samples, channel status blocks, ACR fs %d Hz, InfoFrames exact",
                  len(seq), len(out), cnt(dut, "fs_hz"))

    # other sample rates from the same ACR path
    for n, cts, ref, fs, code in ((6272, 165000, 148500, 44100, 2), (4096, 74250, 74250, 32000, 1),
                                  (6144, 25200, 25200, 48000, 3), (12288, 148500, 148500, 96000, 5),
                                  (6144, 148500, 0, 0, 0), (6144, 140000, 148500, 50914, 0)):
        await RisingEdge(dut.clk)
        dut.ref_khz.value = ref
        stim = Stim(rnd)
        p = acr_packet(n, cts)
        stim.island([m.packet_nibbles(p[0], p[1])])
        await run(dut, stim)
        assert (cnt(dut, "acr_n"), cnt(dut, "acr_cts")) == (n, cts)
        assert (cnt(dut, "fs_hz"), cnt(dut, "fs_code")) == (fs, code), (n, cts, ref, cnt(dut, "fs_hz"))
    dut._log.info("ACR sample-rate estimate: 32k / 44.1k / 48k / 96k / unknown ref / off-nominal all right")

    # an RX reset keeps the counters (they span mode changes) and clears the valid flags
    n_pkt, n_smp = cnt(dut, "cnt_pkt"), cnt(dut, "cnt_smp")
    await RisingEdge(dut.clk)
    dut.rst.value = 1
    await RisingEdge(dut.clk)
    dut.rst.value = 0
    await RisingEdge(dut.clk)
    await ReadOnly()
    assert (cnt(dut, "cnt_pkt"), cnt(dut, "cnt_smp")) == (n_pkt, n_smp)
    assert not (cnt(dut, "acr_valid") or cnt(dut, "avi_valid") or cnt(dut, "aif_valid") or cnt(dut, "cs_valid"))

    # counter clear
    await RisingEdge(dut.clk)
    dut.clr.value = 1
    await RisingEdge(dut.clk)
    dut.clr.value = 0
    await RisingEdge(dut.clk)
    await ReadOnly()
    assert cnt(dut, "cnt_pkt") == 0 and cnt(dut, "cnt_smp") == 0 and cnt(dut, "cnt_null") == 0


@cocotb.test()
async def single_bit_errors(dut):
    """One flipped bit in the header and/or each subpacket of most packets,
    over every bit position: all corrected, data exact, counts exact."""
    await setup(dut)
    rnd = random.Random(20)
    seq, cs_l, cs_r, avi, aif = make_stream(rnd)
    nibs, n_h, n_s = [], 0, 0
    hpos, spos = set(), set()
    for idx, p in enumerate(seq):
        nib = m.packet_nibbles(p[0], p[1])
        # the first 64 packets sweep every position, the rest are random
        if idx < 64 or rnd.random() < 0.7:
            k = idx % 32 if idx < 64 else rnd.randrange(32)
            flip_hdr(nib, k)
            n_h += 1
            hpos.add(k)
        for i in range(4):
            if idx < 64 or rnd.random() < 0.6:
                j = (idx + 16 * i) % 64 if idx < 64 else rnd.randrange(64)
                flip_sub(nib, i, j)
                n_s += 1
                spos.add(j)
        nibs.append(nib)
    stim = Stim(rnd)
    pack_islands(stim, seq, rnd, nibs)
    out = await run(dut, stim)
    check_stream(dut, out, seq, cs_l, cs_r, avi, aif)
    assert cnt(dut, "cnt_hdr_corr") == n_h, (cnt(dut, "cnt_hdr_corr"), n_h)
    assert cnt(dut, "cnt_sub_corr") == n_s, (cnt(dut, "cnt_sub_corr"), n_s)
    assert len(hpos) == 32 and len(spos) == 64, (len(hpos), len(spos))
    dut._log.info("%d header and %d subpacket single-bit errors corrected (all 32 / 64 positions), "
                  "%d samples exact", n_h, n_s, len(out))


@cocotb.test()
async def double_bit_errors(dut):
    """Two flipped bits: detected (never miscorrected), counted; a bad header
    drops the packet, a bad subpacket marks its sample (AF_ECC) or makes an
    InfoFrame / ACR fall back or count as bad."""
    await setup(dut)
    rnd = random.Random(30)
    stim = Stim(rnd)
    exp = []
    n_hbad = n_sbad = 0

    def frame(f):
        return (rnd.getrandbits(24), rnd.getrandbits(24), 0, 0, 0, 0, 0, 0, 0)

    def emit(p, nib):
        stim.island([nib])

    # clean reference InfoFrames and ACR first
    avi = infoframe(0x82, 2, [0x10, 0x28, 0x08, 16, 0, 0, 0, 0, 0, 0, 0, 0, 0], rnd)
    aif = infoframe(0x84, 1, [0x01] + [0] * 9, rnd)
    for p in (avi, aif, acr_packet(6144, 148500)):
        emit(p, m.packet_nibbles(p[0], p[1]))

    # header double errors over many position pairs: packet dropped
    for t in range(40):
        p = audio_packet([frame(0)], [0])
        nib = m.packet_nibbles(p[0], p[1])
        a, b = rnd.sample(range(32), 2)
        flip_hdr(nib, a)
        flip_hdr(nib, b)
        emit(p, nib)
        n_hbad += 1
    # subpacket double errors: sample emitted, marked, data as received
    for t in range(40):
        p = audio_packet([frame(0), frame(1)], [1, 3])
        nib = m.packet_nibbles(p[0], p[1])
        a, b = rnd.sample(range(64), 2)
        flip_sub(nib, 3, a)
        flip_sub(nib, 3, b)
        emit(p, nib)
        n_sbad += 1
        rx = m.packet_from_nibbles(nib)
        sb = rx.sb[3]
        l = sb[0] | sb[1] << 8 | sb[2] << 16
        r = sb[3] | sb[4] << 8 | sb[5] << 16
        s6 = sb[6]
        fl = ((s6 & 7) << 1) | (((s6 >> 4) & 7) << 5)
        fl |= (parity(l) ^ parity(s6 & 0xf)) << AF_PERR_L
        fl |= (parity(r) ^ parity(s6 >> 4)) << AF_PERR_R
        fl |= 1 << AF_ECC
        exp += [p[2][0], (l, r, fl)]
    # AVI with a double error in subpacket 0: dropped, stored bytes unchanged
    bad_avi = infoframe(0x82, 2, [0x11] * 13, rnd)
    nib = m.packet_nibbles(bad_avi[0], bad_avi[1])
    flip_sub(nib, 0, 5)
    flip_sub(nib, 0, 40)
    emit(bad_avi, nib)
    n_sbad += 1
    # AVI with a double error in subpacket 3 (beyond length 13): still stored
    good_avi = infoframe(0x82, 2, [0x12] * 13, rnd)
    nib = m.packet_nibbles(good_avi[0], good_avi[1])
    flip_sub(nib, 3, 1)
    flip_sub(nib, 3, 2)
    emit(good_avi, nib)
    n_sbad += 1
    # ACR: subpacket 0 bad -> taken from subpacket 1
    p = acr_packet(6272, 165000)
    nib = m.packet_nibbles(p[0], p[1])
    flip_sub(nib, 0, 10)
    flip_sub(nib, 0, 11)
    emit(p, nib)
    n_sbad += 1
    out = await run(dut, stim)
    assert (cnt(dut, "acr_n"), cnt(dut, "acr_cts"), cnt(dut, "fs_code")) == (6272, 165000, 2)
    # ACR with all four subpackets bad: counted, N/CTS kept
    stim = Stim(rnd)
    p = acr_packet(4096, 74250)
    nib = m.packet_nibbles(p[0], p[1])
    for i in range(4):
        flip_sub(nib, i, 2 * i)
        flip_sub(nib, i, 2 * i + 30)
    emit(p, nib)
    n_sbad += 4
    out += await run(dut, stim)

    assert len(out) == len(exp), (len(out), len(exp))
    for i, (o, e) in enumerate(zip(out, exp)):
        assert o == e, f"sample {i}: {o} != {e}"
    assert cnt(dut, "cnt_hdr_bad") == n_hbad and cnt(dut, "cnt_sub_bad") == n_sbad, \
        (cnt(dut, "cnt_hdr_bad"), cnt(dut, "cnt_sub_bad"))
    assert cnt(dut, "cnt_hdr_corr") == 0 and cnt(dut, "cnt_sub_corr") == 0, "a double error was miscorrected"
    assert cnt(dut, "cnt_avi_bad") == 1 and cnt(dut, "cnt_avi") == 2
    # subpackets 0-2 exact; subpacket 3 (beyond the length) is stored as received
    mask = (1 << 168) - 1
    assert cnt(dut, "avi_pb") & mask == pb_int(good_avi[1]) & mask and cnt(dut, "avi_hdr") == hdr_int(good_avi[0])
    assert cnt(dut, "aif_pb") == pb_int(aif[1])
    assert cnt(dut, "cnt_acr") == 2 and cnt(dut, "cnt_acr_bad") == 1
    assert (cnt(dut, "acr_n"), cnt(dut, "acr_cts")) == (6272, 165000)
    assert cnt(dut, "cnt_perr") == 0, "parity of ECC-bad subframes must not be counted"
    dut._log.info("%d header / %d subpacket double errors detected; packets dropped or marked", n_hbad, n_sbad)


@cocotb.test()
async def parity_checksum_framing(dut):
    await setup(dut)
    rnd = random.Random(40)
    stim = Stim(rnd)
    exp = []

    def fr(b=0):
        return (rnd.getrandbits(24), rnd.getrandbits(24), 0, 1, 0, 1, 0, 0, b)

    # IEC 60958 parity errors (ECC good)
    p = audio_packet([fr(), fr(), fr()], [0, 1, 2], bad_par={(0, "l"), (2, "r")})
    stim.island([m.packet_nibbles(p[0], p[1])])
    exp += p[2]
    # sample_flat flag
    p = audio_packet([fr()], [2])
    p[0][2] |= 0x4
    stim.island([m.packet_nibbles(p[0], p[1])])
    exp.append((p[2][0][0], p[2][0][1], p[2][0][2] | 1 << AF_FLAT))
    # layout 1: dropped
    p = audio_packet([fr(), fr()], [0, 1])
    p[0][1] |= 0x10
    stim.island([m.packet_nibbles(p[0], p[1])])
    # InfoFrame checksum errors
    for typ, ver, n in ((0x82, 2, 13), (0x84, 1, 10)):
        p = infoframe(typ, ver, [1] * n, rnd, bad_sum=True)
        stim.island([m.packet_nibbles(p[0], p[1])])
    # truncated island: second packet cut after 20 characters -> dropped
    a = audio_packet([fr()], [0])
    b = audio_packet([fr()], [1])
    stim.island([m.packet_nibbles(a[0], a[1]), m.packet_nibbles(b[0], b[1])], cut=52)
    exp += a[2]
    # missing packet-start marker on an island's first character: framing
    # error counted, packet still decoded (ECC good)
    a = audio_packet([fr()], [0])
    nib = m.packet_nibbles(a[0], a[1])
    nib[0] = (nib[0][0] | 8, nib[0][1], nib[0][2])
    stim.island([nib])
    exp += a[2]
    # stray marker inside a packet: the partial packet is dropped, a packet
    # restarts there (fails ECC: garbage); then a good packet in the same island
    a = audio_packet([fr()], [0])
    nib = m.packet_nibbles(a[0], a[1])
    nib[10] = (nib[10][0] & ~8, nib[10][1], nib[10][2])
    c = audio_packet([fr()], [3])
    stim.island([nib[:32], m.packet_nibbles(c[0], c[1])])
    exp += c[2]
    out = await run(dut, stim)
    assert len(out) == len(exp), (len(out), len(exp))
    for i, (o, e) in enumerate(zip(out, exp)):
        assert o == e, f"sample {i}: {o} != {e}"
    assert cnt(dut, "cnt_perr") == 2
    assert cnt(dut, "cnt_aud_l1") == 1
    assert cnt(dut, "cnt_avi_bad") == 1 and cnt(dut, "cnt_aif_bad") == 1 and not cnt(dut, "avi_valid")
    # frm: truncation, missing marker, stray marker (partial dropped), and the
    # restarted packet's 22 characters cut by the next packet's marker
    frm = cnt(dut, "cnt_frm")
    assert frm == 4, frm
    dut._log.info("parity errors 2, layout-1 dropped, checksum errors, framing errors %d", frm)

    # channel status block structure: B at 0, early B at 100, block 192 ok, missing B
    stim = Stim(rnd)
    cs = [rnd.getrandbits(1) for _ in range(192)]
    frames = []
    for f in range(100):
        frames.append((0, 0, 0, 0, 1, 0, 0, 1, int(f == 0)))
    for f in range(193):
        frames.append((0, 0, 0, 0, cs[f % 192], 0, 0, cs[f % 192], int(f == 0)))
    for i in range(0, len(frames), 2):
        p = audio_packet(frames[i:i + 2], [0, 1][:len(frames[i:i + 2])])
        stim.island([m.packet_nibbles(p[0], p[1])])
    await run(dut, stim)
    assert cnt(dut, "cnt_blk_err") == 2, cnt(dut, "cnt_blk_err")
    assert cnt(dut, "cs_valid") and cnt(dut, "cs_l") == bits_int(cs) and cnt(dut, "cs_r") == bits_int(cs)
    dut._log.info("channel status: early and missing B counted, complete block latched")


def mark_island_start_only(nibs_list):
    """Channel 0 bit 3 = 0 only on the island's first character (what the
    AMD source in the Phase 3 board run does): later packets of the same
    island start without the marker."""
    out = []
    for j, nib in enumerate(nibs_list):
        nib = list(nib)
        if j:
            nib[0] = (nib[0][0] | 8, nib[0][1], nib[0][2])
        out.append(nib)
    return out


@cocotb.test()
async def real_source_islands(dut):
    """Islands as real sources build them: 1-18 packets (audio, ACR, null,
    GCP, InfoFrames) per island, the packet-start marker either only on the
    island's first character or on every packet. No framing errors, every
    packet decoded; packets that continue an island without a marker are
    counted in cnt_nomark (information, not an error). Genuine violations in
    such islands (cut short, stray marker inside a packet) still count."""
    await setup(dut)
    rnd = random.Random(50)
    seq, cs_l, cs_r, avi, aif = make_stream(rnd)
    nibs = [m.packet_nibbles(p[0], p[1]) for p in seq]
    stim = Stim(rnd)
    i = nomark = n_isl = 0
    sizes = []
    while i < len(seq):
        n = rnd.choice([1, 2, 2, 3, 4, 6, 8, 12, 18])
        grp = nibs[i:i + n]
        if rnd.random() < 0.75:
            grp = mark_island_start_only(grp)
            nomark += len(grp) - 1
        stim.island(grp)
        sizes.append(len(grp))
        i += n
        n_isl += 1
    out = await run(dut, stim)
    check_stream(dut, out, seq, cs_l, cs_r, avi, aif)
    assert cnt(dut, "cnt_nomark") == nomark, (cnt(dut, "cnt_nomark"), nomark)
    dut._log.info("%d islands of 1-%d packets (%d packets, %d continuing without a marker): "
                  "framing errors 0, all %d samples exact", n_isl, max(sizes), len(seq), nomark, len(out))

    # genuine violations inside unmarked multi-packet islands
    stim = Stim(rnd)
    exp = []
    a = audio_packet([(1, 2, 0, 0, 0, 0, 0, 0, 0)], [0])
    b = audio_packet([(3, 4, 0, 0, 0, 0, 0, 0, 0)], [1])
    c = audio_packet([(5, 6, 0, 0, 0, 0, 0, 0, 0)], [2])
    nb = [m.packet_nibbles(p[0], p[1]) for p in (a, b, c)]
    # cut inside the third packet: a and b decoded, c dropped, 1 error
    stim.island(mark_island_start_only(nb), cut=64 + 10)
    exp += a[2] + b[2]
    # stray marker at character 7 of the second packet: a decoded, b dropped
    # (1 error), the restarted packet is cut by the island end (1 error)
    g = mark_island_start_only(nb[:2])
    g[1][7] = (g[1][7][0] & ~8, g[1][7][1], g[1][7][2])
    stim.island(g)
    exp += a[2]
    frm0, nm0 = cnt(dut, "cnt_frm"), cnt(dut, "cnt_nomark")
    out = await run(dut, stim)
    assert out == exp, (out, exp)
    assert cnt(dut, "cnt_frm") - frm0 == 3, cnt(dut, "cnt_frm") - frm0
    assert cnt(dut, "cnt_nomark") - nm0 == 3, cnt(dut, "cnt_nomark") - nm0
    dut._log.info("violations in unmarked islands still counted: 3 framing errors")
