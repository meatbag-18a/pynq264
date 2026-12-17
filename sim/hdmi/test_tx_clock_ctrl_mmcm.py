"""tx_clock_ctrl with PRIM = "MMCM" (TX_BUFIO, docs/phases/data/tx-D.md) against a Python MMCME2: a
DRP register file (random background bits, then the bitstream's class-A configuration for the
expected BANDWIDTH) and a lock model that locks only when the registers hold the full table
configuration (counters, LKTABLE, loop filter of that BANDWIDTH) for a VCO of 600-1200 MHz with
CLKOUT0 = 5 x Fin, and the reset is released. Checks: class selection over 15-240 MHz (A 120-240,
B 60-120, C 30-60, D 15-30, none outside), reprogramming only on a class change, untouched kept
bits, no DRP access out of reset, tx_ok falls at least one sysclk before the MMCM reset rises on a
lock loss (the BUFR CLR ordering tx_bufio_clk relies on), tx_ok rises only while LOCKED, a short
LOCKED glitch resets nothing, an RX event alone leaves the TX running, input loss -> reset.

The expected BANDWIDTH is EXPECT_MMCM_BW, else BENCH_PARAMS' MMCM_BW, else the run.py default LOW.
Broken variant (must fail): EXPECT_MMCM_BW=LOW BENCH_PARAMS='{"MMCM_BW": "\\"OPTIMIZED\\""}'
(the controller programs the OPTIMIZED loop filter into a LOW MMCM)."""
import json
import os
import random
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "rtl/hdmi"))
import gen_tables as g  # noqa: E402

US = 1_000_000  # ps
BW = (os.environ.get("EXPECT_MMCM_BW")
      or json.loads(os.environ.get("BENCH_PARAMS", "{}")).get("MMCM_BW", "LOW")).strip("\"")
CLS = {c[2]: i for i, c in enumerate(g.MMCM_CLASSES)}     # MULT -> class index


class Mmcm:
    def __init__(self, dut):
        self.dut = dut
        rnd = random.Random(11)
        self.regs = {a: rnd.getrandbits(16) for a in range(128)}
        self.background = dict(self.regs)
        _, _, m, a, b = g.MMCM_CLASSES[0]
        for ad, keep, data in g.mmcm_drp_writes(m, a, b, BW):
            self.regs[ad] = (self.regs[ad] & keep) | data
        self.mhz = 0.0
        self.force_unlock = False
        self.force_lock = False
        self.writes = 0
        self.order_bad = 0

    def decode(self, a):
        r1, r2 = self.regs[a], self.regs[a + 1]
        if (r2 >> 6) & 1:
            return 1
        return ((r1 >> 6) & 0x3F) + (r1 & 0x3F)

    def config_ok(self):
        m, d0 = self.decode(0x14), self.decode(0x08)
        if not (600 <= self.mhz * m <= 1200 and d0 * 5 == m and m in CLS):
            return False
        for ad, keep, data in g.mmcm_drp_writes(*g.MMCM_CLASSES[CLS[m]][2:], BW):
            if (self.regs[ad] & ~keep & 0xFFFF) != data:
                return False
        return True

    async def drp(self):
        d = self.dut
        while True:
            await RisingEdge(d.clk)
            if int(d.den.value):
                assert int(d.pll_rst.value), "DRP access with the MMCM out of reset"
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
            ok = (not int(d.pll_rst.value) and (self.config_ok() or self.force_lock) and not self.force_unlock
                  and self.mhz)
            d.locked_async.value = 1 if ok else 0
            await Timer(US // 4, unit="ps")

    async def order(self):
        """tx_ok must be low on the sysclk edge before the one that raises the MMCM reset, and
        must only be high while the MMCM is out of reset."""
        d = self.dut
        ok_prev = 0
        rst_prev = int(d.pll_rst.value)
        while True:
            await RisingEdge(d.clk)
            await Timer(1, unit="ps")
            ok, rst = int(d.tx_ok.value), int(d.pll_rst.value)
            if rst and not rst_prev and ok_prev:
                self.order_bad += 1
            if ok and rst:
                self.order_bad += 1
            ok_prev, rst_prev = ok, rst


async def wait_for(dut, sig, want, limit_us=3000):
    for _ in range(limit_us):
        await Timer(US, unit="ps")
        if int(getattr(dut, sig).value) == want:
            return
    raise AssertionError(f"{sig} never {want}: cls {dut.cls.value} rst {dut.pll_rst.value}")


@cocotb.test()
async def tx_mmcm_sequencing(dut):
    dut._log.info("expecting the BANDWIDTH %s DRP table", BW)
    cocotb.start_soon(Clock(dut.clk, 8000, unit="ps").start())
    p = Mmcm(dut)
    dut.dout.value = 0
    dut.drdy.value = 0
    dut.tmds_khz.value = 0
    dut.rx_valid.value = 0
    dut.locked_async.value = 0
    dut.rst.value = 1
    for _ in range(4):
        await RisingEdge(dut.clk)
    dut.rst.value = 0
    cocotb.start_soon(p.drp())
    cocotb.start_soon(p.lock())
    cocotb.start_soon(p.order())

    await Timer(200 * US, unit="ps")
    assert int(dut.pll_rst.value) == 1 and int(dut.tx_ok.value) == 0, "no clock: MMCM must be held in reset"

    def apply(mhz):
        p.mhz = mhz
        dut.tmds_khz.value = int(round(mhz * 1000))

    reprog = 0
    for mhz, cls in [(148.5, 0), (74.25, 1), (27.0, 3), (40.0, 2), (148.35, 0), (25.175, 3), (165.0, 0),
                     (108.0, 1), (239.0, 0), (15.5, 3), (59.4, 2)]:
        was_ok = int(dut.tx_ok.value)
        prev = p.decode(0x14)
        dut.rx_valid.value = 0
        apply(mhz)
        await Timer(60 * US, unit="ps")
        dut.rx_valid.value = 1
        changed = g.MMCM_CLASSES[cls][2] != prev
        if changed:
            reprog += 1
            if was_ok:
                await wait_for(dut, "tx_ok", 0)
        await wait_for(dut, "tx_ok", 1)
        assert int(dut.cls.value) == cls, (mhz, int(dut.cls.value))
        assert p.config_ok()
        assert int(dut.reprograms.value) == reprog, (mhz, int(dut.reprograms.value), reprog)
        dut._log.info("%.3f MHz -> class %s, MMCM M=%d D0=%d VCO %.0f MHz, reprograms %d", mhz,
                      g.MMCM_CLASSES[cls][0], p.decode(0x14), p.decode(0x08), mhz * p.decode(0x14), reprog)

    for c in g.MMCM_CLASSES:
        for ad, keep, data in g.mmcm_drp_writes(*c[2:], BW):
            assert p.regs[ad] & keep == p.background[ad] & keep, f"DRP register 0x{ad:02x}: kept bits changed"

    # out of range: 241.5 MHz (no class): after an RX event the MMCM stays in reset
    dut.rx_valid.value = 0
    apply(241.5)
    await wait_for(dut, "tx_ok", 0)
    dut.rx_valid.value = 1
    await Timer(300 * US, unit="ps")
    assert int(dut.tx_ok.value) == 0 and int(dut.pll_rst.value) == 1, "241.5 MHz has no MMCM class"
    dut.rx_valid.value = 0
    apply(148.5)
    await Timer(60 * US, unit="ps")
    dut.rx_valid.value = 1
    await wait_for(dut, "tx_ok", 1)
    reprog = int(dut.reprograms.value)

    # an RX event alone: the TX stays up
    r0 = int(dut.relocks.value)
    dut.rx_valid.value = 0
    for _ in range(300):
        await Timer(US, unit="ps")
        assert int(dut.tx_ok.value) == 1, "an RX event reset the TX clock"
    dut.rx_valid.value = 1

    # a LOCKED glitch shorter than LOSS_US: nothing happens
    p.force_unlock = True
    await Timer(20 * US, unit="ps")
    p.force_unlock = False
    for _ in range(100):
        await Timer(US, unit="ps")
        assert int(dut.tx_ok.value) == 1, "a short LOCKED glitch reset the TX"
    assert int(dut.relocks.value) == r0

    # lock lost for longer: tx_ok (BUFR CLR) first, then the reset pulse; re-lock, no reprogramming
    p.force_unlock = True
    await wait_for(dut, "tx_ok", 0)
    await Timer(300 * US, unit="ps")
    p.force_unlock = False
    await wait_for(dut, "tx_ok", 1)
    assert int(dut.relocks.value) > r0 and int(dut.reprograms.value) == reprog

    # input removed: MMCM back in reset, TX off
    apply(0)
    dut.rx_valid.value = 0
    await wait_for(dut, "tx_ok", 0)
    await Timer(300 * US, unit="ps")
    assert int(dut.pll_rst.value) == 1 and int(dut.tx_ok.value) == 0
    assert int(dut.drp_error.value) == 0
    assert p.order_bad == 0, f"{p.order_bad} tx_ok / MMCM reset ordering violations"
    dut._log.info("%d DRP writes; tx_ok / reset ordering ok", p.writes)
