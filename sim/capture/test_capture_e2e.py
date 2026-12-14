"""Phase 5 end to end, the capture top's audio path without the PS7: hdmi_tx_core (1 kHz tone,
ACR 48 kHz) -> lanes -> hdmi_rx_core + repeater -> hdmi_audio #(.CAPTURE_OUT(1)) (decoder ->
audio FIFO, read side on a 100 MHz aclk unrelated to sysclk and the pixel clock) ->
cap_audio -> HP slave model, driven over GP0 like sw/pump. The ring must hold the source's
tone samples exactly and in order, blocks contiguous, entries/headers/PTS right."""
import random
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "hdmi"))
from clocks import run_clocks, PIX_PS  # noqa: E402
from test_island_e2e import TONE, CS_BITS, tone_phase  # noqa: E402

from axi_models import Gp0Master, HpSlave  # noqa: E402
import capdrv as C  # noqa: E402

SAMPLE_CLOCKS = 200      # hdmi_tx_core SIM_SMALL: one sample per 200 pixel clocks
BASE, SIZE = 0x0A000000, 0x1000


@cocotb.test()
async def hdmi_audio_to_ring(dut):
    cocotb.start_soon(run_clocks(dut.clk_x1, dut.clk_x5))
    cocotb.start_soon(Clock(dut.clk_sys, 8000, unit="ps").start())
    cocotb.start_soon(Clock(dut.aclk, 10030, unit="ps").start())   # FCLK0, not a sysclk multiple
    dut.aresetn.value = 0
    dut.rx_rst.value = 0
    dut.rx_khz.value = 148500
    dut.rst.value = 1
    gp = Gp0Master(dut, dut.aclk, rng=random.Random(5))
    hp = HpSlave(dut, dut.aclk, rng=random.Random(6), aw_stall=0.3, w_stall=0.3, b_delay=(0, 40))
    for _ in range(8):
        await RisingEdge(dut.clk_x1)
    dut.rst.value = 0
    dut.aresetn.value = 1
    await ClockCycles(dut.aclk, 4)
    assert await gp.read(C.MAGIC) == C.MAGIC_VAL
    await gp.write(C.RING_BASE, BASE)
    await gp.write(C.RING_SIZE, SIZE)            # 4 KiB: the run wraps the ring
    await gp.write(C.CTRL, C.CTRL_RESET)
    while (await gp.read(C.STATUS)) & C.ST_RST_BUSY:
        pass
    await gp.write(C.CTRL, C.CTRL_EN | C.CTRL_IRQ_EN)

    for i in range(60000):
        await RisingEdge(dut.clk_x1)
        if int(dut.s_valid.value):
            break
    assert int(dut.s_valid.value), "RX never locked"
    # bring-up status words (hdmi_gp0_status -> cap_audio EXT_ST): the locked link is clean;
    # the sticky error flag (deposited: the link has no errors to offer) reads back and a
    # write to HDMI_ST clears it, through both clock crossings
    await ClockCycles(dut.clk_x1, 3000)          # mode detector: a few (small) frames
    st = await gp.read(C.HDMI_ST)
    assert st >> 24 == 1 and st & 0x1F == 0x1F and (st >> 8) & 7 == 7 and not st & (3 << 16), hex(st)
    dut.gs.err_sticky.value = 1
    await ClockCycles(dut.aclk, 4)
    assert (await gp.read(C.HDMI_ST)) & (1 << 17), "err_sticky does not read back"
    await gp.write(C.HDMI_ST, 0)
    await ClockCycles(dut.clk_x1, 400)
    st = await gp.read(C.HDMI_ST)
    # core_locked, class 2, lanes, hdmi + locks, no error (sync polarities [12:11] aside)
    assert st & 0x00FFE7FF == 0x4471F, hex(st)
    assert await gp.read(C.HDMI_MODE) == (6 << 16) | 32
    assert await gp.read(C.HDMI_TOTAL) == (13 << 16) | 152
    assert await gp.read(C.HDMI_CLK) == 148500
    cons = C.Consumer(gp, hp, BASE, size=SIZE)
    # 4 full blocks (+ the partial first one)
    for _ in range(200):
        await ClockCycles(dut.clk_x1, 5000)
        while await cons.take_one():
            pass
        if sum(1 for e in cons.entries if e["len"] == 193) >= 4:
            break
    await gp.write(C.CTRL, 0)                     # closes the open block
    await ClockCycles(dut.aclk, 300)
    while await cons.take_one():
        pass
    E = cons.entries
    assert len(E) >= 5, [e["len"] for e in E]
    assert cons.rd > SIZE, "ring did not wrap"
    samples = []
    pos = 0
    for k, e in enumerate(E):
        h = e["hdr"]
        assert e["words"][0] == h and h >> 63
        assert e["drop"] == 0 and not e["err"] and e["disc"] == (k == 0), (k, e["drop"], e["disc"])
        assert (h >> 56) & 0x7F == ((E[0]["hdr"] >> 56) + k) & 0x7F
        if k:
            exp_dpts = pos * SAMPLE_CLOCKS * PIX_PS * 90000 / 1e12
            dpts = (h - E[0]["hdr"]) & ((1 << 33) - 1)
            assert abs(dpts - exp_dpts) <= 1.2, f"block {k}: dPTS {dpts}, expected {exp_dpts:.2f}"
        for w in e["words"][1:]:
            samples.append((w & 0xFFFFFF, (w >> 24) & 0xFFFFFF, (w >> 48) & 0x7FF))
        pos += e["len"] - 1
    i0 = tone_phase([s[0] for s in samples])
    b_idx = [k for k, s in enumerate(samples) if s[2] & 1]
    for k, (l, r, fl) in enumerate(samples):
        exp = TONE[(i0 + k) % 48]
        assert l == exp and r == exp, f"sample {k}: {l:06x} {r:06x}, expected {exp:06x}"
        frame = (k - b_idx[0]) % 192
        c = int(frame in CS_BITS)
        assert fl == (int(frame == 0) | c << 3 | c << 7), f"sample {k}: flags {fl:03x}"
    assert all(e["len"] == 193 for e in E[1:-1])
    assert all((e["hdr"] >> 33) & 7 == 3 for e in E[1:])
    assert await gp.read(C.AXI_ERR) == 0 and await gp.read(C.DROP_RING) == 0
    dut._log.info("%d entries (lengths %s), %d tone samples exact, ring wrapped %d times, %d bursts",
                  len(E), [e["len"] for e in E], len(samples), cons.rd // SIZE, len(hp.bursts))
