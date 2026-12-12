"""Smoke test of the front-end area stand-in (rtl/top/fe_standin.v). It is not functional
logic and has no reference model: the bench shows that it elaborates and runs without X on
its outputs, that every block in it is active (pixels converted, input-frame writes, feeder
beats, NAL writes, index entries, all three observation bits toggling), and that the
observation bits depend on the inputs (a one-bit change of the video tap, for one clock, or
of a core output makes copy b differ from copy a, which is otherwise identical)."""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles

HA, HT, VA, VT = 64, 112, 32, 36          # small raster: 4 x 2 macroblocks
VMODE = (VA << 38) | (VT << 26) | (HA << 13) | HT


class Bench:
    def __init__(self, dut):
        self.dut = dut
        self.rng = random.Random(11)
        self.cnt = dict(y=0, c=0, aw=0, pix=0, naw=0, obs=[0, 0, 0], mism=[0, 0, 0])
        self.frames = 0

    async def video(self):
        dut, rng = self.dut, self.rng
        while True:
            for line in range(VT):
                for x in range(HT):
                    de = line < VA and x < HA
                    vs = line == VA + 1
                    dut.vtap.value = (de << 27) | (vs << 25) | (1 << 24) | (rng.getrandbits(24) if de else 0)
                    await RisingEdge(dut.clk_px)
            self.frames += 1

    async def core(self):
        """The core's outputs: always ready for pixels, a NAL word stream with a last word now
        and then, reference read/write requests with data."""
        dut, rng = self.dut, self.rng
        while True:
            v = 1                                        # pix_ready
            v |= (rng.random() < 0.5) << 1               # nal_valid
            v |= (rng.random() < 0.01) << 2              # nal_last
            v |= rng.choice((1, 3, 7, 15, 15, 15)) << 3  # nal_keep
            v |= rng.getrandbits(32) << 7
            v |= (rng.random() < 0.05) << 39             # rd_req_valid
            v |= (rng.getrandbits(20) * 384) << 40
            v |= 47 << 72
            v |= 1 << 78                                 # rd_ready
            v |= (rng.random() < 0.05) << 79             # wr_req_valid
            v |= (rng.getrandbits(20) * 384) << 80
            v |= 47 << 112
            v |= 1 << 118                                # wr_valid
            v |= rng.getrandbits(64) << 120
            v |= rng.getrandbits(136) << 191             # status words
            dut.core_out.value = v
            await RisingEdge(dut.clk_core)

    async def watch(self):
        dut, c = self.dut, self.cnt
        a = dut.a
        last = None

        async def px():
            while True:
                await RisingEdge(dut.clk_px)
                c["y"] += int(a.y_valid.value)
                c["c"] += int(a.c_valid.value)

        async def ps():
            while True:
                await RisingEdge(dut.clk_ps)
                c["aw"] += int(a.i_awvalid.value) & (int(a.hp.value) >> 138) & 1

        async def co():
            while True:
                await RisingEdge(dut.clk_core)
                c["pix"] += int(a.pix_valid.value)       # pix_ready is 1
                c["naw"] += int(a.n_awvalid.value) & (int(a.hc.value) >> 146) & 1
        for f in (px, ps, co):
            cocotb.start_soon(f())
        # registers without a reset or initial value (FIFO heads, bus latches: 0 on the FPGA,
        # X here) reach the observation bits until their first load: skip the first frames
        await ClockCycles(dut.clk_px, HT * VT * 2)
        while True:
            await RisingEdge(dut.clk_ps)
            oa, ob = dut.obs_a.value, dut.obs_b.value
            assert oa.is_resolvable and ob.is_resolvable, f"X/Z on the observation outputs: {oa} {ob}"
            oa, ob = int(oa), int(ob)
            if last is not None:
                for k in range(3):
                    c["obs"][k] += ((oa ^ last) >> k) & 1
            for k in range(3):
                c["mism"][k] += ((oa ^ ob) >> k) & 1
            last = oa


async def start(dut):
    b = Bench(dut)
    cocotb.start_soon(Clock(dut.clk_px, 6734, unit="ps").start())
    cocotb.start_soon(Clock(dut.clk_ps, 10000, unit="ps").start())
    cocotb.start_soon(Clock(dut.clk_core, 13954, unit="ps").start())
    dut.vmode.value = VMODE
    dut.vtap.value = 0
    dut.core_out.value = 0
    dut.dvt.value = 0
    dut.dco.value = 0
    dut.rst_core.value = 1
    await ClockCycles(dut.clk_core, 20)
    dut.rst_core.value = 0
    # the registers are written only through the (LFSR-driven) GP0 harness, which practically
    # never hits their address: set what the datapaths need by deposit, in both copies
    for inst in (dut.a, dut.b):
        inst.regs.en.value = 1
        inst.regs.ring_size.value = 1 << 20
        inst.regs.ring_base.value = 0x0B000
        inst.regs.in_base.value = 0x0C000
        inst.regs.ref_base.value = 0x0E000
        inst.regs.idr_interval.value = 10
    cocotb.start_soon(b.video())
    cocotb.start_soon(b.core())
    cocotb.start_soon(b.watch())
    return b


@cocotb.test()
async def activity_and_dependence(dut):
    b = await start(dut)
    c = b.cnt
    await ClockCycles(dut.clk_px, HT * VT * 6)
    dut._log.info("counts after 6 frames: %s", c)
    # colour converter: every active pixel of the frames after the first vsync, 4:2:0 chroma
    assert c["y"] >= 4 * HA * VA and c["y"] % HA == 0, c
    assert abs(c["c"] * 4 - c["y"]) <= HA * 2, c
    # input-frame writer: two-beat luma and one-beat chroma writes
    assert c["aw"] >= 3 * (HA // 16) * (VA + VA // 2 * 2) // 2, c
    # sequencer + feeder: at least one whole frame (96 beats per MB) into the core
    assert c["pix"] >= (HA // 16) * (VA // 16) * 96, c
    # NAL writer: bursts to the ring and an index entry
    assert c["naw"] > 10, c
    assert int(dut.a.push_tog.value) or int(dut.a.nal.entry.value) > 0, "no index entry"
    assert all(n > 100 for n in c["obs"]), f"observation bits not toggling: {c['obs']}"
    assert c["mism"] == [0, 0, 0], f"the two copies differ on identical inputs: {c['mism']}"

    # ---- dependence on the inputs: copy b sees one flipped bit for one clock
    # a pixel bit: the pixel-clock observation (through the colour converter) and the PS-clock
    # one (through the FIFO into the write data)
    while not (int(dut.vtap.value) >> 27) & 1:
        await RisingEdge(dut.clk_px)
    dut.dvt.value = 1 << 13                    # green, bit 5
    await RisingEdge(dut.clk_px)
    dut.dvt.value = 0
    await ClockCycles(dut.clk_px, HT * VT)
    assert c["mism"][0] > 0, "obs_px does not depend on the pixel data"
    assert c["mism"][1] > 0, "obs_ps does not depend on the pixel data"
    assert c["mism"][2] == 0
    # a reference read address bit: the core-clock observation
    m0 = c["mism"][2]
    # (held for 300 clocks: several requests are accepted in that time)
    dut.dco.value = 1 << 50
    await ClockCycles(dut.clk_core, 300)
    dut.dco.value = 0
    await ClockCycles(dut.clk_core, 400)
    assert c["mism"][2] > m0, "obs_core does not depend on the reference read address"
