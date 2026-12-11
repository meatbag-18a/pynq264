"""Phase 4 D2 end to end, through the JTAG readout the D3 hardware check
uses: hdmi_tx_core (tone) -> lanes -> hdmi_rx_core + repeater ->
hdmi_audio (decoder -> FIFO with PTS blocks -> capture RAM) -> aud_jtag,
driven like a BSCANE2 USER2 chain (Capture-DR, Shift-DR, Update-DR, with
the minimum one TCK edge between Update-DR and the next Capture-DR). The
status fields and capture words are decoded with sw/jtag/audcap.py (the
same code hdmi_status.py uses): the capture must hold the source's tone
samples exactly and in order, with headers, sequence numbers, PTS and
flags right, and the status must show the ACR/fs, InfoFrames and no
errors."""
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles, Timer
from cocotb.utils import get_sim_time

from clocks import run_clocks, PIX_PS
from test_island_e2e import TONE, CS_BITS, AVI, AIF

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "sw/jtag"))
import audcap  # noqa: E402

TCK_HALF = 5000          # ps: 100 MHz TCK (logic is the same at the board's 6 MHz)
CAP_AW = 8
W = audcap.W_AUDIO
SAMPLE_CLOCKS = 200      # hdmi_tx_core SIM_SMALL: one sample per 200 pixel clocks


def v(s):
    return int(s.value)


class Jtag:
    def __init__(self, dut):
        self.dut = dut
        for s in (dut.tck, dut.jsel, dut.jcapture, dut.jshift, dut.jupdate, dut.jtdi):
            s.value = 0
        self.snaps = 0

    async def edge(self):
        self.dut.tck.value = 1
        await Timer(TCK_HALF, unit="ps")
        self.dut.tck.value = 0
        await Timer(TCK_HALF, unit="ps")

    async def drscan(self, nbits, ctrl):
        """Select-DR, Capture-DR, nbits x Shift-DR (ctrl in the last 32 bits), Update-DR."""
        d = self.dut
        d.jsel.value = 1
        tdi = ctrl << (nbits - 32)
        await self.edge()                       # Select-DR-Scan
        d.jcapture.value = 1
        await self.edge()                       # Capture-DR
        d.jcapture.value = 0
        d.jshift.value = 1
        out = 0
        for i in range(nbits):
            d.jtdi.value = (tdi >> i) & 1
            out |= int(str(d.jtdo.value) == "1") << i   # valid while TCK is low; X (uninitialised
            #                                     register, 0 at configuration on the FPGA) reads 0
            await self.edge()
        d.jshift.value = 0
        d.jupdate.value = 1
        await self.edge()                       # Update-DR
        d.jupdate.value = 0
        return out

    async def status(self, ctrl=0):
        if ctrl:
            await self.drscan(W, ctrl)
        await self.drscan(W, audcap.C_SNAP)
        self.snaps += 1
        await Timer(200000, unit="ps")          # host turnaround; snapshot taken in both domains
        return audcap.decode_status(await self.drscan(W, 0))

    async def readout(self, nwords, chunk=64):
        await self.drscan(W, audcap.ctrl_addr(0))
        words = []
        for k in range(0, nwords, chunk):
            r = await self.drscan(W + 64 * chunk, audcap.ctrl_addr(k + chunk)) >> W
            words += [(r >> (64 * i)) & ((1 << 64) - 1) for i in range(chunk)]
        return words


@cocotb.test()
async def audio_capture_over_jtag(dut):
    cocotb.start_soon(run_clocks(dut.clk_x1, dut.clk_x5))
    cocotb.start_soon(Clock(dut.clk_sys, 8000, unit="ps").start())
    j = Jtag(dut)
    dut.rst.value = 1
    for _ in range(8):
        await RisingEdge(dut.clk_x1)
    dut.rst.value = 0

    a = await j.status()
    assert a["magic"] == audcap.MAGIC and a["version"] == 1 and a["cap_aw"] == CAP_AW, hex(a["magic"])
    assert a["cap_state"] == 0
    a = await j.status(audcap.C_ARM)            # arm before the source's audio arrives
    assert a["cap_state"] == 1, a["cap_state"]

    for i in range(60000):
        await RisingEdge(dut.clk_x1)
        if v(dut.s_valid):
            break
    assert v(dut.s_valid), "RX never locked"
    dut._log.info("RX locked after %d clocks", i)

    for _ in range(40):
        await ClockCycles(dut.clk_x1, 10000)
        a = await j.status()
        if a["cap_state"] == 3:
            break
    assert a["cap_state"] == 3, (a["cap_state"], a["cap_count"], a["cnt_smp"])
    assert a["cap_count"] == 1 << CAP_AW
    words = await j.readout(1 << CAP_AW)
    assert len(words) == 1 << CAP_AW

    blocks = audcap.parse_words(words)
    assert blocks[0]["seq"] is not None, "capture does not start at a block header"
    samples = [s for b in blocks for s in b["samples"]]
    # samples: consecutive tone values, L = R, IEC 60958 flags by frame number
    i0 = TONE.index(samples[0][0])
    b_idx = [k for k, s in enumerate(samples) if s[2] & 1]
    assert b_idx, "no B flag in the capture"
    for k, (l, r, fl) in enumerate(samples):
        exp = TONE[(i0 + k) % 48]
        assert l == exp and r == exp, f"sample {k}: {l:06x} {r:06x}, expected {exp:06x}"
        frame = (k - b_idx[0]) % 192
        c = int(frame in CS_BITS)
        assert fl == (int(frame == 0) | c << 3 | c << 7), f"sample {k}: flags {fl:03x}"
    assert b_idx == list(range(b_idx[0], len(samples), 192))
    # headers: consecutive sequence numbers, only the first after reset flagged, PTS spacing
    pos = 0
    for k, b in enumerate(blocks):
        assert b["seq"] == (blocks[0]["seq"] + k) & 0x7f
        assert b["disc"] == (k == 0) and b["dropped"] == 0, (k, b["disc"], b["dropped"])
        assert b["b_first"] == (samples[pos][2] & 1)
        if k:
            # arrival jitter: samples ride in islands, up to one line (152 clocks) late
            exp_dpts = pos * SAMPLE_CLOCKS * PIX_PS * 90000 / 1e12
            dpts = b["pts"] - blocks[0]["pts"]
            assert abs(dpts - exp_dpts) <= 1.2, f"block {k}: dPTS {dpts}, expected {exp_dpts:.2f}"
        pos += len(b["samples"])
    assert all(len(b["samples"]) == 192 for b in blocks[1:-1]) and blocks[-1]["fs_code"] == 3

    await ClockCycles(dut.clk_x1, 3000)
    a = await j.status()
    assert a["sys_seq"] == a["px_seq"] == j.snaps & 0xff, (a["sys_seq"], a["px_seq"], j.snaps)
    assert (a["acr_n"], a["acr_cts"], a["fs_hz"], a["fs_code"]) == (6144, 148500, 48000, 3)
    assert a["tmds_khz_px"] == a["tmds_khz_sys"] == 148500
    assert a["avi_valid"] and (a["avi_hdr"], a["avi_pb"]) == AVI
    assert a["aif_valid"] and (a["aif_hdr"], a["aif_pb"]) == AIF
    cs = sum(1 << b for b in CS_BITS)
    assert a["cs_valid"] and a["cs_l"] == cs and a["cs_r"] == cs
    for c in audcap.ERROR_COUNTERS + ("cnt_hdr_corr", "cnt_sub_corr", "fifo_ovf", "cdc_ovf"):
        assert a[c] == 0, f"{c} = {a[c]}"
    assert a["cnt_smp"] >= len(samples) and a["fifo_blocks"] >= len(blocks)
    now_pts = get_sim_time("ps") * 90000 / 1e12
    assert abs(a["pts"] - now_pts) < 3 and abs(a["pts_px"] - a["pts"]) <= 1, (a["pts"], a["pts_px"], now_pts)
    dut._log.info("JTAG capture: %d words = %d blocks (lengths %s, fs codes %s), %d tone samples exact, "
                  "B every 192, PTS spacing exact; status: %d Hz N %d CTS %d, AVI/AIF/CS exact, no errors, "
                  "PTS %d", len(words), len(blocks), [len(b["samples"]) for b in blocks],
                  [b["fs_code"] for b in blocks], len(samples), a["fs_hz"], a["acr_n"], a["acr_cts"], a["pts"])
