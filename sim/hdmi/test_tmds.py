"""tmds_encode (3 channels) against hdmi_model.TmdsEncoder, and
tmds_classify over the whole 10-bit code space."""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer

import hdmi_model as m

M_CTRL, M_VIDEO, M_VGUARD, M_ISLAND, M_DGUARD = range(5)


@cocotb.test()
async def encoder_matches_model(dut):
    cocotb.start_soon(Clock(dut.clk, 6734, unit="ps").start())
    rnd = random.Random(7)
    models = [m.TmdsEncoder() for _ in range(3)]
    expected = []
    # random runs of each mode, including long video runs (disparity)
    seq = []
    for _ in range(400):
        mode = rnd.choice([M_CTRL, M_VIDEO, M_VIDEO, M_VIDEO, M_VGUARD, M_ISLAND, M_DGUARD])
        for _ in range(rnd.randint(1, 60)):
            if rnd.random() < 0.3:     # skewed data to push disparity to its limits
                d = [rnd.choice([0x00, 0xff, 0x01, 0xfe, 0x10]) for _ in range(3)]
            else:
                d = [rnd.getrandbits(8) for _ in range(3)]
            seq.append((mode, d, [rnd.getrandbits(2) for _ in range(3)], [rnd.getrandbits(4) for _ in range(3)]))
    for mode, d, c, t in seq:
        exp = []
        for ch in range(3):
            if mode == M_VIDEO:
                exp.append(models[ch].video(d[ch]))
            elif mode == M_CTRL:
                exp.append(models[ch].other(m.CTRL[c[ch]]))
            elif mode == M_ISLAND:
                exp.append(models[ch].other(m.TERC4[t[ch]]))
            elif mode == M_VGUARD:
                exp.append(models[ch].other(m.GUARD_VID[ch]))
            else:
                exp.append(models[ch].other(m.TERC4[t[ch]] if ch == 0 else m.GUARD_DATA))
        expected.append(exp)
    outs = []
    dut.mode.value = 0
    for i in range(len(seq) + 6):
        if i < len(seq):
            mode, d, c, t = seq[i]
            dut.mode.value = mode
            dut.d0.value, dut.d1.value, dut.d2.value = d
            dut.c0.value, dut.c1.value, dut.c2.value = c
            dut.t0.value, dut.t1.value, dut.t2.value = t
        await RisingEdge(dut.clk)
        await Timer(1, unit="ps")
        v = (dut.q0.value, dut.q1.value, dut.q2.value)
        outs.append(tuple(int(x) if x.is_resolvable else None for x in v))
    # find the pipeline offset (cocotb write/sample timing adds one), then
    # require a perfect match at that offset
    off = next(o for o in range(6) if [list(x) for x in outs[o:o + 50]] == expected[:50])
    dut._log.info("output offset %d samples", off)
    got = outs[off:off + len(seq)]
    bad = [(i, g, e) for i, (g, e) in enumerate(zip(got, expected)) if list(g) != e]
    assert not bad, f"{len(bad)} mismatches of {len(seq)}, first: {bad[:3]}"
    dut._log.info("%d symbols x 3 channels match the model", len(seq))


@cocotb.test()
async def classifier_code_space(dut):
    for s in range(1024):
        dut.cls_in.value = s
        await Timer(10, unit="ps")
        assert int(dut.cls_invalid.value) == int(m.is_invalid(s)), f"invalid flag wrong for {s:010b}"
        assert int(dut.cls_is_ctrl.value) == int(s in m.CTRL_INV), f"{s:010b}"
        assert int(dut.cls_is_terc.value) == int(s in m.TERC4_INV), f"{s:010b}"
        assert int(dut.cls_is_vid.value) == int(s in m.VALID_VIDEO), f"is_vid wrong for {s:010b}"
        if s in m.CTRL_INV:
            assert int(dut.cls_ctrl.value) == m.CTRL_INV[s]
        if s in m.TERC4_INV:
            assert int(dut.cls_terc.value) == m.TERC4_INV[s]
        if s in m.VALID_VIDEO:
            assert int(dut.cls_d.value) == m.tmds_decode(s)
    dut._log.info("all 1024 codes classified as the model does")
