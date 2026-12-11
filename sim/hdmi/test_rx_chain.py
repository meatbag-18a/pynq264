"""RX chain: lanes lock at the eye centre despite skew and a jitter window,
deskew lines them up, and the deskewed symbols equal the transmitted ones
bit for bit. The decoded tap reproduces the raster, pixels, and islands."""
import cocotb
from cocotb.triggers import RisingEdge, ReadOnly, with_timeout

import hdmi_model as m
from clocks import run_clocks

HT, VT = 152, 13


async def reset(dut):
    cocotb.start_soon(run_clocks(dut.clk_x1, dut.clk_x5))
    dut.rescan.value = 0
    dut.rst.value = 1
    for _ in range(8):
        await RisingEdge(dut.clk_x1)
    dut.rst.value = 0


async def wait_lock(dut, limit=40000):
    for i in range(limit):
        await RisingEdge(dut.clk_x1)
        if i % 10000 == 0:
            dut._log.info("clk %d lanes %s deskew %s eyes %s offs %s", i, dut.lane_locked.value,
                          dut.deskew_locked.value, dut.eye_len.value, dut.offsets.value)
        if dut.deskew_locked.value.is_resolvable and int(dut.deskew_locked.value):
            return i
    raise AssertionError(f"no lock: lanes {dut.lane_locked.value} deskew {dut.deskew_locked.value}")


async def capture(dut, n):
    tx, rx, tap = [], [], []
    for _ in range(n):
        await RisingEdge(dut.clk_x1)
        await ReadOnly()
        tx.append((int(dut.q0.value), int(dut.q1.value), int(dut.q2.value)))
        rx.append((int(dut.s0.value), int(dut.s1.value), int(dut.s2.value)))
        tap.append((int(dut.de.value), int(dut.hsync.value), int(dut.vsync.value), int(dut.rgb.value),
                    int(dut.isl.value), int(dut.isl_nib.value), int(dut.isl_start.value),
                    int(dut.err_invalid.value), int(dut.err_disp.value)))
    return tx, rx, tap


def find_latency(tx, rx):
    for lat in range(0, 64):
        if rx[lat:lat + 2000] == tx[:2000]:
            return lat
    raise AssertionError("received symbols never match the transmitted ones")


@cocotb.test()
async def lock_and_bit_exact(dut):
    await reset(dut)
    cyc = await wait_lock(dut)
    eyes = [(int(dut.eye_len.value) >> (5 * i)) & 31 for i in range(3)]
    offs = [(int(dut.offsets.value) >> (4 * i)) & 15 for i in range(3)]
    dl = [(int(dut.delays.value) >> (3 * i)) & 7 for i in range(3)]
    dut._log.info("locked after %d clocks: eye widths %s taps, offsets %s, deskew delays %s", cyc, eyes, offs, dl)
    assert all(3 <= e <= 9 for e in eyes), eyes
    for _ in range(HT * VT):        # let the decoder see a whole frame
        await RisingEdge(dut.clk_x1)
    n = HT * VT * 4
    tx, rx, tap = await capture(dut, n + 64)
    lat = find_latency(tx, rx)
    mism = sum(1 for a, b in zip(tx, rx[lat:lat + n]) if a != b)
    assert mism == 0, f"{mism} symbol mismatches"
    dut._log.info("%d symbols x 3 lanes bit-exact (latency %d clocks)", n, lat)

    assert not any(t[7] or t[8] for t in tap), "error strobes while locked"
    # tap: rebuild active lines and compare with the model sink on tx
    sink = m.Sink()
    for s in tx[:n]:
        sink.push(s)
    lines, cur, prev_de = [], None, 0
    for t in tap:
        de, rgb = t[0], t[3]
        if de and not prev_de:
            cur = []
        if de:
            cur.append(((rgb >> 16) & 255, (rgb >> 8) & 255, rgb & 255))
        if prev_de and not de:
            lines.append(cur)
        prev_de = de
    lines = lines[1:]           # the capture starts mid-line
    model_lines = [ln for f in sink.frames for ln in f] + sink.lines
    assert lines and all(len(ln) == 32 for ln in lines), [len(ln) for ln in lines][:10]
    joined = "".join(map(str, model_lines))
    assert all(str(ln) in joined for ln in lines), "decoded pixels differ from the model"
    nisl = sum(t[6] for t in tap)
    assert nisl >= 4 * VT - 2, nisl
    assert int(dut.h_total.value) == HT and int(dut.v_total.value) == VT
    assert int(dut.h_active.value) == 32 and int(dut.v_active.value) == 6
    dut._log.info("tap: %d lines of 32 pixels, %d islands, mode %dx%d total %dx%d", len(lines), nisl,
                  int(dut.h_active.value), int(dut.v_active.value), HT, VT)


@cocotb.test()
async def rescan_relocks(dut):
    await reset(dut)
    await wait_lock(dut)
    dut.rescan.value = 1
    await RisingEdge(dut.clk_x1)
    dut.rescan.value = 0
    await RisingEdge(dut.clk_x1)
    await RisingEdge(dut.clk_x1)
    assert int(dut.lane_locked.value) != 7
    cyc = await wait_lock(dut)
    tx, rx, _ = await capture(dut, 3000)
    lat = find_latency(tx, rx)
    dut._log.info("relocked after rescan in %d clocks, latency %d", cyc, lat)
