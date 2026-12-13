"""Bench of rtl/h264/p/p_coarse.v (coarse-search MVs of p_me, COARSE = 1;
docs/todo-q1-coarse-me.md) against me.CoarseState with
MeParams(**me.COARSE_RTL).

Random pictures (I and P, 1..400 MBs): per P MB one `adv` (the probe is
compared before it) and, for inter MBs, the final MV on mv_valid, drawn
from a small set (zero included) with a random bias, so that majorities,
count-downs to zero and replacements all occur. At every frm_start the
dominant MV (gmv_valid, gmv_x/y) must equal the model's; it is also checked
to hold through I pictures and through pictures without a non-zero MV.

    sim/h264/run.py p_coarse
    sim/h264/run_variant.py p_coarse BUG=1      # 1, 2 must fail
"""
import os
import random
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly

sys.path.insert(0, str(Path(__file__).resolve().parent / "models"))
import me  # noqa: E402

SEED = int(os.environ.get("CO_SEED", "1"))


def s8(v):
    v = int(v) & 255
    return v - 256 if v & 128 else v


@cocotb.test()
async def t1_random(dut):
    """300 random pictures: probe sequence and dominant MV bit-exact."""
    r = random.Random(SEED)
    d = dut
    cocotb.start_soon(Clock(d.clk, 10, unit="ns").start())
    for x in (d.frm_start, d.frm_p, d.mv_valid, d.mvx, d.mvy, d.adv):
        x.value = 0
    d.rst.value = 1
    for _ in range(3):
        await FallingEdge(d.clk)
    d.rst.value = 0
    p = me.MeParams(**me.COARSE_RTL)
    st = me.CoarseState()
    n_probe = n_gmv = n_none = n_mv = 0
    seen = set()
    for pic in range(300):
        isp = r.random() < 0.75
        d.frm_start.value, d.frm_p.value = 1, int(isp)
        await FallingEdge(d.clk)
        d.frm_start.value = 0
        await ReadOnly()
        got = (s8(d.gmv_x.value), s8(d.gmv_y.value)) if int(d.gmv_valid.value) else None
        assert got == st.gmv, "picture %d: gmv %s, model %s" % (pic, got, st.gmv)
        n_gmv += got is not None
        n_none += got is None
        await FallingEdge(d.clk)
        if not isp:
            for _ in range(r.randint(0, 5)):
                await FallingEdge(d.clk)
            continue
        st.start_p(None, None, p)
        mvs = [(r.randrange(-16, 17) * 2, r.randrange(-8, 9) * 2) for _ in range(r.randint(1, 4))] + [(0, 0)]
        wts = [r.choice((0, 1, 1, 2, 8)) for _ in mvs]
        if not any(wts):
            wts[-1] = 1
        p_inter = r.choice((0.0, 0.3, 0.9, 1.0))
        for _ in range(r.choice((1, 3, 20, 100, 400))):
            want = st.next_probe()
            await ReadOnly()
            got = (s8(d.prb_x.value), s8(d.prb_y.value))
            assert got == want, "picture %d: probe %s, model %s" % (pic, got, want)
            seen.add(got)
            n_probe += 1
            await FallingEdge(d.clk)
            d.adv.value = 1
            await FallingEdge(d.clk)
            d.adv.value = 0
            for _ in range(r.randint(0, 2)):
                await FallingEdge(d.clk)
            if r.random() < p_inter:
                mv = r.choices(mvs, wts)[0]
                d.mv_valid.value, d.mvx.value, d.mvy.value = 1, (4 * mv[0]) & 0xFFF, (4 * mv[1]) & 0xFFF
                await FallingEdge(d.clk)
                d.mv_valid.value = 0
                st.note_mv((4 * mv[0], 4 * mv[1]))
                n_mv += 1
        st.end_p(p)
    assert len(seen) == 33 * 17, "probes visited %d of 561 MVs" % len(seen)
    assert n_gmv > 50 and n_none > 5, (n_gmv, n_none)
    dut._log.info("random: %d probes (all 561 MVs seen), %d MVs, gmv valid at %d picture starts, invalid at %d",
                  n_probe, n_mv, n_gmv, n_none)
