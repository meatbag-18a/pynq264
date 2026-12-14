"""Integration bench S1 -> S2 for intra pictures (Phase 6b R3): s1_intra
(intra analysis + mode decision on source pixels) -> s2_ipred (prediction
from reconstruction, wavefront scheduler) -> s2_xform (transform loop).
Harness sim/h264/tb/intra_tb.v (context store model with an S1 and an S2
read port).

Whole pictures (64x48, 176x144 and odd shapes) are encoded MB by MB from
source only: the frame command and the source go in, S1 decides, S2
predicts / transforms / reconstructs. Checked against the models
(intra.decide_mb + encode_frame, xform): every S1 record (type, all modes)
and S1's three costs (I4x4, I16, chroma) bit-exact, every s2_xform input
row (source, prediction), level row and reconstructed block, issue-after-
dependency order, 0 protocol-checker errors; then the RTL's levels and S1's
modes are written as a stream (bitstream.py) and ffmpeg's decode must equal
the RTL reconstruction (first end-to-end conformance of the new RTL).
Also measured: cycles per MB through S1 + S2 for I4x4- and I16-heavy
content.
"""
import os
import random

import cocotb

from test_s2_ipred import Bench, Job, ffmpeg_check, n
import intra

SEED = int(os.environ.get("IP_SEED", "1"))


@cocotb.test()
async def t1_smoke(dut):
    """64x48 picture, QP 28, no gaps or back-pressure."""
    r = random.Random(SEED)
    b = Bench(dut, r, 1, 1, 1, 1)
    await b.reset()
    jobs = [Job(r, 4, 3, 28, "model")]
    await b.run(jobs)
    b.report("smoke")
    ffmpeg_check(dut, jobs)


@cocotb.test()
async def t2_pictures(dut):
    """Structured, noisy and flat pictures of several shapes (1x1 .. 4x3 MBs)
    at QPs over the whole range, random gaps and back-pressure."""
    r = random.Random(SEED + 1)
    b = Bench(dut, r)
    await b.reset()
    jobs = []
    for _ in range(n(2)):
        for mbw, mbh in ((1, 1), (2, 1), (1, 3), (2, 3), (3, 2), (4, 3)):
            jobs.append(Job(r, mbw, mbh, r.randrange(52), "model", r.choice(("mixed", "mixed", "noisy", "flat"))))
    await b.run(jobs, timeout=5000)
    b.report("pictures")
    ffmpeg_check(dut, jobs)


@cocotb.test()
async def t3_cif(dut):
    """176x144 (QCIF) pictures, model content, QP 20 and 34, light back-pressure."""
    r = random.Random(SEED + 2)
    b = Bench(dut, r, 0.95, 0.95, 0.9, 0.9)
    await b.reset()
    jobs = [Job(r, 11, 9, qp, "model") for qp in (20, 34)[:n(2)]]
    await b.run(jobs, timeout=5000)
    b.report("qcif")
    ffmpeg_check(dut, jobs)


@cocotb.test()
async def t4_throughput(dut):
    """No gaps, no back-pressure: cycles per MB, S1 + S2, on mostly-I4x4
    (noisy) and mostly-I16 (flat-ish) 8x3-MB pictures."""
    r = random.Random(SEED + 3)
    b = Bench(dut, r, 1, 1, 1, 1)
    await b.reset()
    for content, qp in (("noisy", 22), ("flat", 30)):
        tr = []
        job = Job(r, 8, 3, qp, "model", content)
        await b.run([job], trace=tr)
        kinds = [mo.dec.kind for mo in job.outs]
        mbt = [c for k, c, g, blk in tr if k == "mb"]
        xs = [c for k, c, g, blk in tr if k == "x"]
        nmb = len(job.outs)
        dut._log.info("%s QP %d: %d I4x4 + %d I16 MBs; S1 records every %.1f cycles (steady, MBs %d..%d); "
                      "S2 issue first -> last %d cycles = %.1f cycles/MB", content, qp, kinds.count(intra.I4),
                      kinds.count(intra.I16), (mbt[-1] - mbt[nmb // 3]) / (nmb - 1 - nmb // 3), nmb // 3, nmb - 1,
                      xs[-1] - xs[0], (xs[-1] - xs[0]) / nmb)
    b.report("throughput")


@cocotb.test()
async def t5_plane(dut):
    """Smooth 2-D ramps (content "gradient"): I16 and chroma plane prediction win
    in most MBs, so S1's plane lanes (both slopes nonzero, every lane step) are
    checked through the costs and decisions; random gaps and back-pressure."""
    r = random.Random(SEED + 4)
    b = Bench(dut, r)
    await b.reset()
    jobs = [Job(r, mbw, mbh, r.choice((12, 20, 28, 36)), "model", "gradient")
            for mbw, mbh in ((3, 3), (4, 3), (2, 2), (4, 3))[:max(2, n(4))]]
    outs = [mo for job in jobs for mo in job.outs]
    n16 = sum(mo.dec.i16mode == intra.PL_ for mo in outs)
    nc = sum(mo.dec.cmode == 3 for mo in outs)
    dut._log.info("plane pictures: %d MBs, I16 best plane in %d, chroma plane in %d", len(outs), n16, nc)
    assert n16 >= len(outs) // 4 and nc >= len(outs) // 4, "the gradient content no longer favours plane"
    await b.run(jobs, timeout=5000)
    b.report("plane")
    ffmpeg_check(dut, jobs)
