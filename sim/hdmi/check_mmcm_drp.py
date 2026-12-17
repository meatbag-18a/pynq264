#!/usr/bin/env python3
"""Cross-check the RX MMCM DRP table (rtl/hdmi/gen_tables.py) against the MMCM configuration
bits nextpnr wrote into a bitstream for the same class: counters (high/low/edge/no_count/
phase/delay) of CLKOUT0, CLKOUT1, CLKFBOUT and DIVCLK, the lock table and the loop filter.

    sim/hdmi/check_mmcm_drp.py build/hdmi/hdmi_rx_top/top.fasm A [more.fasm B:LOW ...]

The FASM of a design whose RX MMCM starts in that class (hdmi_rx_board: INIT_CLASS 0 -> A;
mmcm_probe_top: A-D), optionally :BANDWIDTH (OPTIMIZED by default; the design's MMCM_BW):
the loop filter is checked against that bandwidth's table. A design with two MMCMs in the
same class (TX_BUFIO: the RX MMCM at X178Y61 and the TX MMCM at X178Y113) picks one with
@<tile substring>, e.g. A:LOW@X178Y113. Exit status non-zero on any difference.
"""
import re
import sys
from collections import defaultdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "rtl/hdmi"))
import gen_tables as g  # noqa: E402


def mmcms(fasm):
    t = defaultdict(dict)
    for ln in Path(fasm).read_text().splitlines():
        m = re.match(r"(\S+)\.MMCME2_ADV\.(\S+?)(\[[0-9:]+\])?(?: = \d+'b([01]+))?$", ln.strip())
        if m:
            t[m.group(1)][m.group(2)] = int(m.group(4), 2) if m.group(4) else 1
    return t


def check(fasm, cls):
    cls, _, tsel = cls.partition("@")
    cls, _, bw = cls.partition(":")
    bw = bw or "OPTIMIZED"
    name, rng, mult, d0, d1 = next(c for c in g.MMCM_CLASSES if c[0] == cls)
    want = {"CLKFBOUT": mult, "CLKOUT0": d0, "CLKOUT1": d1, "DIVCLK": 1}
    for tile, f in mmcms(fasm).items():
        if tsel and tsel not in tile:
            continue
        hl = f.get("CLKFBOUT_CLKOUT1_HIGH_TIME", 0) + f.get("CLKFBOUT_CLKOUT1_LOW_TIME", 0)
        if hl != mult or f.get("LKTABLE") != g.MMCM_LK[mult]:
            continue
        bad = []
        for out, div in want.items():
            h, l, e, n = g.mmcm_counter(div)
            if out == "DIVCLK":
                got = (f.get("DIVCLK_DIVCLK_HIGH_TIME", 0), f.get("DIVCLK_DIVCLK_LOW_TIME", 0),
                       f.get("DIVCLK_DIVCLK_EDGE", 0), f.get("DIVCLK_DIVCLK_NO_COUNT", 0), 0, 0)
            else:
                got = (f.get(f"{out}_CLKOUT1_HIGH_TIME", 0), f.get(f"{out}_CLKOUT1_LOW_TIME", 0),
                       f.get(f"{out}_CLKOUT2_EDGE", 0), f.get(f"{out}_CLKOUT2_NO_COUNT", 0),
                       f.get(f"{out}_CLKOUT1_PHASE_MUX", 0), f.get(f"{out}_CLKOUT2_DELAY_TIME", 0))
            exp = (h, l, e, n, 0, 0)
            if n:  # bypassed: high/low are don't-care
                got, exp = got[2:], exp[2:]
            if got != exp:
                bad.append(f"{out}: bitstream {got} table {exp}")
        if f.get("TABLE") != g.MMCM_FILT_BW[bw][mult]:
            bad.append(f"TABLE {f.get('TABLE'):010b} vs {g.MMCM_FILT_BW[bw][mult]:010b}")
        print(f"{fasm}: class {cls} {bw} MMCM {tile}: " + ("matches" if not bad else "; ".join(bad)))
        return not bad
    print(f"{fasm}: no MMCM with CLKFBOUT_MULT {mult} found")
    return False


if __name__ == "__main__":
    a = sys.argv[1:]
    ok = all([check(a[i], a[i + 1]) for i in range(0, len(a), 2)])
    sys.exit(0 if ok else 1)
