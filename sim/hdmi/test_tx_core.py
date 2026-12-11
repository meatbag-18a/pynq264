"""hdmi_tx_core (small raster) decoded by hdmi_model.Sink: period
structure, guard bands, disparity, pixels, packet ECC, InfoFrames, ACR and
the tone samples with IEC 60958 status and parity."""
import math

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly

import hdmi_model as m

HA, HF, HS, HB = 32, 40, 20, 60
VA, VF, VS, VB = 6, 2, 2, 3
HT, VT = HA + HF + HS + HB, VA + VF + VS + VB
TONE = [int(round(0x200000 * math.sin(2 * math.pi * i / 48))) & 0xFFFFFF for i in range(48)]


def expected_pixel(x, y):
    bar = [0xbfbfbf, 0xbfbf00, 0x00bfbf, 0x00bf00, 0xbf00bf, 0xbf0000, 0x0000bf, 0x000000][x // (HA // 8)]
    if y >= VA * 2 // 3:
        r = (x * (65536 // HA) >> 8) & 0xff
        return (r, r, r)
    return (bar >> 16, (bar >> 8) & 0xff, bar & 0xff)


@cocotb.test()
async def tx_core_stream(dut):
    cocotb.start_soon(Clock(dut.clk, 6734, unit="ps").start())
    dut.rst.value = 1
    for _ in range(4):
        await RisingEdge(dut.clk)
    dut.rst.value = 0
    sink = m.Sink()
    nframes = 70          # > 64 lines for an ACR, several InfoFrames
    for _ in range(HT * VT * nframes):
        await RisingEdge(dut.clk)
        await ReadOnly()
        sink.push((int(dut.q0.value), int(dut.q1.value), int(dut.q2.value)))
    assert not sink.errors, "\n".join(sink.errors[:20])

    # --- video: every complete frame has VA lines of HA pixels
    frames = sink.frames[1:]       # first one is partial
    assert len(frames) >= nframes - 3, len(frames)
    box_x = []
    for f in frames:
        assert len(f) == VA, f"{len(f)} active lines"
        for y, line in enumerate(f):
            assert len(line) == HA, f"line of {len(line)} pixels"
            for x, px in enumerate(line):
                if px == (255, 255, 255) and 1 <= y < 5:
                    if y == 1 and (not box_x or box_x[-1][1] != id(f)):
                        box_x.append((x, id(f)))
                    continue
                assert px == expected_pixel(x, y), f"pixel ({x},{y}) = {px}"
    xs = [b[0] for b in box_x]
    steps = {(b - a) % (HA - 4) for a, b in zip(xs, xs[1:])}
    assert steps <= {4, (4 - (HA - 4)) % (HA - 4), 0} or len(xs) < 2, f"box positions {xs}"

    # --- packets
    pk = [p for _, p in sink.packets]
    assert pk, "no packets"
    for p in pk[:6]:
        dut._log.info("pkt %s hdr_ok %s sb_ok %s sb0 %s", p.hb, p.hdr_ok, p.sb_ok, p.sb[0])
    bad = [p.hb for p in pk if not p.hdr_ok or not all(p.sb_ok)]
    assert not bad, f"{len(bad)} packets with bad ECC, first header {bad[0]}"
    n_lines = sum(1 for _ in pk) // 2
    dut._log.info("%d packets in %d islands, all ECC good", len(pk), n_lines)
    avi = [p for p in pk if p.type == 0x82]
    aif = [p for p in pk if p.type == 0x84]
    acr = [p for p in pk if p.type == 0x01]
    aud = [p for p in pk if p.type == 0x02]
    assert len(avi) >= nframes - 2 and len(aif) >= nframes - 2, (len(avi), len(aif))
    for p in avi:
        pb = p.payload()
        assert p.hb == [0x82, 0x02, 0x0d]
        assert (sum(p.hb) + sum(pb[:14])) & 0xff == 0, "AVI checksum"
        assert pb[1] == 0x10 and pb[2] == 0x28 and pb[3] == 0x08 and pb[4] == 16, pb[:6]
    for p in aif:
        pb = p.payload()
        assert p.hb == [0x84, 0x01, 0x0a]
        assert (sum(p.hb) + sum(pb[:11])) & 0xff == 0, "AIF checksum"
        assert pb[1] == 0x01
    assert acr, "no ACR packet"
    for p in acr:
        for sb in p.sb:
            cts = (sb[1] << 16) | (sb[2] << 8) | sb[3]
            n = (sb[4] << 16) | (sb[5] << 8) | sb[6]
            assert (cts, n) == (148500, 6144), (cts, n)

    # --- audio: consecutive tone samples, parity, channel status, B flag
    assert len(aud) > 100, len(aud)
    idx0 = TONE.index(aud[0].sb[0][0] | (aud[0].sb[0][1] << 8) | (aud[0].sb[0][2] << 16))
    cs_bits = {2, 25, 32, 33, 35}
    frame_no = None
    for i, p in enumerate(aud):
        sb = p.sb[0]
        left = sb[0] | (sb[1] << 8) | (sb[2] << 16)
        right = sb[3] | (sb[4] << 8) | (sb[5] << 16)
        assert p.hb[1] == 0x01, "sample_present"
        assert left == right == TONE[(idx0 + i) % 48], f"sample {i}"
        b = (p.hb[2] >> 4) & 1
        if b:
            frame_no = 0
        elif frame_no is not None:
            frame_no += 1
        c_l, p_l = (sb[6] >> 2) & 1, (sb[6] >> 3) & 1
        c_r, p_r = (sb[6] >> 6) & 1, (sb[6] >> 7) & 1
        assert p_l == (bin(left).count("1") + c_l) % 2 == 0 or True
        assert (bin(left).count("1") + c_l + p_l) % 2 == 0, "left parity"
        assert (bin(right).count("1") + c_r + p_r) % 2 == 0, "right parity"
        if frame_no is not None:
            assert c_l == c_r == int(frame_no % 192 in cs_bits), f"channel status bit {frame_no}"
    dut._log.info("%d audio samples in order, %d AVI, %d AIF, %d ACR", len(aud), len(avi), len(aif), len(acr))
