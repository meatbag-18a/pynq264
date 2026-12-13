"""Bench `core_ref`: h264_core stand-alone (the harness of sim/h264/test_core.py: pixel beats
straight from the picture, the refmem.py memory model on the spec 4.2 channels, random gaps
and back-pressure) on the frames that the bench `enc_core` put through enc_top, read from
its dump ($ENC_DUMP, default build/enc/enc_core_dump.pkl; run enc_core first). Every slice
NAL must be byte-identical to the one enc_top's NAL ring held. The core is reset before
every sequence, as enc_top's core is (hard or soft reset, then Start): with ME_COARSE = 1 the
coarse-search state (global MV, probe counters) lives from the reset on. A frame that
enc_top's core dropped is not in the dump, but the drop reset the core's pipeline and with
it that state (prst): the core is reset before the frame after a drop (after_drop) too.
"""
import os
import pickle
import random
from pathlib import Path

import cocotb
from cocotb.triggers import FallingEdge

import intra
import refstore
from test_core import Bench, PSeqFrame, v

ROOT = Path(__file__).resolve().parents[2]
DUMP = Path(os.environ.get("ENC_DUMP", ROOT / "build/enc/enc_core_dump.pkl"))


async def core_reset(dut):
    dut.rst.value = 1
    for _ in range(4):
        await FallingEdge(dut.clk)
    dut.rst.value = 0
    await FallingEdge(dut.clk)


@cocotb.test()
async def c1_same_nals(dut):
    dump = pickle.loads(DUMP.read_bytes())
    assert dump, "empty dump"
    r = random.Random(7)
    b = Bench(dut, r, 0.9, 0.7, 0.8)
    await b.reset()
    total = 0
    for name, frames in sorted(dump.items()):
        await core_reset(dut)
        mbw, mbh = frames[0]["mbw"], frames[0]["mbh"]
        am = refstore.AddrMap(mbw, mbh, base=0x1000)
        for i, d in enumerate(frames):
            if d.get("after_drop"):
                await core_reset(dut)
            n = 256 * mbw * mbh
            src = intra.Pic(mbw, mbh, list(d["src"][:n]), list(d["src"][n:n + n // 4]), list(d["src"][n + n // 4:]))
            f = PSeqFrame(mbw, mbh, d["qp"], src, bool(d["idr"]), d["fn"], d["id"] if d["idr"] else 0,
                          not d["idr"], d["nal"], None, 0, 0)
            f.ref_base, f.rec_base = am.bases(i)
            await b.frame(f)
            assert not v(dut.st_dropped) and v(dut.sim_n_err) == 0 and not b.mem.errors, f"{name} frame {i}"
            assert bytes(f.nal) == d["nal"], f"{name} frame {i}: stand-alone NAL ({len(f.nal)} bytes) != " \
                                             f"enc_top's ({len(d['nal'])} bytes)"
            total += 1
        dut._log.info("%s: %d frames %dx%d MBs: stand-alone core NALs == enc_top NALs", name, len(frames), mbw, mbh)
    dut._log.info("%d frames compared", total)
