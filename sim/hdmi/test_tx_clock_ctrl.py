"""tx_clock_ctrl against a Python PLLE2: a DRP register file (random background bits, then the
bitstream's class-P1 configuration, gen_tx_pll.INIT_CLASS) and a lock model that locks only
when the registers hold a valid configuration for the input clock (VCO 800-1600 MHz,
CLKOUT0 = 5x, CLKOUT1 = 1x, Fin >= 19 MHz) and the reset is released. Checks class selection
over 25-240 MHz, DRP reprogramming (only when the class changes), untouched register bits,
the lock filter (a short LOCKED glitch resets nothing), lock-loss and input-loss recovery,
that rx_valid going low alone (an RX event) leaves the TX running, and the LOCK/LKTABLE/filter
values against gen_tx_pll's tables.

Broken variant: BENCH_PARAMS='{"INIT_CLASS": 0}' (the controller believes the bitstream holds
P0 while it holds P1) must fail (an unneeded reprogramming at 148.5 MHz; at 165 MHz it would
skip a needed one)."""
import random
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "rtl/hdmi"))
import gen_tx_pll as gp  # noqa: E402

US = 1_000_000  # ps


class Pll:
    def __init__(self, dut):
        self.dut = dut
        rnd = random.Random(7)
        self.regs = {a: rnd.getrandbits(16) for a in range(128)}
        self.background = dict(self.regs)
        _, _, m, a, b = gp.PLL_CLASSES[gp.INIT_CLASS]
        for ad, keep, data in gp.pll_drp_writes(m, a, b):
            self.regs[ad] = (self.regs[ad] & keep) | data
        self.mhz = 0.0
        self.force_unlock = False
        self.force_lock = False
        self.writes = 0
        self.bad_addr = set()

    def decode(self, a):
        r1, r2 = self.regs[a], self.regs[a + 1]
        if (r2 >> 6) & 1:
            return 1
        return ((r1 >> 6) & 0x3F) + (r1 & 0x3F)

    def config_ok(self):
        m, d0, d1 = self.decode(0x14), self.decode(0x08), self.decode(0x0A)
        if not (self.mhz >= 19 and 800 <= self.mhz * m <= 1600 and d1 == m and d0 * 5 == m):
            return False
        lk = gp.PLL_LK.get(m)
        fl = gp.PLL_FILT_LOW.get(m)
        if lk is None:
            return False
        # lock and filter registers must hold this MULT's values
        for ad, keep, data in gp.pll_drp_writes(m, d0, d1):
            if ad in (0x18, 0x19, 0x1A, 0x4E, 0x4F) and (self.regs[ad] & ~keep & 0xFFFF) != data:
                return False
        return fl is not None

    async def drp(self):
        d = self.dut
        while True:
            await RisingEdge(d.clk)
            if int(d.den.value):
                assert int(d.pll_rst.value), "DRP access with the PLL out of reset"
                a = int(d.daddr.value)
                we = int(d.dwe.value)
                val = int(d.di.value) if we else 0
                for _ in range(3):
                    await RisingEdge(d.clk)
                if we:
                    if a == 0x28:
                        self.bad_addr.add(a)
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


async def wait_for(dut, sig, want, limit_us=3000):
    for _ in range(limit_us):
        await Timer(US, unit="ps")
        if int(getattr(dut, sig).value) == want:
            return
    raise AssertionError(f"{sig} never {want}: cls {dut.cls.value} rst {dut.pll_rst.value}")


@cocotb.test()
async def tx_pll_sequencing(dut):
    cocotb.start_soon(Clock(dut.clk, 8000, unit="ps").start())
    p = Pll(dut)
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

    await Timer(200 * US, unit="ps")
    assert int(dut.pll_rst.value) == 1 and int(dut.tx_ok.value) == 0, "no clock: PLL must be held in reset"

    def apply(mhz):
        p.mhz = mhz
        dut.tmds_khz.value = int(round(mhz * 1000))

    reprog = 0
    for mhz, cls in [(148.5, 1), (74.25, 2), (27.0, 3), (40.0, 2), (148.35, 1), (25.175, 3), (165.0, 0),
                     (108.0, 1), (239.0, 0), (241.5, 0)]:
        was_ok = int(dut.tx_ok.value)
        prev = p.decode(0x14)
        dut.rx_valid.value = 0          # an input change: the RX supervisor drops and re-validates
        apply(mhz)
        await Timer(60 * US, unit="ps")
        dut.rx_valid.value = 1
        changed = gp.PLL_CLASSES[cls][2] != prev
        if changed:
            reprog += 1
            if was_ok:
                await wait_for(dut, "tx_ok", 0)
        await wait_for(dut, "tx_ok", 1)
        assert int(dut.cls.value) == cls, (mhz, int(dut.cls.value))
        assert p.config_ok()
        assert int(dut.reprograms.value) == reprog, (mhz, int(dut.reprograms.value), reprog)
        dut._log.info("%.3f MHz -> class P%d, PLL M=%d D0=%d D1=%d VCO %.0f MHz, reprograms %d", mhz, cls,
                      p.decode(0x14), p.decode(0x08), p.decode(0x0A), mhz * p.decode(0x14), reprog)
    assert not p.bad_addr, "wrote the MMCM-only power register 0x28"

    # untouched register bits
    for c in gp.PLL_CLASSES:
        for ad, keep, data in gp.pll_drp_writes(*c[2:]):
            assert p.regs[ad] & keep == p.background[ad] & keep, f"DRP register 0x{ad:02x}: kept bits changed"

    # an RX event alone (rx_valid low for a while, same input clock): the TX stays up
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

    # lock lost for longer: reset pulse, re-lock, same class, no reprogramming
    p.force_unlock = True
    await wait_for(dut, "tx_ok", 0)
    await Timer(300 * US, unit="ps")
    p.force_unlock = False
    await wait_for(dut, "tx_ok", 1)
    assert int(dut.relocks.value) > r0 and int(dut.reprograms.value) == reprog
    dut._log.info("lock loss: %d reset pulse(s), re-locked without reprogramming", int(dut.relocks.value) - r0)

    # frequency moves into another class without an RX event (PLL keeps a false lock): two
    # samples later the controller restarts and reprograms
    p.force_lock = True
    dut.tmds_khz.value = 74250
    p.mhz = 74.25
    await wait_for(dut, "tx_ok", 0)
    p.force_lock = False
    await wait_for(dut, "tx_ok", 1)
    assert int(dut.cls.value) == 2 and int(dut.reprograms.value) == reprog + 1

    # input clock removed: lock lost, PLL back in reset, TX off
    apply(0)
    dut.rx_valid.value = 0
    await wait_for(dut, "tx_ok", 0)
    await Timer(300 * US, unit="ps")
    assert int(dut.pll_rst.value) == 1 and int(dut.tx_ok.value) == 0
    assert int(dut.drp_error.value) == 0
    dut._log.info("clock removed: PLL held in reset; %d DRP writes in all", p.writes)
