"""fe_inwr alone: drain time after the last active line against the vertical blanking.

The FIFO entries of a frame's last macroblock rows are fed at the rate fe_pack produces
them for a real video timing (one luma entry per 8 pixels; on odd rows a Cb and a Cr entry
per 16 pixels; horizontal blanking between lines), into a DDR model that stalls AWREADY /
WREADY 40 % of the time and answers B up to `b_delay` clocks late (FCLK0 = 100 MHz). The
writer must hand the frame over (all copies of the last row written, all B responses in)
before the next frame's first active pixel, and the FIFOs (511 entries) must not overflow.
The picture has the mode's width and the mode's row padding (1080 -> 1088: the last row is
written 9 times); the rows above are the steady state (the writer keeps up with them, see
the peak fill before the last row)."""
import cocotb
from cocotb.triggers import ClockCycles, RisingEdge

from fe_tb import fifo_entries, ycc_bytes
from test_inwr import idle, init, pic

FCLK = 100.0                                   # MHz
# name, h_active, v_active, h_total, v_total, pixel clock (MHz)
MODES = [
    ("1080p60", 1920, 1080, 2200, 1125, 148.5),
    ("1080p50", 1920, 1080, 2640, 1125, 148.5),
    ("720p60", 1280, 720, 1650, 750, 74.25),
    ("576p50", 720, 576, 864, 625, 27.0),
    ("480p60", 720, 480, 858, 525, 27.0),
]
# (name, HpSlave settings, checked): the first is the setting of the end-to-end bench
# (wide_backpressure); the second is a stress setting that is only logged: with B 30-60
# clocks late and at most MAXO = 8 bursts outstanding the writer is latency bound at about
# 6 clocks per burst, below the 1080p60 rate even on ordinary rows (the FIFO fill grows
# before the last row), so it measures steady-state throughput, not the drain
DDR = [
    ("40 % stalls, B 0-30", dict(aw_stall=0.4, w_stall=0.4, b_delay=(0, 30)), True),
    ("40 % stalls, B 30-60", dict(aw_stall=0.4, w_stall=0.4, b_delay=(30, 60)), False),
]
FIFO_CAP = 511


async def one(dut, hp, feed, enc, rng, mode):
    name, ha, va, ht, vt, fpix = mode
    r = va % 16 or 16
    h = 32 + r                                  # two full MB rows, then the mode's last MB row
    ycc = pic(rng, ha, h)
    lu, ch = fifo_entries(ycc, pts=5)
    clk_px = FCLK / fpix                        # FCLK0 clocks per pixel
    # (clock, fifo, entry): header, then per line the luma entries as their 8th pixel
    # arrives, Cb / Cr of odd lines at every 16th pixel, terminators after the last pixel
    ev = [(0, "l", lu[0]), (0, "c", ch[0])]
    li, ci = 1, 1
    for y in range(h):
        t0 = 10 + y * ht * clk_px
        for k in range(ha // 8):
            t = int(t0 + (k + 1) * 8 * clk_px)
            ev.append((t, "l", lu[li]))
            li += 1
            if y % 2 == 1 and k % 2 == 1:
                ev.append((t, "c", ch[ci]))
                ev.append((t + 1, "c", ch[ci + 1]))
                ci += 2
    t_last = max(t for t, _, _ in ev)
    ev.append((t_last + 1, "l", lu[li]))
    ev.append((t_last + 1, "c", ch[ci]))
    assert li == len(lu) - 1 and ci == len(ch) - 1
    ev.sort(key=lambda e: e[0])
    # the next frame's first active pixel: v blanking lines plus the h blanking of the last line
    blank = ((vt - va) * ht + (ht - ha)) * clk_px
    n0 = len(enc.frames)
    peak = {"l": 0, "c": 0}
    peak_before_last = 0
    last_row_start = 10 + (h - r) * ht * clk_px
    cyc, i = 0, 0
    t_hand = None
    while t_hand is None:
        await RisingEdge(dut.clk)
        while i < len(ev) and ev[i][0] <= cyc:
            feed.q[ev[i][1]].append(ev[i][2])
            i += 1
        for n in ("l", "c"):
            fill = len(feed.q[n]) + (feed.head[n] is not None)
            peak[n] = max(peak[n], fill)
            if cyc < last_row_start:
                peak_before_last = max(peak_before_last, fill)
        if len(enc.frames) > n0:
            t_hand = cyc
        cyc += 1
        assert cyc < t_last + 20 * blank, f"{name}: frame not handed over"
    await idle(dut, hp, feed)
    f = enc.frames[n0]
    assert f["data"] == ycc_bytes(ycc), f"{name}: buffer contents"
    drain = t_hand - t_last
    return dict(name=name, vpad=-va % 16, drain=drain, blank=blank, peak=peak, pre=peak_before_last,
                line=ht * clk_px)


@cocotb.test()
async def drain_vs_blanking(dut):
    """Per mode and DDR setting: drain after the last active pixel < time to the next frame's
    first active pixel, with margin; FIFO fill < 511. The table goes to the log."""
    hp, feed, enc, rng = await init(dut, enc_kw=dict(hold=50))
    rows = []
    for dname, kw, checked in DDR:
        for k, v in kw.items():
            setattr(hp, k, v)
        for mode in MODES:
            res = await one(dut, hp, feed, enc, rng, mode)
            res["ddr"], res["checked"] = dname, checked
            rows.append(res)
            await ClockCycles(dut.clk, 100)
    dut._log.info("mode     | vpad | DDR                  | drain us | lines | blanking us | lines | margin us "
                  "| peak fill luma / chroma (before last row)")
    bad = []
    for s in rows:
        d, b, ln = s["drain"] / FCLK, s["blank"] / FCLK, s["line"]
        dut._log.info(f"{s['name']:8} | {s['vpad']:4} | {s['ddr']:20} | {d:8.1f} | {s['drain'] / ln:5.1f} | "
                      f"{b:11.1f} | {s['blank'] / ln:5.1f} | {b - d:9.1f} | {s['peak']['l']} / {s['peak']['c']} "
                      f"({s['pre']})")
        if s["checked"] and (s["drain"] > 0.5 * s["blank"] or max(s["peak"].values()) >= FIFO_CAP):
            bad.append(s["name"] + " " + s["ddr"])
    assert not bad, f"drain over half the blanking or FIFO overflow: {bad}"
    assert int(dut.err_frame.value) == 0 and int(dut.err_axi.value) == 0 and enc.drops == 0
