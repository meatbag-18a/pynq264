#!/usr/bin/env python3
"""Per-instance area from a yosys `stat -json` of a hierarchical (non-flattened) synth_xilinx run.

    cap_area.py hier.stat.json TOP [DEPTH]

Prints one row per instance path (to DEPTH levels, default 4) with totals including its
submodules: logic LUTs (LUT1..LUT6, and LUT5/6), LUT-RAM/SRL in LUT-equivalents
(RAM32M/RAM64M = 4, RAM32X1D/RAM64X1D = 2, RAM128X1D = 4, RAM256X1S = 4, RAM128X1S = 2,
RAM64X1S/RAM32X1S/SRL16E/SRLC32E = 1), FF, CARRY4, MUXF7/8, BRAM (RAMB36 eq.), DSP48.
Instance names come from num_cells_by_type only (yosys stat does not list instance names),
so a module instantiated N times is one row "module xN" under its parent.
"""
import json
import sys

LUTRAM = {"RAM32M": 4, "RAM64M": 4, "RAM32X1D": 2, "RAM64X1D": 2, "RAM128X1D": 4, "RAM256X1S": 4,
          "RAM128X1S": 2, "RAM64X1S": 1, "RAM32X1S": 1, "SRL16E": 1, "SRLC32E": 1, "RAM32M16": 8,
          "RAM64M8": 8}
COLS = ["lut", "lut56", "lutram", "ff", "carry", "muxf", "bram", "dsp"]


def norm(n):
    return n[1:] if n.startswith("\\") else n


def short(n):
    """$paramod$<hash>\\mod or $paramod\\mod\\P=... -> mod"""
    if n.startswith("$paramod"):
        return n.split("\\")[1]
    return n


def own(cells):
    r = dict.fromkeys(COLS, 0.0)
    subs = {}
    for t, n in cells.items():
        t = norm(t)
        if t.startswith("LUT") and t[3:].isdigit():
            r["lut"] += n
            if t in ("LUT5", "LUT6"):
                r["lut56"] += n
        elif t in LUTRAM:
            r["lutram"] += LUTRAM[t] * n
        elif t.startswith("FD"):
            r["ff"] += n
        elif t == "CARRY4":
            r["carry"] += n
        elif t in ("MUXF7", "MUXF8"):
            r["muxf"] += n
        elif t == "RAMB36E1":
            r["bram"] += n
        elif t == "RAMB18E1":
            r["bram"] += 0.5 * n
        elif t == "DSP48E1":
            r["dsp"] += n
        else:
            subs[t] = n
    return r, subs


def main():
    js = json.load(open(sys.argv[1]))
    top = sys.argv[2]
    depth = int(sys.argv[3]) if len(sys.argv) > 3 else 4
    mods = {norm(k): v for k, v in js["modules"].items()}
    info = {m: own(v.get("num_cells_by_type", {})) for m, v in mods.items()}
    memo = {}

    def total(m):
        if m in memo:
            return memo[m]
        r, subs = info[m]
        t = dict(r)
        for s, n in subs.items():
            if s in info:
                st = total(s)
                for c in COLS:
                    t[c] += n * st[c]
        memo[m] = t
        return t

    rows = []

    def walk(m, path, mult, d):
        t = total(m)
        rows.append((path, mult, t, info[m][0]))
        if d >= depth:
            return
        for s, n in sorted(info[m][1].items(), key=lambda x: -total(x[0])["lut"] if x[0] in info else 0):
            if s in info:
                walk(s, path + "/" + short(s) + (f" x{n:.0f}" if n > 1 else ""), mult * n, d + 1)

    walk(top, short(top), 1, 0)
    hdr = f"{'instance path (module xN)':70s} {'LUT':>7s} {'LUT5/6':>7s} {'LUTRAM':>7s} {'FF':>7s} {'CARRY4':>7s} {'MUXF':>6s} {'BRAM36':>6s} {'DSP':>4s}   (totals x multiplicity; own = local cells)"
    print(hdr)
    for path, mult, t, o in rows:
        ind = "  " * (path.count("/"))
        name = ind + path.rsplit("/", 1)[-1]
        v = [mult * t[c] for c in COLS]
        print(f"{name[:70]:70s} {v[0]:7.0f} {v[1]:7.0f} {v[2]:7.0f} {v[3]:7.0f} {v[4]:7.0f} {v[5]:6.0f} {v[6]:6.1f} {v[7]:4.0f}"
              f"   own: LUT {mult*o['lut']:.0f} FF {mult*o['ff']:.0f}")


if __name__ == "__main__":
    main()
