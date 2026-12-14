"""edid_proxy end to end: a monitor model on the HDMI OUT DDC -> edid_proxy
(+ ddc_master) -> edid_i2c (EXT = 1) -> a source-side I2C master on HDMI IN.

Every served EDID is compared with edid_tools.proxy_model (bit-exact) and
checked by edid_tools.check (properties); fallback cases must serve exactly
edid.hex. Also: E-DDC segment reads, clock stretching, retries, hot-plug
with the integration's HPD logic (`hold`), the replug-only path, and that
the served EDID never changes while the source HPD is high or a read is in
progress."""
import os
from pathlib import Path

import cocotb
from cocotb.triggers import ClockCycles, FallingEdge

import edid_tools as et
from ddc_models import Monitor, Source

FIXED = et.load(os.environ["EDID_HEX"])
E_NAMES = {0: "ok", 1: "NAK", 2: "timeout", 3: "base checksum", 4: "header", 5: "ext checksum",
           6: "CEA unparseable", 15: "none"}


def status(dut):
    s = int(dut.status.value)
    return dict(err=s & 15, ext_en=(s >> 4) & 1, hold=(s >> 6) & 1, moved=(s >> 8) & 1,
                builtin=(s >> 9) & 1, has_cea=(s >> 10) & 1, nexts=(s >> 11) & 7, att=(s >> 14) & 3,
                acq=(s >> 16) & 255, chg=(s >> 24) & 255)


_live = []


async def setup(dut, edid, stretch_ns=0, hpd=1):
    while _live:                       # models left over from the previous test / phase
        _live.pop().stop()
    dut.rst.value = 1
    dut.sink_hpd.value = hpd
    dut.rescan.value = 0
    dut.hold_en.value = 1
    dut.mon_scl_low.value = 0
    dut.mon_sda_low.value = 0
    mon = Monitor(dut.ddc_scl, dut.ddc_sda, dut.mon_scl_low, dut.mon_sda_low, edid, stretch_ns)
    src = Source(dut.src_scl, dut.src_sda, dut.src_sda_low)
    _live.extend([mon, src])
    await ClockCycles(dut.clk, 10)
    dut.rst.value = 0
    return mon, src


async def pulse(dut, sig):
    """One-clock pulse, driven on falling edges (no race with the DUT's rising edge)."""
    await FallingEdge(dut.clk)
    sig.value = 1
    await FallingEdge(dut.clk)
    sig.value = 0


async def settle(dut, timeout_cycles=3_000_000):
    """Wait for an acquisition to start and finish, then for the source HPD."""
    for _ in range(timeout_cycles // 100):
        await ClockCycles(dut.clk, 100)
        if int(dut.dut.mst.value) == 1 and not int(dut.hold.value) and int(dut.src_hpd.value):  # mst one-hot: M_IDLE
            return
    raise AssertionError(f"proxy did not settle: {status(dut)}")


async def read_and_check(dut, src, edid, name):
    served = await src.read_edid()
    st = status(dut)
    want = et.proxy_model(edid) if edid is not None else None
    if want is None:
        assert not st["ext_en"], st
        assert served == FIXED, "fallback must serve edid.hex"
        et.check(served, "FPGA MIRROR")
    else:
        assert st["ext_en"] and st["err"] == 0, st
        if served != want:
            i = next(i for i in range(256) if served[i] != want[i])
            raise AssertionError(f"served EDID differs from the model at {i}: {served[i]:02x} != {want[i]:02x}")
        et.check(served, name)
    assert int(dut.bad_flips.value) == 0
    return served, st


async def one_monitor(dut, key, stretch_ns=0):
    edid = et.MONITORS[key]() if key else None
    mon, src = await setup(dut, edid, stretch_ns)
    await settle(dut)
    served, st = await read_and_check(dut, src, edid, et.NAMES.get(key))
    dut._log.info("%s: %s, proxy read %d bytes (segments %s), status %s", key or "no monitor",
                  "proxied" if st["ext_en"] else "fallback", mon.reads, mon.segments,
                  {k: (E_NAMES[v] if k == "err" else v) for k, v in st.items()})
    mon.stop()
    return mon, st


@cocotb.test()
async def no_monitor(dut):
    """Nothing on the DDC: NAK, 3 attempts, fixed EDID."""
    _, st = await one_monitor(dut, None)
    assert st["err"] == 1 and st["att"] == 2, st


@cocotb.test()
async def monitor_1080p(dut):
    _, st = await one_monitor(dut, "1080p")
    assert st["has_cea"] and not st["moved"] and not st["builtin"]


@cocotb.test()
async def tv_4k_segments_stretch(dut):
    """4K TV: DisplayID block 1, CEA in block 2 (segment 1), clock stretching."""
    mon, st = await one_monitor(dut, "4k_tv", stretch_ns=600)
    assert mon.segments and mon.segments[-1] == 1, mon.segments
    assert st["moved"] and st["has_cea"] and st["nexts"] == 3


@cocotb.test()
async def dvi_monitor(dut):
    _, st = await one_monitor(dut, "dvi")
    assert st["builtin"] and not st["has_cea"]


@cocotb.test()
async def tv_720p(dut):
    await one_monitor(dut, "720p_tv")


@cocotb.test()
async def bad_checksum(dut):
    _, st = await one_monitor(dut, "bad_csum")
    assert st["err"] == 3 and st["att"] == 2, st


@cocotb.test()
async def bad_header_and_cea(dut):
    """Corrupt header (checksum fixed up), and a CEA block whose first data block overruns d."""
    e = bytearray(et.mon_1080p())
    e[1] = 0xfe
    e[127] = et.csum(e[:127])
    _, src = await setup(dut, bytes(e))
    await settle(dut)
    await read_and_check(dut, src, None, None)
    assert status(dut)["err"] == 4
    e = bytearray(et.mon_1080p())
    e[130] = 6                                   # d = 6: the first data block (9 bytes) runs past it
    e[255] = et.csum(e[128:255])
    assert et.proxy_model(bytes(e)) is None
    _, src = await setup(dut, bytes(e))
    await settle(dut)
    await read_and_check(dut, src, None, None)
    assert status(dut)["err"] == 6


@cocotb.test()
async def hotplug(dut):
    """1080p monitor -> 4K TV (sink HPD low/high) -> unplugged -> 1080p again; rescan with
    the same monitor changes nothing. The source HPD stays low until the new EDID is served."""
    a, b = et.mon_1080p(), et.mon_4k()
    mon, src = await setup(dut, a)
    await settle(dut)
    await read_and_check(dut, src, a, "PC-MON 24")
    flips0 = int(dut.flips.value)

    # unplug + plug a different monitor
    dut.sink_hpd.value = 0
    await ClockCycles(dut.clk, 2000)
    mon.edid = b
    dut.sink_hpd.value = 1
    await ClockCycles(dut.clk, 20)
    assert not int(dut.src_hpd.value)
    await settle(dut)
    await read_and_check(dut, src, b, "TV-55UHD")

    # unplug for good: back to the fixed EDID
    mon.edid = None
    dut.sink_hpd.value = 0
    await ClockCycles(dut.clk, 20)
    await settle(dut)
    await read_and_check(dut, src, None, None)

    # monitor back; then a rescan of the same monitor: no change, no flip
    mon.edid = a
    dut.sink_hpd.value = 1
    await ClockCycles(dut.clk, 20)
    await settle(dut)
    await read_and_check(dut, src, a, "PC-MON 24")
    n = int(dut.flips.value)
    await pulse(dut, dut.rescan)
    await ClockCycles(dut.clk, 20)
    await settle(dut)
    assert int(dut.flips.value) == n, "identical EDID re-read must not flip"
    assert n - flips0 == 3, (flips0, n)
    assert int(dut.bad_flips.value) == 0
    mon.stop()


@cocotb.test()
async def replug_path(dut):
    """Integration without `hold`: the change waits for a replug-driven HPD drop."""
    a, b = et.mon_720p_tv(), et.mon_1080p()
    mon, src = await setup(dut, a)
    await settle(dut)
    await read_and_check(dut, src, a, "HD READY TV")
    dut.hold_en.value = 0
    r0 = int(dut.replugs.value)
    mon.edid = b
    await pulse(dut, dut.rescan)
    await ClockCycles(dut.clk, 20)
    await settle(dut)
    assert int(dut.replugs.value) > r0, "no replug request"
    await ClockCycles(dut.clk, 5000)
    await read_and_check(dut, src, b, "PC-MON 24")
    mon.stop()


@cocotb.test()
async def source_reading_during_change(dut):
    """The source keeps reading while the monitor changes (hold disabled, so the source HPD
    stays high until the replug): every read returns one whole EDID, old or new."""
    a, b = et.mon_1080p(), et.mon_dvi()
    mon, src = await setup(dut, a)
    await settle(dut)
    dut.hold_en.value = 0
    ma, mb = et.proxy_model(a), et.proxy_model(b)
    mon.edid = b
    await pulse(dut, dut.rescan)
    seen = set()
    for _ in range(6):
        got = await src.read_edid()
        assert got in (ma, mb), "torn EDID read"
        seen.add(got == mb)
    assert seen == {False, True} or int(dut.flips.value) > 0
    assert int(dut.bad_flips.value) == 0
    mon.stop()
