"""Whole-core smoke bench (Phase 6b R4): rtl/h264/h264_core.v under Icarus,
small pictures, against the reference models.

Per frame: the control fields and a start pulse, then the source as spec
4.1 pixel beats (96 per MB, pix_sof / pix_eol) with optional random gaps;
NAL words and recon blocks are taken with optional random back-pressure.
Checked per frame:
  * the slice NAL == models/bitstream.py's slice_nal() of the model encode
    (models/intra.py encode_frame: S1 decision + S2 levels), byte for byte;
  * the recon (rec_*) == the model's reconstruction;
  * status: st_bits == 8 * NAL bytes, st_mb_count / st_intra_count == MBs,
    no error flag (slice_type P: err_unsupported only, coded as I);
  * every SIM checker in the core and its blocks at 0 (sim_n_err).
Then all frames of a shape are decoded by ffmpeg (SPS/PPS from bitstream.py
headers(): num_ref_frames 1, deblocking off): no message, output == recon.

t4_abort: a frame with a misplaced pix_eol must be dropped (done with
st_dropped, err_framing), and the next IDR frame must come out exact.

Track P (phase 2): the reference store is the refmem.py memory model on
both spec 4.2 channels (random latency, gaps, poison); every picture's
recon is written to rec_base and P pictures read ref_base (refstore.AddrMap
ping-pong). P sequences (t6, t7) come from the model encoder
(me.encode_i_frame / encode_p_frame on check_pframes content, IDR every
10); the expected P slice is check_pframes.p_slice_nal of the model's
records. recon is checked on the rec_* monitor (no back-pressure there:
p_recwr's input).
t5_watchdog: wd_limit 16 must drop a frame (err_watchdog); the next IDR is exact.
t8_static: a frozen testsrc2 crop; P pictures 2.. must be >= 99 % P_Skip (st_skip_count).

Select tests with COCOTB_TEST_FILTER; CORE_SEED sets the seed.
"""
import os
import random
import subprocess
import sys
import tempfile
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly

sys.path.insert(0, str(Path(__file__).resolve().parent / "models"))
import bitstream as bs  # noqa: E402
import check_pframes as cp  # noqa: E402
import intra  # noqa: E402
import me  # noqa: E402
import mvpred  # noqa: E402
import refstore  # noqa: E402
from refmem import RefMem  # noqa: E402

MEM = 1 << 22

SEED = int(os.environ.get("CORE_SEED", "1"))
# Odd integer MVs (task Q2): CORE_ODD=<me.PATTERNS name> with the core at ODD_MV=1 ME_RING=<n>, e.g.
#   CORE_ODD=r1 sim/h264/run_variant.py core ODD_MV=1 ME_RING=1 --expect-pass
import pseq  # noqa: E402
ODD = pseq.odd_of(cocotb.top, "CORE_ODD", "ODD_MV", "ME_RING")     # from the DUT; CORE_ODD only cross-checks


def v(s):
    return int(s.value)


def pack(vals):
    w = 0
    for i, x in enumerate(vals):
        w |= (x & 0xFF) << (8 * i)
    return w


class Frame:
    def __init__(self, r, mbw, mbh, qp, content="mixed", idr=True, frame_num=0, idr_pic_id=0, p_slice=False,
                 bad_eol_mb=None):
        self.mbw, self.mbh, self.qp = mbw, mbh, qp
        self.idr, self.frame_num, self.idr_pic_id, self.p_slice = idr, frame_num, idr_pic_id, p_slice
        self.src = intra.synth_picture(r, mbw, mbh, content)
        self.outs, self.rec = intra.encode_frame(self.src, qp, "model")
        fp = bs.FrameParams(mbw, mbh, idr=idr, frame_num=frame_num, idr_pic_id=idr_pic_id, qp=qp)
        self.want = bs.slice_nal(fp, [intra.mb_record(mo) for mo in self.outs])
        self.bad_eol_mb = bad_eol_mb
        self.n_intra, self.n_skip = mbw * mbh, 0
        self.ref_base, self.rec_base = 0, 0x1000
        self.make_beats()

    def make_beats(self):
        mbw, mbh, bad_eol_mb = self.mbw, self.mbh, self.bad_eol_mb
        self.beats = []
        s = self.src
        for mby in range(mbh):
            for mbx in range(mbw):
                X, Y = 16 * mbx, 16 * mby
                mb = []
                for row in range(16):
                    for bx in range(4):
                        mb.append(pack(s.y.row(X + 4 * bx, Y + row, 4)))
                for pl in (s.u, s.v):
                    for row in range(8):
                        for bx in range(2):
                            mb.append(pack(pl.row(8 * mbx + 4 * bx, 8 * mby + row, 4)))
                m = mby * mbw + mbx
                for i, d in enumerate(mb):
                    sof = m == 0 and i == 0
                    eol = i == 95 and (mbx == mbw - 1 or m == bad_eol_mb)
                    self.beats.append((d, sof, eol))
        self.nal = bytearray()
        self.rtl_rec = intra.Pic(mbw, mbh)
        self.n_rec = 0


class PSeqFrame(Frame):
    """A picture of a model I/P sequence (no synth: the fields are set by
    p_sequence)."""

    def __init__(self, mbw, mbh, qp, src, idr, frame_num, idr_pic_id, p_slice, want, rec, n_intra, n_skip):
        self.mbw, self.mbh, self.qp = mbw, mbh, qp
        self.idr, self.frame_num, self.idr_pic_id, self.p_slice = idr, frame_num, idr_pic_id, p_slice
        self.src, self.want, self.rec = src, want, rec
        self.n_intra, self.n_skip = n_intra, n_skip
        self.bad_eol_mb = None
        self.make_beats()
        self.nal = bytearray()
        self.rtl_rec = intra.Pic(mbw, mbh)
        self.n_rec = 0
        self.outs = None


# ME_COARSE = 1 (toplevel parameter): the model's parameters and the
# coarse-search state, which lives from the DUT's reset on (Bench.reset)
COARSE = {"p": None, "st": None}


def pseq_params():
    return me.MeParams(even_only=False, pattern=ODD) if ODD else me.MeParams()


def p_sequence(r, mbw, mbh, n, qp, kind, kw=None, idr_interval=10, base=0x1000, srcs=None):
    """Model I/P sequence (IDR every idr_interval) of check_pframes content
    (or of the pictures srcs), with ping-pong reference buffers.
    -> [PSeqFrame]"""
    mvctx, colmv = mvpred.MvContext(mbw, mbh), mvpred.ColMvStore(mbw * mbh)
    if COARSE["st"]:
        colmv.coarse = COARSE["st"]
    am = refstore.AddrMap(mbw, mbh, base=base)
    out, ref, fn, idrs = [], None, 0, 0
    for i, src in enumerate(srcs if srcs is not None else cp.content(kind, r, mbw, mbh, n, **(kw or {}))):
        idr = i % idr_interval == 0
        if idr:
            fn = 0
        fp = bs.FrameParams(mbw, mbh, "I" if idr else "P", idr, fn, idrs if idr else 0, qp)
        if idr:
            mbs, rec = me.encode_i_frame(src, qp, mvctx, colmv)
            want, n_intra, n_skip = bs.slice_nal(fp, mbs), mbw * mbh, 0
        else:
            mbs, rec, decs = me.encode_p_frame(src, ref, qp, mvctx, colmv, COARSE["p"] or pseq_params())
            want, mbinfo, dis = cp.p_slice_nal(fp, mbs, decs)
            assert not dis, dis[:2]
            kinds = [k for k, _ in mbinfo]
            n_skip = kinds.count(bs.PSKIP)
            n_intra = len(kinds) - n_skip - kinds.count(bs.P16)
        f = PSeqFrame(mbw, mbh, qp, src, idr, fn, idrs if idr else 0, not idr, want, rec, n_intra, n_skip)
        f.ref_base, f.rec_base = am.bases(i)
        out.append(f)
        if idr:
            idrs += 1
        fn = (fn + 1) & 15
        ref = rec
    return out


class Bench:
    def __init__(self, dut, r, p_in=1.0, p_nal=1.0, p_rec=1.0):
        """p_rec: memory-model readiness (request / write-data ready) and
        1 - read-data gap probability; 1.0 = no gaps (latency 10-60 always)."""
        self.dut, self.r = dut, r
        self.p_in, self.p_nal, self.p_rec = p_in, p_nal, p_rec
        self.cyc = 0

    async def reset(self):
        d = self.dut
        cocotb.start_soon(Clock(d.clk, 10, unit="ns").start())
        for s in (d.start, d.mb_width, d.mb_height, d.qp, d.slice_type, d.idr, d.frame_num, d.idr_pic_id,
                  d.wd_limit, d.pix_valid, d.pix_data, d.pix_sof, d.pix_eol, d.nal_ready, d.ref_base, d.rec_base):
            s.value = 0
        d.rst.value = 1
        import pseq
        COARSE["p"], COARSE["st"] = pseq.coarse_of(d, "ME_COARSE", odd=ODD)
        self.mem = RefMem(d, MEM, seed=self.r.randrange(1 << 30), gap=1.0 - self.p_rec, req_ready=self.p_rec,
                          wr_ready=self.p_rec)
        self.mem.start()
        for _ in range(4):
            await FallingEdge(d.clk)
        d.rst.value = 0
        await FallingEdge(d.clk)

    def rec_beat(self, f):
        d = self.dut
        b, mx, my, data = v(d.rec_blk), v(d.rec_mbx), v(d.rec_mby), v(d.rec_data)
        assert b < 24 and mx < f.mbw and my < f.mbh, f"recon beat out of range: blk {b} MB ({mx},{my})"
        s = [(data >> (8 * k)) & 0xFF for k in range(16)]
        if b < 16:
            bx, by = intra.blk_xy(b)
            pl, x0, y0 = f.rtl_rec.y, 16 * mx + 4 * bx, 16 * my + 4 * by
        else:
            c = (b - 16) & 3
            pl = f.rtl_rec.u if b < 20 else f.rtl_rec.v
            x0, y0 = 8 * mx + 4 * (c & 1), 8 * my + 4 * (c >> 1)
        for k in range(16):
            pl.put(x0 + k % 4, y0 + k // 4, s[k])
        f.n_rec += 1

    async def frame(self, f, timeout_per_mb=3000, wd_limit=0):
        d, r = self.dut, self.r
        while True:
            await ReadOnly()
            if not v(d.busy):
                break
            await FallingEdge(d.clk)
            self.cyc += 1
        await FallingEdge(d.clk)
        d.mb_width.value, d.mb_height.value, d.qp.value = f.mbw, f.mbh, f.qp
        d.slice_type.value = int(f.p_slice)
        d.idr.value, d.frame_num.value, d.idr_pic_id.value = int(f.idr), f.frame_num & 15, f.idr_pic_id
        d.wd_limit.value = wd_limit
        d.ref_base.value, d.rec_base.value = f.ref_base, f.rec_base
        if f.idr:
            self.mem.mem.poison()   # a new sequence: nothing before it may be read
        d.start.value = 1
        await FallingEdge(d.clk)
        d.start.value = 0
        t0 = self.cyc
        bi = 0
        limit = timeout_per_mb * f.mbw * f.mbh + 5000
        cyc = 0
        pv = False
        while True:
            # valid is held until the beat is taken; gaps only between beats
            pv = bi < len(f.beats) and (pv or r.random() < self.p_in)
            d.pix_valid.value = int(pv)
            if pv:
                dd, sof, eol = f.beats[bi]
                d.pix_data.value, d.pix_sof.value, d.pix_eol.value = dd, int(sof), int(eol)
            nr = int(r.random() < self.p_nal)
            d.nal_ready.value = nr
            await ReadOnly()
            if pv and v(d.pix_ready):
                bi += 1
                pv = False
            if nr and v(d.nal_valid):
                k = v(d.nal_keep)
                f.nal += v(d.nal_data).to_bytes(4, "little")[:bin(k).count("1")]
            if v(d.rec_valid):
                self.rec_beat(f)
            done = v(d.done)
            await FallingEdge(d.clk)
            self.cyc += 1
            cyc += 1
            if done:
                break
            assert cyc < limit, f"frame not done after {cyc} cycles (beat {bi}/{len(f.beats)}, " \
                                f"{len(f.nal)} NAL bytes, {f.n_rec} recon blocks)"
        d.pix_valid.value = 0
        f.cycles = self.cyc - t0
        return f

    def check(self, f, name):
        d = self.dut
        nmb = f.mbw * f.mbh
        assert v(d.sim_n_err) == 0, f"{name}: {v(d.sim_n_err)} checker errors"
        assert not v(d.st_dropped), f"{name}: frame dropped (framing {v(d.err_framing)}, wd {v(d.err_watchdog)})"
        assert not (v(d.err_framing) or v(d.err_overflow) or v(d.err_watchdog)), f"{name}: error flag"
        assert not v(d.err_unsupported), f"{name}: err_unsupported"
        assert not self.mem.errors, f"{name}: memory model: {self.mem.errors[:2]}"
        assert f.n_rec == 24 * nmb, f"{name}: {f.n_rec} recon blocks, want {24 * nmb}"
        assert f.rtl_rec.yuv() == f.rec.yuv(), f"{name}: recon != model"
        if bytes(f.nal) != f.want:
            i = next((k for k in range(min(len(f.nal), len(f.want))) if f.nal[k] != f.want[k]),
                     min(len(f.nal), len(f.want)))
            raise AssertionError(f"{name}: NAL {len(f.nal)} bytes != model {len(f.want)} bytes, first "
                                 f"difference at byte {i}: rtl {bytes(f.nal[i:i + 8]).hex()} "
                                 f"model {f.want[i:i + 8].hex()}")
        assert v(d.st_bits) == 8 * len(f.nal), f"{name}: st_bits {v(d.st_bits)} != {8 * len(f.nal)}"
        assert v(d.st_mb_count) == nmb and v(d.st_intra_count) == f.n_intra and v(d.st_skip_count) == f.n_skip, \
            f"{name}: MB counts {v(d.st_mb_count)} / {v(d.st_intra_count)} / {v(d.st_skip_count)}, " \
            f"want {nmb} / {f.n_intra} / {f.n_skip}"
        if f.outs is None:
            d._log.info("%s: %dx%d MBs QP %d %s: %d bytes (%.0f bits/MB), %d intra, %d P_Skip, %d P16, "
                        "%d cycles (%.1f cycles/MB), st_max_mb_cycles %d", name, f.mbw, f.mbh, f.qp,
                        "P" if f.p_slice else "IDR" if f.idr else "I", len(f.nal), 8 * len(f.nal) / nmb,
                        f.n_intra, f.n_skip, nmb - f.n_intra - f.n_skip, f.cycles, f.cycles / nmb,
                        v(d.st_max_mb_cycles))
            return
        kinds = [mo.dec.kind for mo in f.outs]
        d._log.info("%s: %dx%d MBs QP %d %s: %d bytes (%.0f bits/MB), %d I4x4 + %d I16, %d cycles "
                    "(%.1f cycles/MB), st_cycles %d, st_max_mb_cycles %d", name, f.mbw, f.mbh, f.qp,
                    "IDR" if f.idr else "non-IDR", len(f.nal), 8 * len(f.nal) / nmb, kinds.count(intra.I4),
                    kinds.count(intra.I16), f.cycles, f.cycles / nmb, v(d.st_cycles), v(d.st_max_mb_cycles))


def ffmpeg_check(dut, frames):
    """frames: one coded sequence (same shape, starting with an IDR)."""
    f0 = frames[0]
    data = bytearray(bs.headers(bs.FrameParams(f0.mbw, f0.mbh)))
    for f in frames:
        data += f.nal
    tmp = Path(tempfile.mkdtemp(prefix="r4_", dir="/tmp/claude-1000"))
    path = tmp / "core.264"
    path.write_bytes(bytes(data))
    p = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-xerror", "-err_detect", "explode", "-i",
                        str(path), "-f", "rawvideo", "-pix_fmt", "yuv420p", "-"], capture_output=True)
    path.unlink()
    tmp.rmdir()
    assert p.returncode == 0 and not p.stderr.strip(), f"ffmpeg: {p.stderr.decode(errors='replace')[:300]}"
    size = 384 * f0.mbw * f0.mbh
    assert len(p.stdout) == size * len(frames), f"ffmpeg decoded {len(p.stdout) // size} of {len(frames)}"
    for i, f in enumerate(frames):
        assert p.stdout[size * i:size * (i + 1)] == f.rtl_rec.yuv(), f"frame {i}: ffmpeg decode != RTL recon"
    dut._log.info("ffmpeg: %d frames %dx%d MBs decode == RTL recon", len(frames), f0.mbw, f0.mbh)


def sequence(r, mbw, mbh, n, idr_interval, qps, contents, p_slice_at=None):
    frames, fn, idrs = [], 0, 0
    for i in range(n):
        idr = i % idr_interval == 0
        if idr:
            fn = 0
        frames.append(Frame(r, mbw, mbh, qps[i % len(qps)], contents[i % len(contents)], idr=idr, frame_num=fn,
                            idr_pic_id=idrs if idr else 0, p_slice=(i == p_slice_at)))
        if idr:
            idrs += 1
        fn = (fn + 1) & 15
    return frames


@cocotb.test()
async def t1_smoke(dut):
    """3x2 MBs, QP 28, one IDR frame, no gaps or back-pressure."""
    r = random.Random(SEED)
    b = Bench(dut, r)
    await b.reset()
    frames = sequence(r, 3, 2, 1, 1, [28], ["mixed"])
    for i, f in enumerate(frames):
        await b.frame(f)
        b.check(f, f"smoke f{i}")
    ffmpeg_check(dut, frames)


@cocotb.test()
async def t2_frames(dut):
    """3x2 MBs, 4 frames (IDR, I, I, IDR), QPs across the range, random
    input gaps, NAL back-pressure and memory gaps."""
    r = random.Random(SEED + 1)
    b = Bench(dut, r, 0.8, 0.7, 0.7)
    await b.reset()
    frames = sequence(r, 3, 2, 4, 3, [r.randrange(52) for _ in range(4)], ["mixed", "noisy", "flat", "mixed"])
    for i, f in enumerate(frames):
        await b.frame(f)
        b.check(f, f"frames f{i}")
    ffmpeg_check(dut, frames)


@cocotb.test()
async def t3_shapes(dut):
    """1x1, 1x3, 4x1 and 4x3 MBs (one IDR + one I frame each), random QP,
    content, gaps and back-pressure."""
    r = random.Random(SEED + 2)
    b = Bench(dut, r, 0.9, 0.6, 0.8)
    await b.reset()
    for mbw, mbh in ((1, 1), (1, 3), (4, 1), (4, 3)):
        frames = sequence(r, mbw, mbh, 2, 2, [r.randrange(52), r.randrange(52)],
                          [r.choice(("mixed", "noisy", "flat")) for _ in range(2)])
        for i, f in enumerate(frames):
            await b.frame(f)
            b.check(f, f"{mbw}x{mbh} f{i}")
        ffmpeg_check(dut, frames)


@cocotb.test()
async def t4_abort(dut):
    """A frame with a misplaced pix_eol is dropped (err_framing, st_dropped,
    done); the input skips to the next pix_sof; the next IDR is exact."""
    r = random.Random(SEED + 3)
    b = Bench(dut, r, 0.9, 0.8, 0.8)
    await b.reset()
    good0 = Frame(r, 3, 2, 30, "mixed")
    await b.frame(good0)
    b.check(good0, "abort f0")
    bad = Frame(r, 3, 2, 30, "mixed", idr=False, frame_num=1, bad_eol_mb=1)
    await b.frame(bad)
    d = dut
    assert v(d.st_dropped) and v(d.err_framing), "bad frame not dropped"
    dut._log.info("bad frame dropped after %d cycles, %d NAL bytes, %d recon blocks", bad.cycles, len(bad.nal),
                  bad.n_rec)
    # the rest of the bad frame's beats are still pending at the source: the
    # core drops them (I_SYNC) up to the next sof; the bench simply moves on
    good1 = Frame(r, 3, 2, 24, "noisy", idr=True, idr_pic_id=1)
    await b.frame(good1)
    b.check(good1, "abort f2")
    ffmpeg_check(dut, [good1])


@cocotb.test()
async def t5_watchdog(dut):
    """wd_limit = 16: the core's own watchdog fires (more than 16 unstalled
    cycles without a pixel / MB / NAL transfer happen within the first few
    MBs) and drops the frame (err_watchdog, st_dropped, done); the next IDR
    with the watchdog off is exact."""
    r = random.Random(SEED + 4)
    b = Bench(dut, r)
    await b.reset()
    f0 = Frame(r, 3, 2, 26, "mixed")
    await b.frame(f0, wd_limit=16)
    d = dut
    assert v(d.st_dropped) and v(d.err_watchdog) and not v(d.err_framing), \
        f"watchdog: dropped {v(d.st_dropped)} wd {v(d.err_watchdog)} framing {v(d.err_framing)}"
    dut._log.info("frame dropped by the watchdog after %d cycles (%d NAL bytes, %d recon blocks)", f0.cycles,
                  len(f0.nal), f0.n_rec)
    f1 = Frame(r, 3, 2, 26, "noisy", idr=True, idr_pic_id=1)
    await b.frame(f1)
    b.check(f1, "watchdog f1")
    ffmpeg_check(dut, [f1])


@cocotb.test()
async def t6_p_smoke(dut):
    """P pictures: 3x2 MBs, a pan by (2, -2) per picture, IDR + 5 P, QP 28,
    no gaps; every NAL byte-exact, recon exact, ffmpeg decode == recon."""
    r = random.Random(SEED + 5)
    b = Bench(dut, r)
    await b.reset()
    frames = p_sequence(r, 3, 2, 6, 28, "pan", {"v": (2, -2)})
    for i, f in enumerate(frames):
        await b.frame(f)
        b.check(f, f"p_smoke f{i}")
    ffmpeg_check(dut, frames)


@cocotb.test()
async def t7_p_sequences(dut):
    """P sequences of several contents and shapes (static + noise, object,
    cuts, odd pan, 1-MB-wide), IDR at picture 10 in one of them, random
    input gaps, NAL back-pressure, memory latency and gaps."""
    r = random.Random(SEED + 6)
    b = Bench(dut, r, 0.9, 0.7, 0.8)
    await b.reset()
    cases = [(4, 3, 7, 34, "object", {}), (2, 2, 12, 20, "noisy_static", {"noise": 2}),
             (3, 3, 7, 40, "cuts", {}), (1, 3, 5, 24, "pan", {"v": (3, 1)}), (4, 1, 5, 12, "pan", {"v": (-4, 0)})]
    if ODD:
        cases += [(5, 3, 5, 26, "pan", {"v": (1, 0)}), (4, 4, 5, 30, "pan", {"v": (-5, 3)}),
                  (5, 3, 5, 18, "object", {"v": (1, 3), "objects": 3})]
    for mbw, mbh, n, qp, kind, kw in (cases if ODD else cases[:n_cases()]):
        frames = p_sequence(r, mbw, mbh, n, qp, kind, kw)
        for i, f in enumerate(frames):
            await b.frame(f)
            b.check(f, f"{kind} {mbw}x{mbh} f{i}")
        ffmpeg_check(dut, frames)


# t8_static: a crop of testsrc2 frame 0 (eval_6b.py's "static" source),
# frozen. MB (x, y) of the crop = MB (STATIC_X + x, STATIC_Y + y) at 1080p.
STATIC_X, STATIC_Y, STATIC_W, STATIC_H = 0, 28, 8, 4


def testsrc2_crop(mbx, mby, mbw, mbh):
    """Frame 0 of the 1080p testsrc2 (yuv420p), MB area (mbx, mby, mbw, mbh)."""
    w, h = 16 * mbw, 16 * mbh
    p = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=30",
                        "-frames:v", "1", "-vf", f"format=yuv420p,crop={w}:{h}:{16 * mbx}:{16 * mby}",
                        "-f", "rawvideo", "-pix_fmt", "yuv420p", "-"], capture_output=True, check=True)
    b = p.stdout
    assert len(b) == w * h * 3 // 2, len(b)
    return intra.Pic(mbw, mbh, b[:w * h], b[w * h:w * h * 5 // 4], b[w * h * 5 // 4:])


@cocotb.test()
async def t8_static(dut):
    """Frozen desktop-like picture (testsrc2 frame 0, STATIC_* crop), QP 26,
    IDR + 3 P: the P pictures from the second on must be >= 99 % P_Skip
    (st_skip_count). With the untuned SKIP_SAD_THR (Qstep/8) flat areas
    left with a small DC offset by the I picture were re-coded as intra
    in every P picture (docs/phases/06b-results.md, static content)."""
    r = random.Random(SEED + 7)
    b = Bench(dut, r)
    await b.reset()
    pic = testsrc2_crop(STATIC_X, STATIC_Y, STATIC_W, STATIC_H)
    frames = p_sequence(r, STATIC_W, STATIC_H, 4, 26, None, srcs=[pic] * 4)
    nmb = STATIC_W * STATIC_H
    for i, f in enumerate(frames):
        await b.frame(f)
        b.check(f, f"static f{i}")
        if i >= 2:
            skip = v(dut.st_skip_count)
            assert skip * 100 >= 99 * nmb, f"static f{i}: {skip} of {nmb} MBs P_Skip, want >= 99 %"
    ffmpeg_check(dut, frames)


@cocotb.test()
async def t9_coarse(dut):
    """ME_COARSE = 1 only: a pan by a probe MV (pseq.probe_pan), 6x4 MBs,
    IDR + 4 P, QP 26: the probe finds the pan in the first P picture, the
    gmv candidate spreads it in the next ones. NALs byte-exact, recon
    exact, ffmpeg decode == recon."""
    import pseq
    r = random.Random(SEED + 8)
    b = Bench(dut, r)
    await b.reset()
    if not COARSE["st"]:
        dut._log.info("ME_COARSE = 0: nothing to do")
        return
    v, n = pseq.probe_pan(6, 4, every=bool(ODD))
    frames = p_sequence(r, 6, 4, 5, 26, "pan", {"v": v})
    assert sum(f.n_intra for f in frames[2:]) < 3 * 24 // 2, "the pan is not found: the test is void"
    for i, f in enumerate(frames):
        await b.frame(f)
        b.check(f, f"coarse f{i}")
    ffmpeg_check(dut, frames)


def n_cases():
    return int(os.environ.get("CORE_P_CASES", "5"))
