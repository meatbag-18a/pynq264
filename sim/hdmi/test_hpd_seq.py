"""Source HPD sequencing (rtl/hdmi/hpd_seq.vh, as included by hdmi_rx_board).

Four copies, each starting from its configuration state at time 0 (times
scaled, 1 ms = MS clocks):
  0 cold    no stimulus; source model "cold power-up"
  1 reload  no stimulus; source model "bitstream reload"
  2 hold    edid_hold high until 1500 ms (first EDID read still running)
  3 drops   BTN2/JTAG kick at 1500 ms, sink HPD change at 2500 ms,
            edid_replug at 3500 ms
Every HPD edge must match the expected sequence (1 s low after
configuration, 200 ms drops, hold extends the low, HPD_AUTOKICK extra drops
each HPD_AUTOKICK_GAP after the HPD went high, none when HPD_AUTOKICK = 0).

Source model, from the board results (docs/phases/03-results.md, PLAN.md
"Cold-start HPD"): an HPD rise after >= 100 ms low makes the source read the
EDID and start the link; the picture is up 1 s later and goes away while HPD
is low. Cold power-up (board powered with source connected, bitstream loaded
later): the first rise after configuration is not acted on (1 s low did not
help), a later drop (BTN2, 200 ms) is. Reload on a running board: the first
rise is acted on. Pass: picture up within 10 s of configuration and still up
at the end. With HPD_AUTOKICK = 0 (the old behaviour) the cold case fails.

Sink HPD qualification (HPDQ = 1, the hpdq mode bit; docs/phases/03-dropout-survey.md
§7 F1): the sink HPD change at 2500 ms starts the drop QUAL_MS (99 ms) later, and
the second test (sink_glitches) checks that sink HPD pulses of 1 clock, 10 ms and
98 ms do not drop the source HPD, while a 100 ms pulse and a lasting change do.

Override parameters for the broken variants:
    BENCH_PARAMS='{"HPD_AUTOKICK": 0}' sim/hdmi/run.py hpd_seq   (cold case fails)
    BENCH_PARAMS='{"HPDQ": 0}' sim/hdmi/run.py hpd_seq           (sink_glitches fails)
"""
import cocotb
from cocotb.triggers import Edge, ReadOnly, Timer

CLK_PS = 8000
TOL = 3                       # clocks of slack per edge interval


def v(s):
    return int(s.value)


@cocotb.test()
async def hpd_sequencing(dut):
    dut.kick.value = 0
    dut.sink.value = 0
    dut.hold.value = 0b0100
    dut.replug.value = 0
    await Timer(1, unit="ps")
    ms = v(dut.p_ms)
    ak = v(dut.p_autokick)
    gap = v(dut.p_gap_ms)
    q = v(dut.p_qual_ms) if v(dut.p_hpdq) else 0
    dut._log.info("MS=%d clocks, HPD_AUTOKICK=%d, gap %d ms, sink HPD qualification %d ms", ms, ak, gap, q)

    def kicks(rise_ms):
        """AK extra drops after the last scheduled rise: [(fall, rise), ...]"""
        out, t = [], rise_ms
        for _ in range(ak):
            out += [(t + gap, 0), (t + gap + 200, 1)]
            t += gap + 200
        return out

    exp = {
        0: [(1000, 1)] + kicks(1000),
        1: [(1000, 1)] + kicks(1000),
        2: [(1500, 1)] + kicks(1500),
        3: [(1000, 1), (1500, 0), (1700, 1), (2500 + q, 0), (2700 + q, 1), (3500, 0), (3700, 1)] + kicks(3700),
    }
    end_ms = max(e[-1][0] for e in exp.values()) + 3000
    edges = {i: [] for i in range(4)}

    async def monitor():
        prev = v(dut.hpd)
        while True:
            await Edge(dut.hpd)
            await ReadOnly()
            cur, c = v(dut.hpd), v(dut.cyc)
            for i in range(4):
                if (cur ^ prev) >> i & 1:
                    edges[i].append((c, cur >> i & 1))
            prev = cur

    async def pulse(sig, bit, at_ms, toggle=False):
        await Timer(at_ms * ms * CLK_PS - 1000, unit="ps")
        sig.value = v(sig) ^ (1 << bit)
        if not toggle:
            await Timer(CLK_PS, unit="ps")
            sig.value = v(sig) ^ (1 << bit)

    async def release_hold():
        await Timer(1500 * ms * CLK_PS, unit="ps")
        dut.hold.value = 0

    cocotb.start_soon(monitor())
    cocotb.start_soon(release_hold())
    cocotb.start_soon(pulse(dut.kick, 3, 1500))
    cocotb.start_soon(pulse(dut.sink, 3, 2500, toggle=True))
    cocotb.start_soon(pulse(dut.replug, 3, 3500))
    await Timer(end_ms * ms * CLK_PS, unit="ps")

    fails = []
    names = ["cold", "reload", "hold", "drops"]
    for i in range(4):
        got = edges[i]
        want = [(t * ms, lvl) for t, lvl in exp[i]]
        # each edge within TOL clocks of its expected time, measured from the previous edge
        ok = len(got) == len(want) and all(
            g[1] == w[1] and abs((g[0] - gp) - (w[0] - wp)) <= TOL
            for g, w, gp, wp in zip(got, want, [0] + [x[0] for x in got], [0] + [x[0] for x in want]))
        txt = ", ".join(f"{c / ms:.0f}ms{c - w[0]:+d}clk:{l}" if len(got) == len(want) else f"{c / ms:.1f}ms:{l}"
                        for (c, l), w in zip(got, want + [(0, 0)] * len(got)))
        dut._log.info("%-6s edges: %s", names[i], txt)
        if not ok:
            fails.append(f"{names[i]}: edges {txt}; expected " + ", ".join(f"{t}ms:{l}" for t, l in exp[i]))

    def source(i, cold):
        """Source model on copy i: (first picture time in ms or None, picture up at the end)."""
        low_since, ignored, up_at, first = 0.0, False, None, None
        for c, lvl in edges[i]:
            t = c / ms
            if lvl == 0:
                if up_at is not None and up_at <= t and first is None:
                    first = up_at
                low_since, up_at = t, None
            elif t - low_since >= 100:
                if cold and not ignored:
                    ignored = True
                else:
                    up_at = t + 1000
        if up_at is not None and up_at <= end_ms - 1000 and first is None:
            first = up_at
        return first, up_at is not None and up_at <= end_ms - 1000

    for i, cold in ((0, True), (1, False)):
        first, up = source(i, cold)
        dut._log.info("%-6s source model: picture first up at %s, up at the end: %s",
                      names[i], "never" if first is None else f"{first:.0f} ms", up)
        if not (up and first is not None and first <= 10000):
            fails.append(f"{names[i]} source model: no picture (first {first}, up at end {up})")

    assert not fails, "; ".join(fails)


@cocotb.test()
async def sink_glitches(dut):
    """Copy 0, after the first test (its autokick done): sink HPD pulses shorter than the
    qualification time leave the source HPD high; a 100 ms pulse and a lasting change
    drop it for 200 ms, QUAL_MS after the (first) change."""
    ms, qm = v(dut.p_ms), v(dut.p_qual_ms)
    start = v(dut.cyc)
    edges = []

    async def monitor():
        prev = v(dut.hpd) & 1
        while True:
            await Edge(dut.hpd)
            await ReadOnly()
            cur = v(dut.hpd) & 1
            if cur != prev:
                edges.append(((v(dut.cyc) - start) / ms, cur))
            prev = cur

    async def at(t_ms):
        await Timer(max(0, int((start + t_ms * ms) - v(dut.cyc))) * CLK_PS, unit="ps")

    cocotb.start_soon(monitor())
    assert v(dut.hpd) & 1, "source HPD must be high before the glitches"
    for t0, width_ms in ((100, None), (300, 10), (600, 98)):
        await at(t0)
        dut.sink.value = v(dut.sink) ^ 1
        await Timer(CLK_PS if width_ms is None else width_ms * ms * CLK_PS, unit="ps")
        dut.sink.value = v(dut.sink) ^ 1
    await at(1000)
    filtered = list(edges)
    dut.sink.value = v(dut.sink) ^ 1          # a 100 ms pulse at 1000 ms
    await Timer(100 * ms * CLK_PS, unit="ps")
    dut.sink.value = v(dut.sink) ^ 1
    await at(2000)
    dut.sink.value = v(dut.sink) ^ 1          # a lasting change at 2000 ms
    await at(3000)
    want = [(1000 + qm, 0), (1100 + qm + 200, 1), (2000 + qm, 0), (2000 + qm + 200, 1)]
    dut._log.info("glitch edges: %s", ", ".join(f"{t:.2f}ms:{l}" for t, l in edges))
    assert not filtered, f"pulses of 1 clock / 10 ms / 98 ms dropped the source HPD: {filtered}"
    ok = len(edges) == len(want) and all(abs(g[0] - w[0]) <= 0.1 and g[1] == w[1] for g, w in zip(edges, want))
    assert ok, f"edges {edges}, expected {want}"
