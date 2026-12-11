"""hp0_probe_sys (fabric side of ps7_hp0_probe_top): the GP0 map through two gp0_split levels
(Gate A regs, capture engine, probe), the probe's pattern bursts against the HP slave model,
and the capture engine fed by cap_testsrc, as jtag/hp0.tcl runs them on the board."""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge

from axi_models import Gp0Master, HpSlave
import capdrv as C

GATE, CAPR, PROBE = 0x40000000, 0x43C00000, 0x43C01000


async def setup(dut, seed, **kw):
    cocotb.start_soon(Clock(dut.aclk, 10, unit="ns").start())
    dut.aresetn.value = 0
    dut.btn.value = 0
    dut.sw.value = 0
    dut.hp_wcount.value = 0
    dut.hp_wacount.value = 0
    gp = Gp0Master(dut, dut.aclk, rng=random.Random(seed))
    hp = HpSlave(dut, dut.aclk, rng=random.Random(seed + 1), **kw)
    for _ in range(5):
        await RisingEdge(dut.aclk)
    dut.aresetn.value = 1
    for _ in range(3):
        await RisingEdge(dut.aclk)
    return gp, hp


async def pattern(dut, gp, hp, addr, count, ln, seed, cache=3, prot=0):
    await gp.write(PROBE + 0x08, addr)
    await gp.write(PROBE + 0x0C, count)
    await gp.write(PROBE + 0x10, seed)
    ctrl = (ln << 12) | (prot << 8) | (cache << 4)
    await gp.write(PROBE + 0x04, ctrl | 1)
    while (await gp.read(PROBE + 0x14)) & 1:
        pass
    st = await gp.read(PROBE + 0x14)
    assert st & 2 and not st & 4, hex(st)
    assert await gp.read(PROBE + 0x1C) == count
    beats = count * (ln + 1)
    for i in range(beats):
        a = addr + 8 * i
        lo = (a ^ seed) & 0xFFFFFFFF
        assert hp.read64(a) == ((~lo & 0xFFFFFFFF) << 32) | lo, hex(a)
    assert hp.read64(addr + 8 * beats) == 0
    return await gp.read(PROBE + 0x18)


@cocotb.test()
async def gp0_map_and_pattern(dut):
    gp, hp = await setup(dut, 1, aw_stall=0.3, w_stall=0.3, b_delay=(0, 20))
    assert await gp.read(GATE) == 0x564D4952
    assert await gp.read(GATE + 0x04) == 2
    await gp.write(GATE + 0x08, 0xCAFEF00D)
    assert await gp.read(GATE + 0x08) == 0xCAFEF00D
    assert await gp.read(PROBE) == 0x48503050
    assert await gp.read(CAPR) == C.MAGIC_VAL
    await gp.write(CAPR + C.RING_SIZE, 0x2000)
    assert await gp.read(CAPR + C.RING_SIZE) == 0x2000
    assert await gp.read(GATE + 0x08) == 0xCAFEF00D            # not clobbered by the cap write
    await pattern(dut, gp, hp, 0x0A000000, 1, 0, 0x11110000)
    await pattern(dut, gp, hp, 0x0A001000, 64, 15, 0x22220000)
    await pattern(dut, gp, hp, 0x0A003020, 37, 3, 0x33330000)
    await pattern(dut, gp, hp, 0x0A004008, 100, 0, 0x44440000)
    assert all(c == 3 for c in [int(dut.hp_awcache.value)])
    # error responses are reported
    hp.err_bursts = {hp.nburst + 2: 2}
    await gp.write(PROBE + 0x08, 0x0A008000)
    await gp.write(PROBE + 0x0C, 4)
    await gp.write(PROBE + 0x04, (15 << 12) | (3 << 4) | 1)
    while (await gp.read(PROBE + 0x14)) & 1:
        pass
    st = await gp.read(PROBE + 0x14)
    assert st & 4 and (st >> 4) & 3 == 2, hex(st)
    assert await gp.read(PROBE + 0x20) == 1


@cocotb.test()
async def throughput(dut):
    """No stalls: 16-beat bursts back to back (the board's T7 number is the real one)."""
    gp, hp = await setup(dut, 2)
    cyc = await pattern(dut, gp, hp, 0x0A200000, 64, 15, 0x77770000)
    dut._log.info(f"64 x 16 beats in {cyc} clocks: {64 * 16 * 8 * 100 / cyc:.0f} MB/s at 100 MHz")
    assert cyc < 64 * 17 + 40


@cocotb.test()
async def capture_with_testsrc(dut):
    gp, hp = await setup(dut, 3, aw_stall=0.2, w_stall=0.2, b_delay=(0, 20))
    base, size = 0x0A100000, 0x10000
    await gp.write(PROBE + 0x04, 0x32)
    await gp.write(CAPR + C.CTRL, 0)
    await gp.write(CAPR + C.RING_BASE, base)
    await gp.write(CAPR + C.RING_SIZE, size)
    await gp.write(CAPR + C.CTRL, C.CTRL_RESET)
    while (await gp.read(CAPR + C.STATUS)) & C.ST_RST_BUSY:
        pass
    await gp.write(CAPR + C.CTRL, 3)
    await gp.write(PROBE + 0x28, 1)
    await gp.write(PROBE + 0x2C, (360 << 16) | 192)
    await gp.write(PROBE + 0x04, 0x36)
    for _ in range(60000):
        await RisingEdge(dut.aclk)
    await gp.write(PROBE + 0x04, 0x32)
    await gp.write(CAPR + C.CTRL, 0)
    for _ in range(500):
        await RisingEdge(dut.aclk)
    n = (await gp.read(CAPR + C.STATUS)) >> 16
    drops = await gp.read(CAPR + C.DROP_RING)
    dut._log.info(f"{n} entries, {drops} dropped, src words {await gp.read(PROBE + 0x30)}")
    assert drops > 0 and n >= 40
    cons = C.Consumer(gp, hp, base, regs=CAPR, size=size)
    smp = None
    while await cons.take_one():
        pass
    for k, e in enumerate(cons.entries):
        assert e["hdr"] >> 63 and e["words"][0] == e["hdr"]
        assert e["len"] == 193 or k == len(cons.entries) - 1
        for w in e["words"][1:]:
            l, r = w & 0xFFFFFF, (w >> 24) & 0xFFFFFF
            assert r == ~l & 0xFFFFFF and w >> 48 == 0
            if smp is not None:
                assert l == (smp + 1) & 0xFFFFFF
            smp = l
    # refill after release: first entry carries the drops
    await gp.write(CAPR + C.CTRL, 3)
    await gp.write(PROBE + 0x04, 0x36)
    for _ in range(3000):
        await RisingEdge(dut.aclk)
    await gp.write(PROBE + 0x04, 0x32)
    await gp.write(CAPR + C.CTRL, 0)
    for _ in range(500):
        await RisingEdge(dut.aclk)
    e = await cons.take_one()
    assert e["disc"] and e["drop"] == min(drops, 255), (e["disc"], e["drop"], drops)
