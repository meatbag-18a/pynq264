#!/usr/bin/env python3
"""Cross-check the TX clean-up PLL's DRP table (rtl/hdmi/gen_tx_pll.py) against the PLLE2_ADV
configuration bits nextpnr wrote for the same class: counters (high/low/edge/no_count/phase/delay)
of CLKOUT0, CLKOUT1, CLKFBOUT and DIVCLK, the lock table and the loop filter (BANDWIDTH LOW).
Also prints the PLL's site (PLLE2_ADV_X1Y2 = CMT_TOP_L_UPPER_T_X178Y148 is bank 35's CMT).

    sim/hdmi/check_tx_pll_drp.py build/hdmi/<top>/top.fasm P1 [more.fasm P0 ...]

The FASM of a design whose TX PLL starts in that class (hdmi_tx_clk INIT_CLASS, default P1).
Exit status non-zero on any difference.
"""
import re
import sys
from collections import defaultdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "rtl/hdmi"))
import gen_tables as g  # noqa: E402
import gen_tx_pll as gp  # noqa: E402


def plls(fasm):
    t = defaultdict(dict)
    for ln in Path(fasm).read_text().splitlines():
        m = re.match(r"(\S+)\.PLLE2_ADV\.(\S+?)(\[[0-9:]+\])?(?: = \d+'b([01]+))?$", ln.strip())
        if m:
            t[m.group(1)][m.group(2)] = int(m.group(4), 2) if m.group(4) else 1
    return t


def check(fasm, cls):
    name, rng, mult, d0, d1 = next(c for c in gp.PLL_CLASSES if c[0] == cls)
    want = {"CLKFBOUT": mult, "CLKOUT0": d0, "CLKOUT1": d1, "DIVCLK": 1}
    found = plls(fasm)
    for tile, f in found.items():
        hl = f.get("CLKFBOUT_CLKOUT1_HIGH_TIME", 0) + f.get("CLKFBOUT_CLKOUT1_LOW_TIME", 0)
        if hl != mult:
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
            if n:
                got, exp = got[2:], exp[2:]
            if got != exp:
                bad.append(f"{out}: bitstream {got} table {exp}")
        if f.get("LKTABLE") != gp.PLL_LK[mult]:
            bad.append(f"LKTABLE {f.get('LKTABLE', 0):010x} vs {gp.PLL_LK[mult]:010x}")
        if f.get("TABLE") != gp.PLL_FILT_LOW[mult]:
            bad.append(f"TABLE {f.get('TABLE', 0):010b} vs {gp.PLL_FILT_LOW[mult]:010b}")
        print(f"{fasm}: class {cls} PLL {tile}: " + ("matches" if not bad else "; ".join(bad)))
        return not bad
    print(f"{fasm}: no PLL with CLKFBOUT_MULT {mult} found (PLLs: {list(found)})")
    return False


if __name__ == "__main__":
    a = sys.argv[1:]
    ok = all([check(a[i], a[i + 1]) for i in range(0, len(a), 2)])
    sys.exit(0 if ok else 1)
