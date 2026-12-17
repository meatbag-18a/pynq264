"""cocotb bench of the S3 bitstream stage (Phase 6b R1): harness
sim/h264/tb/s3_tb.v = h264_slicehdr + h264_mbwriter (sequencer, nC,
Intra4x4 mode prediction) + h264_coef_feed + h264_cavlc + h264_pack_arb +
h264_packer, with a coefficient-buffer BRAM model.

Pictures come from the ffmpeg-checked generator of models/check_streams.py
(random I4x4/I16x16 modes and CBPs, P_16x16 with mvd and residual, P_Skip
runs incl. one ending the slice, intra in P, mb_qp_delta, level escapes).
The bench plays S2 (writes the levels of each MB into a free slot,
waiting for slot_free) and S1 (MB records: modes, mvd = mv - mvp from the
model's MV predictor, P_Skip-MV flag, CBP, TotalCoeff). Every slice NAL
must equal models/bitstream.py's byte for byte; random record gaps and
nal_ready back-pressure; every in-RTL checker at 0.

`highrate` (R1b): I pictures coded by the S1/S2 reference models
(models/intra.py + xform.py) on synthetic noisy/mixed content at QP 8..32,
~670..2,000 bits/MB: cycles/MB, packer words per source, CAVLC tokens and
where the cycles without a packer word go. Select tests with
COCOTB_TEST_FILTER (e.g. =highrate); S3_HIGHRATE_BP=1 reruns each picture
under back-pressure.

Broken variants (must FAIL, sim/h264/run_variant.py s3 PARAM=N, e.g. with
COCOTB_TEST_FILTER=streams): CAVLC_BUG=3 (a multi-word CAVLC token loses
a word under back-pressure), CAVLC_BUG=4 (run piece merged past 32 bits),
FEED_BUG=1 (feeder FIFO overrun when the CAVLC stalls), MBW_BUG=1
(the header merger joins words up to 34 bits).
"""
import random
import sys
from pathlib import Path

import os

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly

sys.path.insert(0, str(Path(__file__).resolve().parent / "models"))
import bitstream as bs  # noqa: E402
from bitstream import FrameParams, I4, I16, P16, PSKIP, ZIGZAG, total_coeff  # noqa: E402
import check_streams as cs  # noqa: E402
import intra  # noqa: E402


def v(s):
    return int(s.value)


def s16(x):
    return x & 0xFFFF


def raster_rows(scan):
    r = [0] * 16
    for i, c in enumerate(scan):
        r[ZIGZAG[i]] = c
    return [sum(s16(r[4 * y + x]) << (16 * x) for x in range(4)) for y in range(4)]


def records(fp, mbs):
    """S1/S2 view of each MB: (record dict, coefficient words {(blk,row): data})."""
    pic = bs.Picture(fp.mbw, fp.mbh)
    out = []
    for addr, mb in enumerate(mbs):
        mbx, mby = addr % fp.mbw, addr // fp.mbw
        rec = dict(kind={I4: 0, I16: 1, P16: 2}[mb.kind], skip=0, modes=0, i16=mb.i16mode, cm=mb.cmode,
                   mvdx=0, mvdy=0, qpd=mb.qp_delta & 0x7F, cbp=mb.cbp(), tc=0)
        if mb.kind == P16:
            mvp = pic.mvp(mbx, mby)
            rec["mvdx"], rec["mvdy"] = (mb.mv[0] - mvp[0]) & 0xFFF, (mb.mv[1] - mvp[1]) & 0xFFF
            rec["skip"] = int(tuple(mb.mv) == pic.skip_mv(mbx, mby))
        rec["modes"] = sum(m << (4 * b) for b, m in enumerate(mb.i4modes))
        tcs = [total_coeff(mb.luma[b][1:] if mb.kind == I16 else mb.luma[b]) for b in range(16)]
        tcs += [total_coeff(mb.cac[c][b][1:]) for c in range(2) for b in range(4)]
        rec["tc"] = sum(t << (5 * i) for i, t in enumerate(tcs))
        words = {}
        for b in range(16):
            for r, d in enumerate(raster_rows(mb.luma[b])):
                words[(b, r)] = d
        for c in range(2):
            for b in range(4):
                for r, d in enumerate(raster_rows(mb.cac[c][b])):
                    words[(16 + 4 * c + b, r)] = d
            words[(25 + c, 0)] = sum(s16(x) << (16 * i) for i, x in enumerate(mb.cdc[c]))
        for r, d in enumerate(raster_rows(mb.dc)):
            words[(24, r)] = d
        # only the coded blocks are read by S3: write just those (bench speed)
        cbp = mb.cbp()
        skip = fp.slice_type == "P" and bs.is_skip(pic, mbx, mby, mb)
        coded = set()
        if not skip:
            coded |= {b for b in range(16) if cbp >> (b >> 2) & 1}
            coded |= {24} if mb.kind == I16 else set()
            coded |= {25, 26} if cbp >> 4 else set()
            coded |= set(range(16, 24)) if cbp >> 4 == 2 else set()
        out.append((rec, {k: d for k, d in words.items() if k[0] in coded}))
        if skip:
            pic.ctx[(mbx, mby)] = bs.Ctx(kind=PSKIP, mv=tuple(mb.mv), ref=0)
        else:
            pic.ctx[(mbx, mby)] = bs.write_mb(bs.BitWriter(), pic, fp, mbx, mby, mb, mb)
    return out


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for n in ("start", "rec_valid", "cb_we", "nal_ready", "rec_kind", "rec_skip", "rec_i4modes",
              "rec_i16mode", "rec_cmode", "rec_mvdx", "rec_mvdy", "rec_qpd", "rec_cbp", "rec_tc",
              "rec_slot", "cb_waddr", "cb_wdata", "mb_width", "mb_height", "slice_p", "idr",
              "frame_num", "idr_pic_id", "qp"):
        getattr(dut, n).value = 0
    dut.rst.value = 1
    for _ in range(3):
        await FallingEdge(dut.clk)
    dut.rst.value = 0


async def run_frame(dut, fp, mbs, rng, p_rec=1.0, p_out=1.0, mb_index0=0):
    """Code one picture; returns (NAL bytes, cycles from start to nal_last)."""
    recs = records(fp, mbs)
    n = len(recs)
    dut.mb_width.value = fp.mbw
    dut.mb_height.value = fp.mbh
    dut.slice_p.value = int(fp.slice_type == "P")
    dut.idr.value = int(fp.idr)
    dut.frame_num.value = fp.frame_num
    dut.idr_pic_id.value = fp.idr_pic_id
    dut.qp.value = fp.qp
    dut.start.value = 1
    await FallingEdge(dut.clk)
    dut.start.value = 0
    out = bytearray()
    wq = []                         # pending coefficient writes of the MB being loaded
    w_mb = 0                        # next MB whose coefficients are written
    written = 0                     # MBs fully written
    r_mb = 0                        # next record to send
    frees = run_frame.frees         # slot_free pulses seen (all frames)
    base = mb_index0                # global MB index of MB 0 (slot = global % 4)
    rec_drive = False
    cyc, done = 0, False
    while not done:
        cyc += 1
        assert cyc < 2000 + 3000 * n, f"timeout: {r_mb}/{n} records, {len(out)} bytes"
        # S2: write coefficients into the slot once it is free
        while not wq and w_mb < n and (base + w_mb) - 4 < frees:
            slot = (base + w_mb) % 4
            wq = [((slot << 7) | (b << 2) | r, d) for (b, r), d in sorted(recs[w_mb][1].items())]
            w_mb += 1
            if not wq:
                written += 1
        if wq:
            a, d = wq.pop(0)
            dut.cb_we.value = 1
            dut.cb_waddr.value = a
            dut.cb_wdata.value = d
            if not wq:
                written += 1
        else:
            dut.cb_we.value = 0
        # S1: records of written MBs
        if not rec_drive and r_mb < written and rng.random() < p_rec:
            rec_drive = True
        if rec_drive:
            rec = recs[r_mb][0]
            dut.rec_valid.value = 1
            dut.rec_kind.value = rec["kind"]
            dut.rec_skip.value = rec["skip"]
            dut.rec_i4modes.value = rec["modes"]
            dut.rec_i16mode.value = rec["i16"]
            dut.rec_cmode.value = rec["cm"]
            dut.rec_mvdx.value = rec["mvdx"]
            dut.rec_mvdy.value = rec["mvdy"]
            dut.rec_qpd.value = rec["qpd"]
            dut.rec_cbp.value = rec["cbp"]
            dut.rec_tc.value = rec["tc"]
            dut.rec_slot.value = (base + r_mb) % 4
        else:
            dut.rec_valid.value = 0
        rdy = 1 if rng.random() < p_out else 0
        dut.nal_ready.value = rdy
        await ReadOnly()
        if rec_drive and v(dut.rec_ready):
            rec_drive = False
            r_mb += 1
        if v(dut.slot_free):
            frees += 1
        if rdy and v(dut.nal_valid):
            d, k = v(dut.nal_data), v(dut.nal_keep)
            out += d.to_bytes(4, "little")[:bin(k).count("1")]
            if v(dut.nal_last):
                done = True
        await FallingEdge(dut.clk)
    dut.rec_valid.value = 0
    dut.cb_we.value = 0
    # the last MBs' slots are freed after the NAL can be complete; settle
    for _ in range(20):
        await ReadOnly()
        if v(dut.slot_free):
            frees += 1
        await FallingEdge(dut.clk)
    run_frame.frees = frees
    assert frees == base + n, f"slot_free pulses {frees}, MBs {base + n}"
    return bytes(out), cyc


run_frame.frees = 0


def check_errors(dut):
    e = {
        "cavlc": v(dut.u_cavlc.u_chk_in.n_err) + v(dut.u_cavlc.u_chk_out.n_err) + v(dut.u_cavlc.u_chk_live.n_err)
        + v(dut.u_cavlc.n_lvl_err),
        "packer": v(dut.u_pk.u_chk_in.n_err) + v(dut.u_pk.u_chk_out.n_err) + v(dut.u_pk.u_chk_live.n_err),
        "arb": v(dut.u_arb.u_chk_own.n_err) + v(dut.u_arb.u_chk_m.n_err)
        + sum(v(dut.u_arb.g_chk[i].u_chk_s.n_err) for i in range(3)),
        "mbwriter": v(dut.u_mbw.u_chk_h.n_err) + v(dut.u_mbw.u_chk_d.n_err) + v(dut.u_mbw.u_chk_r.n_err),
        "feed": v(dut.u_feed.u_chk_c.n_err),
    }
    assert all(x == 0 for x in e.values()), f"checker errors {e}"
    return e


async def sequence(dut, name, seq, mbw, mbh, rng, p_rec, p_out, **genkw):
    frame_num, idr_id = 0, 0
    nb = 0
    stats = []
    for st, idr, qp in seq:
        if idr:
            frame_num = 0
        fp = FrameParams(mbw, mbh, slice_type=st, idr=idr, frame_num=frame_num, idr_pic_id=idr_id, qp=qp)
        if idr:
            idr_id = (idr_id + 1) & 0xFFFF
        mbs = cs.Gen(rng, fp, **genkw).picture(None)
        mbinfo = []
        want = bs.slice_nal(fp, mbs, mbinfo=mbinfo)
        got, cyc = await run_frame(dut, fp, mbs, rng, p_rec, p_out, run_frame.frees)
        if got != want:
            i = next((k for k in range(min(len(got), len(want))) if got[k] != want[k]), min(len(got), len(want)))
            raise AssertionError(f"{name}: frame {st} qp {qp}: NAL differs at byte {i} "
                                 f"(got {len(got)} B, want {len(want)} B): got {got[i:i + 8].hex()} "
                                 f"want {want[i:i + 8].hex()}")
        nb += len(want)
        stats.append((st, len(want), cyc, sum(1 for k, _ in mbinfo if k == PSKIP)))
        frame_num = (frame_num + 1) & 15
    return nb, stats


@cocotb.test()
async def streams(dut):
    """Hand-built pictures (as check_streams.py), byte-exact slice NALs."""
    await setup(dut)
    rng = random.Random(21)
    total = 0
    for i, (name, seq, mbw, mbh, kw) in enumerate(cs.cases(5)):
        if kw.get("diag"):
            kw = dict(kw)                           # diagonal modes: the writer codes any 0..8
        p_rec, p_out = ((1.0, 1.0), (0.5, 0.6), (1.0, 0.3), (0.3, 1.0))[i % 4]
        nb, stats = await sequence(dut, name, seq[:6], mbw, mbh, rng, p_rec, p_out, **kw)
        total += nb
        print(f"s3 {name:28s} {mbw}x{mbh}: {len(stats)} frames, {nb} B NAL, "
              f"skips {[s[3] for s in stats]} ok (rec p {p_rec}, nal_ready p {p_out})")
    e = check_errors(dut)
    print(f"s3 streams: all slice NALs byte-exact ({total} bytes), checkers {e}")


@cocotb.test()
async def throughput(dut):
    """Cycles per MB with no gaps (records always ready, nal_ready = 1);
    the bench's coefficient writes (1 word/cycle) are overlapped."""
    await setup(dut)
    rng = random.Random(22)
    print("s3 throughput (8x4 MBs per frame, steady state incl. frame start/end):")
    for name, seq, kw in (("I, QP 12 dense", [("I", True, 12)], dict(dense=0.95)),
                          ("I, QP 26", [("I", True, 26)], dict()),
                          ("I, QP 0 dense big", [("I", True, 0)], dict(dense=1.0, big=True)),
                          ("P mix QP 26", [("I", True, 26), ("P", False, 26)], dict()),
                          ("P skip-heavy", [("I", True, 26), ("P", False, 26)], dict(p_mix=(0.8, 0.15, 0.05)))):
        nb, stats = await sequence(dut, name, seq, 8, 4, rng, 1.0, 1.0, **kw)
        st, by, cyc, sk = stats[-1]
        print(f"  {name:16s}: {by * 8 / 32:7.1f} bits/MB, {cyc / 32:6.1f} cycles/MB "
              f"(the bench writes coded coefficient rows at 1 word/cycle before the record)")
    check_errors(dut)


# ---------------------------------------------------------------- R1b: high bit rates
class Mon:
    """Per-cycle accounting while `on`: packer words by source, CAVLC
    tokens (issue cycles of its P stage), and why a cycle carries no
    packer word."""

    def __init__(self, dut):
        self.dut, self.on = dut, False
        self.c = dict(cyc=0, sh=0, hdr=0, cav=0, tok=0, stall_pk=0, cav_busy=0, cav_feed=0, hdr_wait=0, plan=0)
        cocotb.start_soon(self.run())

    async def run(self):
        d, c = self.dut, self.c
        while True:
            await ReadOnly()
            if self.on:
                c["cyc"] += 1
                c["tok"] += v(d.u_cavlc.p_issue)
                mv, mr, sr, al = v(d.m_valid), v(d.m_ready), v(d.u_arb.s_ready), v(d.allow)
                if mv and mr:
                    c["sh" if sr & 1 else "hdr" if sr & 2 else "cav"] += 1
                elif mv:
                    c["stall_pk"] += 1
                elif al == 4:
                    # CAVLC's turn, no word: a block in the engine, or the engine waits for input
                    c["cav_busy" if (v(d.u_cavlc.lfull) or v(d.u_cavlc.a_full) or v(d.u_cavlc.pst)
                                     or v(d.u_cavlc.r_busy)) else "cav_feed"] += 1
                elif al == 2:
                    c["hdr_wait"] += 1
                else:
                    c["plan"] += 1
            await FallingEdge(self.dut.clk)


HIGHRATE = [   # (content, QP): synthetic pictures through the intra/transform model (I4x4 decisions)
    ("noisy", 32), ("noisy", 26), ("noisy", 18), ("noisy", 14),
    ("mixed", 20), ("mixed", 15), ("mixed", 11), ("mixed", 8),
]


def model_mbs(kind, qp, mbw, mbh, seed):
    """MB records of one I picture coded by the S1/S2 reference models
    (intra decision + transform/quantisation at QP): realistic level
    statistics at high bit rates."""
    r = random.Random(seed)
    src = intra.synth_picture(r, mbw, mbh, kind)
    outs, _ = intra.encode_frame(src, qp)
    mbs = [intra.mb_record(o) for o in outs]
    for mb in mbs:
        for blk in [b for b in mb.luma] + [mb.dc] + mb.cdc + [b for c in mb.cac for b in c]:
            assert all(abs(x) <= 2063 for x in blk)
    return mbs


@cocotb.test()
async def highrate(dut):
    """R1b: S3 cycles/MB at 600..2,200 bits/MB on model-coded pictures (no
    record gaps, nal_ready = 1), byte-exact, with the word split and where
    the cycles go. S3_HIGHRATE_BP=1 also reruns each picture under
    back-pressure (correctness only)."""
    await setup(dut)
    mon = Mon(dut)
    mbw, mbh = 8, 4
    n = mbw * mbh
    rng = random.Random(23)
    bp = os.environ.get("S3_HIGHRATE_BP", "0") == "1"
    print("s3 highrate (%dx%d MBs, I4x4 decisions from the intra model; per MB):" % (mbw, mbh))
    print("  %-10s %4s %8s %8s | %6s %6s %6s %6s %6s | %6s %6s %6s %6s %6s"
          % ("content", "QP", "bits/MB", "cyc/MB", "sh", "hdr", "cavlc", "words", "tokens",
             "pk-st", "cav", "feed", "hdr-w", "plan"))
    for i, (kind, qp) in enumerate(HIGHRATE):
        fp = FrameParams(mbw, mbh, slice_type="I", idr=True, frame_num=0, idr_pic_id=i, qp=qp)
        mbs = model_mbs(kind, qp, mbw, mbh, 100 + i)
        want = bs.slice_nal(fp, mbs)
        for k in mon.c:
            mon.c[k] = 0
        mon.on = True
        got, cyc = await run_frame(dut, fp, mbs, rng, 1.0, 1.0, run_frame.frees)
        mon.on = False
        assert got == want, f"highrate {kind} QP {qp}: NAL differs (got {len(got)} B, want {len(want)} B)"
        c = mon.c
        words = c["sh"] + c["hdr"] + c["cav"]
        print("  %-10s %4d %8.0f %8.1f | %6.2f %6.1f %6.1f %6.1f %6.1f | %6.1f %6.1f %6.1f %6.1f %6.1f"
              % (kind, qp, len(want) * 8 / n, cyc / n, c["sh"] / n, c["hdr"] / n, c["cav"] / n, words / n,
                 c["tok"] / n, c["stall_pk"] / n, c["cav_busy"] / n, c["cav_feed"] / n,
                 c["hdr_wait"] / n, c["plan"] / n))
        if bp:
            got, _ = await run_frame(dut, fp, mbs, rng, 0.5, 0.4, run_frame.frees)
            assert got == want, f"highrate {kind} QP {qp} (back-pressure): NAL differs"
    print("  packer words/MB: sh slice header, hdr MB writer, cavlc CAVLC; tokens = CAVLC issue cycles;")
    print("  cycles without a packer word:")
    print("  pk-st packer not ready, cav CAVLC's turn with a block in the engine, feed CAVLC's turn")
    print("  with the engine empty, hdr-w MB header's turn without a word, plan no transaction planned")
    e = check_errors(dut)
    print(f"s3 highrate: all slice NALs byte-exact, checkers {e}")
