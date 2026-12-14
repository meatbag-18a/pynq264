"""Phase 4 end to end: hdmi_tx_core -> serial lanes (skew, jitter) -> RX
PHY models -> hdmi_rx_core -> repeater, with hdmi_island_dec on the
capture tap. The decoder must recover exactly what the source inserted:
the tone samples from tone_1k.hex in order with none missing, the IEC 60958
B flags and channel status block (consumer, 48 kHz, 24-bit), the AVI and
Audio InfoFrame bytes, ACR N/CTS and the 48 kHz rate, with no ECC,
framing or parity errors."""
from pathlib import Path

import cocotb
from cocotb.triggers import RisingEdge, ReadOnly, First, ClockCycles

from clocks import run_clocks

ROOT = Path(__file__).resolve().parents[2]
TONE = [int(ln.split("//")[0], 16) for ln in (ROOT / "rtl/hdmi/tone_1k.hex").read_text().splitlines()
        if ln.split("//")[0].strip()]


def tone_phase(vals):
    """Index into TONE of vals[0], taken from the run of values that follows: a sine value
    occurs twice per period (TONE[k] == TONE[24 - k]), so TONE.index() alone gives the
    rising-half index also for a falling-half start."""
    cand = [i for i, t in enumerate(TONE) if t == vals[0]]
    for i in cand:
        if all(v == TONE[(i + k) % 48] for k, v in enumerate(vals[:4])):
            return i
    return cand[0] if cand else 0


CS_BITS = {2, 25, 32, 33, 35}          # copy permitted, 48 kHz, 24-bit (hdmi_tx_core)


def infoframe_bytes(hb, pbs):
    pb = [(-(sum(hb) + sum(pbs))) & 0xff] + pbs + [0] * (27 - len(pbs))
    return hb[0] | hb[1] << 8 | hb[2] << 16, sum(b << (8 * i) for i, b in enumerate(pb))


AVI = infoframe_bytes([0x82, 0x02, 0x0d], [0x10, 0x28, 0x08, 16, 0x00] + [0] * 8)
AIF = infoframe_bytes([0x84, 0x01, 0x0a], [0x01] + [0] * 9)


def v(sig):
    return int(sig.value)


@cocotb.test()
async def island_decode_e2e(dut):
    assert len(TONE) == 48
    cocotb.start_soon(run_clocks(dut.clk_x1, dut.clk_x5))
    dut.rst.value = 1
    for _ in range(8):
        await RisingEdge(dut.clk_x1)
    dut.rst.value = 0
    for i in range(60000):
        await RisingEdge(dut.clk_x1)
        if v(dut.s_valid):
            break
    assert v(dut.s_valid), "RX never locked"
    dut._log.info("RX locked after %d clocks", i)

    samples = []
    while True:
        r = await First(RisingEdge(dut.aud_valid), ClockCycles(dut.clk_x1, 5000))
        await ReadOnly()
        assert v(dut.aud_valid), "no audio sample for 5000 clocks"
        samples.append((v(dut.aud_l), v(dut.aud_r), v(dut.aud_flags)))
        b_idx = [k for k, s in enumerate(samples) if s[2] & 1]
        if b_idx and len(samples) - b_idx[0] >= 200 and v(dut.cs_valid):
            break
        assert len(samples) < 600, "no complete channel status block"
        await RisingEdge(dut.clk_x1)

    # samples: consecutive tone values, L = R, flags per IEC 60958 frame number
    i0 = tone_phase([s[0] for s in samples])
    first_b = b_idx[0]
    for k, (l, r, fl) in enumerate(samples):
        exp = TONE[(i0 + k) % 48]
        assert l == exp and r == exp, f"sample {k}: {l:06x} {r:06x}, expected {exp:06x}"
        frame = (k - first_b) % 192
        c = int(frame in CS_BITS)
        exp_fl = int(frame == 0) | c << 3 | c << 7          # B, C_L, C_R; V = U = 0; no errors
        assert fl == exp_fl, f"sample {k} (frame {frame}): flags {fl:03x}, expected {exp_fl:03x}"
    assert [k for k in b_idx] == list(range(first_b, len(samples), 192)), b_idx
    # the source's frame 0 always carries tone_1k.hex entry 47 (192 = 4 x 48)
    assert samples[first_b][0] == TONE[47]
    cs = sum(1 << b for b in CS_BITS)
    assert v(dut.cs_l) == cs and v(dut.cs_r) == cs, f"channel status {v(dut.cs_l):048x}"

    # let a few more ACR packets and InfoFrames through, then check the registers
    await ClockCycles(dut.clk_x1, 2000)
    await ReadOnly()
    assert v(dut.acr_valid) and (v(dut.acr_n), v(dut.acr_cts)) == (6144, 148500), (v(dut.acr_n), v(dut.acr_cts))
    assert v(dut.fs_hz) == 48000 and v(dut.fs_code) == 3, (v(dut.fs_hz), v(dut.fs_code))
    assert v(dut.avi_valid) and (v(dut.avi_hdr), v(dut.avi_pb)) == AVI, f"AVI {v(dut.avi_hdr):06x} {v(dut.avi_pb):056x}"
    assert v(dut.aif_valid) and (v(dut.aif_hdr), v(dut.aif_pb)) == AIF, f"AIF {v(dut.aif_hdr):06x} {v(dut.aif_pb):056x}"
    for c in ("cnt_frm", "cnt_hdr_corr", "cnt_hdr_bad", "cnt_sub_corr", "cnt_sub_bad", "cnt_perr", "cnt_blk_err",
              "cnt_aud_l1", "cnt_acr_bad", "cnt_avi_bad", "cnt_aif_bad", "cnt_other"):
        assert v(getattr(dut, c)) == 0, f"{c} = {v(getattr(dut, c))}"
    assert v(dut.err_invalid) == 0 and v(dut.err_disp) == 0
    assert v(dut.cnt_smp) >= len(samples)
    assert v(dut.cnt_avi) > 0 and v(dut.cnt_aif) > 0 and v(dut.cnt_acr) > 0 and v(dut.cnt_null) > 0
    dut._log.info("%d tone samples exact and in order (B every 192), channel status %s, N/CTS %d/%d -> %d Hz, "
                  "AVI x%d and AIF x%d exact, %d packets (%d null, %d ACR), no ECC/framing/parity errors",
                  len(samples), sorted(CS_BITS), v(dut.acr_n), v(dut.acr_cts), v(dut.fs_hz), v(dut.cnt_avi),
                  v(dut.cnt_aif), v(dut.cnt_pkt), v(dut.cnt_null), v(dut.cnt_acr))
