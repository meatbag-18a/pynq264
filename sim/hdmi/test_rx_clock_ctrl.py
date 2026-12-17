"""rx_clock_ctrl + mmcm_drp against a Python MMCM: a DRP register file (random background
bits, then the bitstream's class-A configuration) and a lock model that locks only when the
registers hold a valid configuration for the applied TMDS clock (VCO 600-1200 MHz, CLKOUT0 =
5x, CLKOUT1 = 1x). Checks class selection over 15-240 MHz, DRP reprogramming, untouched
register bits, no-clock reset, lock-loss recovery. Each class's registers must hold the
table's full configuration (counters, lock, loop filter) for the bandwidth the bench expects:
EXPECT_MMCM_BW, else BENCH_PARAMS' MMCM_BW, else OPTIMIZED (a mismatch is the broken variant). Icarus
needs the string quoted: BENCH_PARAMS='{"MMCM_BW": "\\"LOW\\""}'."""
import json
import os
import random
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import Edge, FallingEdge, RisingEdge, Timer, First

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "rtl/hdmi"))
import gen_tables as g  # noqa: E402

US = 1_000_000  # ps
BW = (os.environ.get("EXPECT_MMCM_BW")
      or json.loads(os.environ.get("BENCH_PARAMS", "{}")).get("MMCM_BW", "OPTIMIZED")).strip("\"")


class Mmcm:
    def __init__(self, dut):
        self.dut = dut
        rnd = random.Random(4)
        self.regs = {a: rnd.getrandbits(16) for a in range(128)}
        self.background = dict(self.regs)
        for a, keep, data in g.mmcm_drp_writes(5, 1, 5, BW):   # bitstream = class A
            self.regs[a] = (self.regs[a] & keep) | data
        self.mhz = 0.0
        self.force_unlock = False
        self.writes = 0

    def decode(self, a):
        r1, r2 = self.regs[a], self.regs[a + 1]
        if (r2 >> 6) & 1:
            return 1
        return ((r1 >> 6) & 0x3F) + (r1 & 0x3F)

    def config_ok(self):
        m, d0, d1 = self.decode(0x14), self.decode(0x08), self.decode(0x0A)
        return 600 <= self.mhz * m <= 1200 and d1 == m and d0 * 5 == m

    async def drp(self):
        d = self.dut
        while True:
            await RisingEdge(d.clk)
            if int(d.den.value):
                a = int(d.daddr.value)
                we = int(d.dwe.value)
                val = int(d.di.value) if we else 0
                for _ in range(3):
                    await RisingEdge(d.clk)
                if we:
                    self.regs[a] = val
                    self.writes += 1
                d.dout.value = self.regs[a]
                d.drdy.value = 1
                await RisingEdge(d.clk)
                d.drdy.value = 0

    async def lock(self):
        d = self.dut
        while True:
            if int(d.mmcm_rst.value) or not self.config_ok() or self.force_unlock or self.mhz == 0:
                d.locked_async.value = 0
            else:
                d.locked_async.value = 1
            await Timer(US // 2, unit="ps")

    async def tmds(self):
        d = self.dut
        v = 0
        while True:
            if self.mhz == 0:
                await Timer(US // 10, unit="ps")
                continue
            await Timer(int(8 * 1e6 / self.mhz), unit="ps")   # toggle every 8 TMDS clocks
            v ^= 1
            d.tclk_tog.value = v


async def wait_valid(dut, want, limit_us=4000):
    for _ in range(limit_us):
        await Timer(US, unit="ps")
        if int(dut.cls_valid.value) == want:
            return
    raise AssertionError(f"cls_valid never {want}: cls {dut.cls.value} rst {dut.mmcm_rst.value}")


@cocotb.test()
async def class_switching(dut):
    cocotb.start_soon(Clock(dut.clk, 8000, unit="ps").start())
    m = Mmcm(dut)
    dut._log.info("expecting the BANDWIDTH %s DRP table", BW)
    dut.dout.value = 0
    dut.drdy.value = 0
    dut.tclk_tog.value = 0
    dut.locked_async.value = 0
    dut.rst.value = 1
    for _ in range(4):
        await RisingEdge(dut.clk)
    dut.rst.value = 0
    cocotb.start_soon(m.drp())
    cocotb.start_soon(m.lock())
    cocotb.start_soon(m.tmds())

    await Timer(200 * US, unit="ps")
    assert int(dut.mmcm_rst.value) == 1 and int(dut.cls_valid.value) == 0, "no clock: MMCM must be held in reset"

    expect_reprog = 0
    for mhz, cls in [(148.5, 0), (74.25, 1), (27.0, 3), (40.0, 2), (148.35, 0), (25.175, 3), (108.0, 1)]:
        prev = int(dut.cls.value)
        m.mhz = mhz
        if cls != prev:
            expect_reprog += 1
        await wait_valid(dut, 0) if int(dut.cls_valid.value) and cls != prev else None
        await wait_valid(dut, 1)
        khz = int(dut.tmds_khz.value)
        assert int(dut.cls.value) == cls, (mhz, int(dut.cls.value))
        assert abs(khz - mhz * 1000) <= 400 + mhz * 2, (mhz, khz)     # 400 kHz step at WIN_US=20
        assert m.config_ok()
        mult, d0, d1 = g.MMCM_CLASSES[cls][2:]
        for a, keep, data in g.mmcm_drp_writes(mult, d0, d1, BW):
            assert m.regs[a] & ~keep & 0xFFFF == data, f"class {cls} {BW}: DRP 0x{a:02x} = {m.regs[a]:04x}"
        assert int(dut.reprograms.value) == expect_reprog, (mhz, int(dut.reprograms.value), expect_reprog)
        dut._log.info("%.3f MHz -> class %d (measured %d kHz), MMCM M=%d D0=%d D1=%d, reprograms %d",
                      mhz, cls, khz, m.decode(0x14), m.decode(0x08), m.decode(0x0A), expect_reprog)

    # bits outside the XAPP888 fields keep their (random) background values
    for a, keep, data in g.mmcm_drp_writes(5, 1, 5, BW):
        assert m.regs[a] & keep == m.background[a] & keep, f"DRP register 0x{a:02x}: kept bits changed"

    # lock lost with the clock still there: reset pulse, re-lock, same class, no reprogram
    r0 = int(dut.relocks.value)
    m.force_unlock = True
    await wait_valid(dut, 0)
    await Timer(1500 * US, unit="ps")
    m.force_unlock = False
    await wait_valid(dut, 1)
    assert int(dut.relocks.value) > r0 and int(dut.reprograms.value) == expect_reprog
    dut._log.info("lock loss: %d reset pulse(s), re-locked without reprogramming", int(dut.relocks.value) - r0)

    # clock removed: back to reset
    m.mhz = 0
    await wait_valid(dut, 0)
    await Timer(200 * US, unit="ps")
    assert int(dut.mmcm_rst.value) == 1
    assert int(dut.drp_error.value) == 0
    dut._log.info("clock removed: MMCM held in reset; %d DRP writes in all", m.writes)
