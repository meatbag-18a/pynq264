"""Bench `enc_core`: rtl/enc/enc_top.v with the real h264_core, end to end at small frame
sizes: the bench writes source frames MB-tiled into the DDR model's input buffers and hands
them over as the video half does; the PS side reads the index and the NAL ring as the pump
does (enctb.py). FCLK0 10 ns, core clock 13.954 ns. Random AXI stalls and latency on all
four channels.

Reference: the model encoder of the core benches (sim/h264/models: me.encode_i_frame /
encode_p_frame, bitstream / check_pframes for the slice NAL), which sim/h264 `core` checks
the stand-alone core against byte for byte. Per frame:
  * the slice NAL read from the ring == the model's, byte for byte; index fields (IDR,
    frame_num, idr_pic_id, QP, bits = 8 x bytes, intra / skip counts) as the sequencer model
    and the encoder model say;
  * the reconstruction the core wrote to its reference frame in DDR == the model's;
then per sequence: SPS/PPS from sim/hardh264/h264hdr.py W H --num-ref-frames 1
--deblocking-off + the NALs in ring order, decoded by ffmpeg (-xerror, explode): silent, and
equal to the reconstruction read from DDR, frame for frame.

The frames, their parameters and the NALs go to $ENC_DUMP (default
build/enc/enc_core_dump.pkl) for the bench `core_ref`, which runs h264_core stand-alone on
the same input and compares the NALs.

e1_ip_64x48      4 x 3 MBs, 9 frames, IDR every 6, pan, QP changing every frame.
e2_qcif          176 x 144 (11 x 9 MBs): IDR + 2 P, moving object.
e3_stall_abort   4 x 3 MBs, WD_LIMIT 3000: the reference reads of one P picture are held
                 back until the core's watchdog drops it; the entry waits for the open reads
                 to drain: error entry, next frame IDR, then P;
                 the stream without the dropped frame decodes to the reconstruction.
e4_reset_queue   3 x 2 MBs: a soft reset in the middle of a P picture (AXI drains), Start
                 again, then three frames queued back to back (the encoder never idle).
"""
import os
import pickle
import random
import subprocess
import tempfile
from pathlib import Path

import cocotb
from cocotb.triggers import RisingEdge

import bitstream as bs
import check_pframes as cp
import intra
import me
import mvpred
import pseq
import refstore

from enctb import *     # noqa: F401,F403
from enctb import EncTb, v

SEED = int(os.environ.get("ENC_SEED", "1"))
ROOT = Path(__file__).resolve().parents[2]
DUMP = Path(os.environ.get("ENC_DUMP", ROOT / "build/enc/enc_core_dump.pkl"))
dump = {}


def tiles(pic):
    return b"".join(refstore.pack_mb(pic, x, y) for y in range(pic.mbh) for x in range(pic.mbw))


def tiles_to_yuv(data, mbw, mbh):
    pic = intra.Pic(mbw, mbh)
    for k in range(mbw * mbh):
        luma, cb, cr = refstore.unpack_mb(data[384 * k:384 * k + 384])
        mx, my = k % mbw, k // mbw
        for i, s in enumerate(luma):
            pic.y.put(16 * mx + i % 16, 16 * my + i // 16, s)
        for pl, src in ((pic.u, cb), (pic.v, cr)):
            for i, s in enumerate(src):
                pl.put(8 * mx + i % 8, 8 * my + i // 8, s)
    return pic.yuv()


def me_of(core):
    """(me.MeParams, me.CoarseState or None) of the h264_core instance `core`, from its
    parameters ODD_MV, ME_RING, ME_COARSE, as the sim/h264 core bench does (pseq.odd_of,
    pseq.coarse_of). ENC_ODD (a me.PATTERNS name, "" = even search), if set, must agree."""
    return pseq.coarse_of(core, "ME_COARSE", odd=pseq.odd_of(core, "ENC_ODD", "ODD_MV", "ME_RING"))


class Seq:
    """The sequencer's decisions and the model encoder, frame by frame. core: the
    h264_core instance (its motion-search parameters select the model's). Make a new Seq
    after every reset of the core (the coarse-search state starts at the reset)."""

    def __init__(self, mbw, mbh, idr_interval, core):
        self.mbw, self.mbh, self.idr_interval = mbw, mbh, idr_interval
        self.mvctx, self.colmv = mvpred.MvContext(mbw, mbh), mvpred.ColMvStore(mbw * mbh)
        self.p, coarse = me_of(core)
        if coarse is not None:
            self.colmv.coarse = coarse
        self.first, self.need_idr, self.since, self.idrs, self.fn, self.pp = True, False, 0, 0, 0, 0
        self.ref = None
        self.frames = []
        self.dropped = False            # the last frame was dropped (the core's coarse state was reset)

    def encode(self, src, qp, aborted=False):
        mbw, mbh = self.mbw, self.mbh
        idr = self.first or self.need_idr or (self.idr_interval and self.since >= self.idr_interval)
        fn = 0 if idr else (self.fn + 1) & 15
        f = dict(mbw=mbw, mbh=mbh, qp=qp, idr=int(idr), fn=fn, id=self.idrs, src=src.yuv(),
                 rec_base=REF0 + STRIDE * self.pp, ref_base=REF0 + STRIDE * (1 - self.pp), aborted=aborted,
                 after_drop=self.dropped)
        self.dropped = aborted
        if aborted and getattr(self.colmv, "coarse", None) is not None:
            # the core drops a frame with a one-cycle pipeline reset (prst in h264_core.v),
            # which also resets p_s1's coarse-search state (p_coarse.v: gmv, vote, probe
            # counters): the model starts a new one
            self.colmv.coarse = me.CoarseState()
        if not aborted:
            fp = bs.FrameParams(mbw, mbh, "I" if idr else "P", idr, fn, self.idrs if idr else 0, qp)
            if idr:
                mbs, rec = me.encode_i_frame(src, qp, self.mvctx, self.colmv)
                f["want"], f["intra"], f["skip"] = bs.slice_nal(fp, mbs), mbw * mbh, 0
            else:
                mbs, rec, decs = me.encode_p_frame(src, self.ref, qp, self.mvctx, self.colmv, self.p)
                want, mbinfo, dis = cp.p_slice_nal(fp, mbs, decs)
                assert not dis, dis[:2]
                kinds = [k for k, _ in mbinfo]
                f["want"], f["skip"] = want, kinds.count(bs.PSKIP)
                f["intra"] = len(kinds) - f["skip"] - kinds.count(bs.P16)
            f["rec"] = rec.yuv()
            self.ref = rec
        self.first, self.need_idr, self.fn, self.pp = False, aborted, fn, self.pp ^ 1
        if idr:
            self.since, self.idrs = 1, self.idrs + 1
        else:
            self.since += 1
        self.frames.append(f)
        return f


def check(tb, e, f, name, recon=True):
    assert not e["err"] and not e["axi"], f"{name}: error entry {e}"
    for k in ("idr", "fn", "qp"):
        assert e[k] == f[k], f"{name}: {k} = {e[k]}, want {f[k]}"
    assert e["id"] == f["id"], f"{name}: idr_pic_id {e['id']}"
    if e["nal"] != f["want"]:
        n = min(len(e["nal"]), len(f["want"]))
        i = next((k for k in range(n) if e["nal"][k] != f["want"][k]), n)
        raise AssertionError(f"{name}: NAL {e['len']} bytes != model {len(f['want'])} bytes, first difference "
                             f"at byte {i}")
    assert e["bits"] == 8 * e["len"] and (e["intra"], e["skip"]) == (f["intra"], f["skip"]), f"{name}: status {e}"
    f["nal"] = e["nal"]
    if recon:
        f["ddr_rec"] = tiles_to_yuv(tb.ddr.read(f["rec_base"], 384 * f["mbw"] * f["mbh"]), f["mbw"], f["mbh"])
        assert f["ddr_rec"] == f["rec"], f"{name}: reconstruction in DDR != model"
    tb.dut._log.info("%s: %s QP %d frame_num %d, %d bytes, %d intra / %d skip of %d MBs, %d cycles (%d per MB)",
                     name, "IDR" if e["idr"] else "P", e["qp"], e["fn"], e["len"], e["intra"], e["skip"],
                     f["mbw"] * f["mbh"], e["cycles"], e["cycles"] // (f["mbw"] * f["mbh"]))


def ffmpeg_check(dut, frames, name):
    """SPS/PPS + the NALs of the frames that were not dropped: silent decode == DDR recon."""
    frames = [f for f in frames if not f["aborted"]]
    f0 = frames[0]
    W, H = 16 * f0["mbw"], 16 * f0["mbh"]
    data = cp.headers(W, H) + b"".join(f["nal"] for f in frames)
    tmp = Path(tempfile.mkdtemp(prefix="enc_", dir=ROOT / "build/enc"))
    path = tmp / "enc.264"
    path.write_bytes(data)
    p = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-xerror", "-err_detect", "explode", "-i", str(path),
                        "-f", "rawvideo", "-pix_fmt", "yuv420p", "-"], capture_output=True)
    path.unlink()
    tmp.rmdir()
    assert p.returncode == 0 and not p.stderr.strip(), f"{name}: ffmpeg: {p.stderr.decode(errors='replace')[:300]}"
    size = W * H * 3 // 2
    assert len(p.stdout) == size * len(frames), f"{name}: ffmpeg decoded {len(p.stdout) // size} of {len(frames)}"
    for i, f in enumerate(frames):
        assert p.stdout[size * i:size * (i + 1)] == f.get("ddr_rec", f["rec"]), \
            f"{name}: frame {i}: ffmpeg decode != reconstruction"
    dut._log.info("%s: ffmpeg decodes %d frames %dx%d (%d bytes) == the reconstruction in DDR", name, len(frames),
                  W, H, len(data))
    dump[name] = [{k: f[k] for k in ("mbw", "mbh", "qp", "idr", "fn", "id", "src", "nal", "after_drop")}
                  for f in frames]
    DUMP.parent.mkdir(parents=True, exist_ok=True)
    old = pickle.loads(DUMP.read_bytes()) if DUMP.exists() else {}      # other tests' sequences stay
    old.update(dump)
    DUMP.write_bytes(pickle.dumps(old))


async def one(tb, s, src, qp, name, pts):
    await tb.wr(NEXT, qp)
    await tb.clocks(12)
    f = s.encode(src, qp)
    assert tb.video.capture(s.mbw, s.mbh, tiles(src), pts) is not None
    e = await tb.get(limit=4000000)
    assert e["pts"] == pts
    check(tb, e, f, name)
    return f


@cocotb.test()
async def e1_ip_64x48(dut):
    tb = EncTb(dut, SEED)
    await tb.hard_reset()
    tb.stalls(0.2, lat=(1, 20), b_delay=(0, 20))
    r = random.Random(SEED)
    s = Seq(4, 3, 6, dut.core)
    await tb.start(qp=30, idr_interval=6)
    qps = [30, 26, 34, 20, 28, 28, 38, 24, 30]
    for i, src in enumerate(cp.content("pan", r, 4, 3, 9, v=(2, -2))):
        await one(tb, s, src, qps[i], f"64x48 f{i}", 9000 + 3000 * i)
    assert [f["idr"] for f in s.frames] == [1, 0, 0, 0, 0, 0, 1, 0, 0]
    ffmpeg_check(dut, s.frames, "e1")
    assert v(dut.sim_n_err) == 0 and tb.axi_idle() and not tb.video.errors
    assert await tb.rd(FRAMES) == 9 and await tb.rd(ABORTS) == 0 and await tb.rd(AXI_ERR) == 0


@cocotb.test()
async def e2_qcif(dut):
    tb = EncTb(dut, SEED + 1)
    await tb.hard_reset()
    tb.stalls(0.1, lat=(1, 12), b_delay=(0, 8))
    r = random.Random(SEED + 1)
    s = Seq(11, 9, 10, dut.core)
    await tb.start(qp=27, idr_interval=10)
    for i, src in enumerate(cp.content("object", r, 11, 9, 3)):
        await one(tb, s, src, 27, f"176x144 f{i}", (1 << 32) + 3000 * i)
    ffmpeg_check(dut, s.frames, "e2")
    assert v(dut.sim_n_err) == 0 and tb.axi_idle() and not tb.video.errors


@cocotb.test()
async def e3_stall_abort(dut):
    tb = EncTb(dut, SEED + 2)
    await tb.hard_reset()
    tb.stalls(0.2, lat=(1, 20), b_delay=(0, 20))
    r = random.Random(SEED + 2)
    s = Seq(4, 3, 0, dut.core)
    await tb.start(qp=24, idr_interval=0, wd_limit=3000)
    srcs = list(cp.content("pan", r, 4, 3, 6, v=(-2, 2)))
    for i in range(3):
        await one(tb, s, srcs[i], 24, f"abort f{i}", 3000 * i)
    # frame 3: the reference reads never come back -> the core's watchdog drops the frame
    tb.ref.hold_r = True
    f = s.encode(srcs[3], 24, aborted=True)
    assert tb.video.capture(4, 3, tiles(srcs[3]), 9000) is not None
    for _ in range(40000):                  # the core gives up after WD_LIMIT clocks without progress
        await RisingEdge(dut.clk)
        if v(dut.st_dropped):
            break
    else:
        raise AssertionError("the core's watchdog did not drop the frame")
    await tb.clocks(200)
    assert await tb.entries() == 0, "entry pushed while reference reads are outstanding"
    tb.ref.hold_r = False                   # DDR answers again: the open reads drain
    e = await tb.get(limit=4000000)
    assert e["err"] and not e["idr"] and e["fn"] == 3, f"dropped frame: {e}"
    dut._log.info("frame 3 dropped by the watchdog: %d NAL bytes in the ring, %d cycles", e["len"], e["cycles"])
    assert await tb.rd(ABORTS) == 1
    for i in (4, 5):
        g = await one(tb, s, srcs[i], 24, f"abort f{i}", 3000 * i)
        assert g["idr"] == (i == 4)
    await tb.clocks(20)
    assert tb.video.released == [g["buf"] for g in tb.video.handed] and len(tb.video.released) == 6
    ffmpeg_check(dut, s.frames, "e3")
    assert v(dut.sim_n_err) == 0 and tb.axi_idle() and not tb.video.errors


@cocotb.test()
async def e4_reset_queue(dut):
    tb = EncTb(dut, SEED + 3)
    await tb.hard_reset()
    tb.stalls(0.3, lat=(1, 30), b_delay=(0, 30))
    r = random.Random(SEED + 3)
    s = Seq(3, 2, 4, dut.core)
    await tb.start(qp=22, idr_interval=4)
    srcs = list(cp.content("pan", r, 3, 2, 7, v=(2, 2)))
    for i in range(2):
        await one(tb, s, srcs[i], 22, f"reset f{i}", 3000 * i)
    ffmpeg_check(dut, s.frames, "e4a")
    # a soft reset in the middle of the third frame (a P picture)
    assert tb.video.capture(3, 2, tiles(srcs[2]), 6000) is not None
    while not (await tb.rd(STATUS)) & ST_BUSY:
        pass
    await tb.clocks(600)
    assert (await tb.rd(STATUS)) & ST_BUSY and await tb.entries() == 0
    await tb.soft_reset(0x30000)
    assert tb.axi_idle(), "AXI bursts open after the soft reset"
    # Start again; three frames queued at once: the encoder runs back to back
    s = Seq(3, 2, 4, dut.core)
    await tb.start(qp=22, idr_interval=4)
    fs = []
    for i in range(3, 6):
        fs.append(s.encode(srcs[i], 22))
        assert tb.video.capture(3, 2, tiles(srcs[i]), 3000 * i) is not None
    for i, f in enumerate(fs):
        e = await tb.get(limit=4000000)
        check(tb, e, f, f"queued f{i}", recon=(i >= 1))
    assert [f["idr"] for f in fs] == [1, 0, 0] and fs[0]["id"] == 0
    f = await one(tb, s, srcs[6], 22, "after the queue", 18000)
    ffmpeg_check(dut, s.frames, "e4b")
    assert v(dut.sim_n_err) == 0 and tb.axi_idle() and not tb.video.errors
