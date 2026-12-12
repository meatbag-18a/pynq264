#!/usr/bin/env python3
"""Map the CARRY4 positions of a yosys netlist back to RTL and classify them.

    rtl/h264/eval/carry/carry_map.py build/mode_a_draft/top.json [--lines N] [--tsv out.tsv]

For each chain (CARRY4s linked CO[3] -> CI, as nextpnr's packer re-forms them) and each of its
positions:
  live      position whose O, or whose CO or a later one's, has a load outside the chain;
  dead      tail position after the last live one (yosys pads every $alu to a multiple of 4);
            its S/DI value is don't-care, but nextpnr gives it a GND feed-through LUT on S.
  S source  const | lut1 (INV/1-input LUT: one signal, possibly inverted) | lutN (N inputs,
            S its only load: absorbed by the packer) | lutN-shared (other loads: moved or
            duplicated by the fork) | ff | carry (another chain's O/CO) | other cell.
  pass-through S = everything nextpnr feeds through a LUT1: const, ff, carry, other, and a
            1-input LUT (it is moved in, but carries no logic of its own).
Kinds (per chain): cmp (only CO outputs used), add (O used); "k" suffix when every live S is a
pass-through or inverter (an operand is constant: compare with a constant, counter, +k).
Extra position: a chain whose last live CO leaves the chain gets one more position from
nextpnr (XORCY fed by a "$feed$zero" LUT), plus a whole CARRY4 if that crosses a 4-boundary.
"""
import argparse
import collections
import os
import re
import sys

sys.path.insert(0, os.path.dirname(__file__))
from ysjson import read_netnames, read_top  # noqa: E402


def rtl_loc(src):
    """First src entry outside yosys' share dir: (file, line)."""
    if not src:
        return ("?", 0)
    for s in src.split("|"):
        if "/share/yosys/" in s:
            continue
        m = re.match(r"(.*):(\d+)\.\d+-\d+\.\d+$", s)
        if m:
            return (m.group(1), int(m.group(2)))
    return ("?", 0)


def short(path):
    if path.startswith("maccmap:"):
        return path
    m = re.search(r"/rtl/(.*)$", path)
    return m.group(1) if m else os.path.basename(path)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("json")
    ap.add_argument("--lines", type=int, default=40)
    ap.add_argument("--tsv")
    a = ap.parse_args()
    top, cells = read_top(a.json, keep_src=lambda t: t == "CARRY4")
    drv, users = {}, collections.defaultdict(list)
    for cn, (t, _, _, conns) in cells.items():
        for p, (d, bits) in conns.items():
            for i, b in enumerate(bits):
                if isinstance(b, str):
                    continue
                if d == "output":
                    drv[b] = (cn, p, i)
                else:
                    users[b].append((cn, p, i))

    c4 = {cn: c for cn, c in cells.items() if c[0] == "CARRY4"}

    def pin(cn, p, i):
        bits = c4[cn][3].get(p, (None, []))[1]
        return bits[i] if i < len(bits) else "x"

    # chains: follow CO[3] -> CI
    nxt = {}
    for cn in c4:
        co3 = pin(cn, "CO", 3)
        if isinstance(co3, int):
            for (u, p, i) in users.get(co3, []):
                if u in c4 and p == "CI":
                    nxt[cn] = u
    has_prev = set(nxt.values())
    roots = [cn for cn in c4 if cn not in has_prev]

    def ext_used(net, chain_set):
        if not isinstance(net, int):
            return False
        return any(not (u in chain_set and p == "CI") for (u, p, i) in users.get(net, []))

    def lut_n(t):
        return {"INV": 1, "LUT1": 1, "LUT2": 2, "LUT3": 3, "LUT4": 4, "LUT5": 5, "LUT6": 6}.get(t)

    def s_class(net):
        if not isinstance(net, int):
            return "const"
        d = drv.get(net)
        if d is None:
            return "port"
        t = cells[d[0]][0]
        n = lut_n(t)
        if n:
            k = f"lut{n}"
            if n > 1 and len(users[net]) > 1:
                k += "-shared"
            return k
        if t.startswith("FD"):
            return "ff"
        if t == "CARRY4":
            return "carry"
        return "other:" + t

    probe_bits = set()
    PASS = {"const", "ff", "carry", "lut1", "port"}
    rows = []  # per chain
    pos_tot = collections.Counter()
    for r in roots:
        chain = [r]
        while chain[-1] in nxt:
            chain.append(nxt[chain[-1]])
        cs = set(chain)
        npos = 4 * len(chain)
        o_used = [ext_used(pin(chain[k // 4], "O", k % 4), cs) for k in range(npos)]
        co_used = [ext_used(pin(chain[k // 4], "CO", k % 4), cs) for k in range(npos)]
        live = [o or c for o, c in zip(o_used, co_used)]
        last = max((k for k in range(npos) if live[k]), default=-1)
        scls = [s_class(pin(chain[k // 4], "S", k % 4)) for k in range(npos)]
        kind = "add" if any(o_used) else ("cmp" if any(co_used) else "unused")
        livepos = last + 1
        if livepos and all(scls[k] in PASS or scls[k].startswith("other") for k in range(livepos)):
            kind += "k"
        # nextpnr's extra position for a CO that leaves the chain at its last live position
        extra = 1 if (last >= 0 and co_used[last]) else 0
        extra_c4 = 1 if extra and (last + 1) % 4 == 0 and last + 1 == npos else 0
        mid_co = sum(1 for k in range(last) if co_used[k])
        f, ln = rtl_loc(c4[r][1])
        probe = []
        for k in range(npos):
            if o_used[k]:
                ob = pin(chain[k // 4], "O", k % 4)
                probe.append(ob)
                for (u, p, i) in users.get(ob, []):
                    if cells[u][0].startswith("FD") and p == "D":
                        probe.append(cells[u][3]["Q"][1][0])
                break
        if f == "?":
            probe_bits.update(probe)
        rows.append(dict(file=f, line=ln, kind=kind, width=livepos, c4=len(chain), npos=npos,
                         dead=npos - livepos, extra=extra, extra_c4=extra_c4, mid_co=mid_co,
                         s=collections.Counter(scls[:livepos]), probe=probe))
        pos_tot["chains"] += 1
        pos_tot["carry4"] += len(chain)
        pos_tot["positions"] += npos
        pos_tot["live"] += livepos
        pos_tot["dead"] += npos - livepos
        pos_tot["extra feed-out positions"] += extra
        pos_tot["extra CARRY4 for feed-out"] += extra_c4
        pos_tot["mid-chain CO used (chain split)"] += mid_co
        for k in range(livepos, npos):
            dk = "dead S/DI " + scls[k] + "/" + s_class(pin(chain[k // 4], "DI", k % 4))
            pos_tot[dk] += 1
        for k in range(livepos):
            pos_tot["live S " + ("pass:" if scls[k] in PASS else "logic:") + scls[k]] += 1

    # chains without an RTL src (maccmap's adders for $macc): name them after a visible net
    nn = read_netnames(a.json, top, probe_bits) if probe_bits else {}
    for r in rows:
        if r["file"] == "?":
            names = [nn[b] for b in r["probe"] if b in nn]
            lab = re.sub(r"\[\d+\]$", "", names[0]) if names else "?"
            r["file"] = "maccmap:" + lab.replace("\\", "")
    print(f"top {top}: {len(c4)} CARRY4")
    for k, v in sorted(pos_tot.items()):
        print(f"  {k:40s} {v}")

    by_kind = collections.defaultdict(collections.Counter)
    for r in rows:
        dom = ("core" if "/rtl/h264/" in r["file"] or ".core." in r["file"] else
               "capture" if "/rtl/" in r["file"] else "maccmap" if r["file"].startswith("maccmap") else "other")
        k = (dom, r["kind"])
        by_kind[k]["chains"] += 1
        by_kind[k]["c4"] += r["c4"]
        by_kind[k]["pos"] += r["npos"] + r["extra"]
        by_kind[k]["live"] += r["width"]
        by_kind[k]["dead"] += r["dead"]
        by_kind[k]["extra"] += r["extra"]
        by_kind[k]["pass"] += sum(v for s, v in r["s"].items() if s in PASS)
        by_kind[k]["w<=8"] += r["width"] <= 8
    print("\nby domain and kind (pos = all positions incl. dead and feed-out; pass = live pass-through S):")
    print(f"  {'':16s} {'chains':>7s} {'CARRY4':>7s} {'pos':>7s} {'live':>7s} {'dead':>6s} {'extra':>6s} {'pass':>6s} {'w<=8':>6s}")
    for k, v in sorted(by_kind.items(), key=lambda kv: -kv[1]["pos"]):
        print(f"  {k[0] + ' ' + k[1]:16s} {v['chains']:7d} {v['c4']:7d} {v['pos']:7d} {v['live']:7d} {v['dead']:6d} {v['extra']:6d} {v['pass']:6d} {v['w<=8']:6d}")

    by_mod = collections.defaultdict(collections.Counter)
    for r in rows:
        k = short(r["file"])
        by_mod[k]["chains"] += 1
        by_mod[k]["pos"] += r["npos"] + r["extra"]
        by_mod[k]["dead"] += r["dead"]
        by_mod[k]["extra"] += r["extra"]
        by_mod[k]["pass"] += sum(v for s, v in r["s"].items() if s in PASS)
        by_mod[k][r["kind"]] += r["npos"] + r["extra"]
    print("\nby source file (positions):")
    for k, v in sorted(by_mod.items(), key=lambda kv: -kv[1]["pos"]):
        kinds = " ".join(f"{kk}={v[kk]}" for kk in ("add", "addk", "cmp", "cmpk", "unused", "unusedk") if v[kk])
        print(f"  {k:28s} chains {v['chains']:5d}  pos {v['pos']:6d}  dead {v['dead']:5d}  feed-out {v['extra']:4d}  pass-S {v['pass']:5d}   {kinds}")

    by_line = collections.defaultdict(lambda: collections.Counter())
    widths = collections.defaultdict(collections.Counter)
    for r in rows:
        k = (r["file"], r["line"], r["kind"])
        by_line[k]["chains"] += 1
        by_line[k]["pos"] += r["npos"] + r["extra"]
        by_line[k]["dead"] += r["dead"]
        by_line[k]["pass"] += sum(v for s, v in r["s"].items() if s in PASS)
        widths[k][r["width"]] += 1
    src_cache = {}

    def text(f, ln):
        if f not in src_cache:
            try:
                src_cache[f] = open(f).read().split("\n")
            except OSError:
                src_cache[f] = []
        t = src_cache[f]
        return t[ln - 1].strip()[:90] if 0 < ln <= len(t) else ""

    print(f"\ntop {a.lines} RTL lines by positions:")
    for k, v in sorted(by_line.items(), key=lambda kv: -kv[1]["pos"])[:a.lines]:
        w = ",".join(f"{wd}x{n}" if n > 1 else str(wd) for wd, n in sorted(widths[k].items()))
        print(f"  {v['pos']:5d} pos {v['chains']:4d} ch  dead {v['dead']:4d}  pass {v['pass']:4d}  {k[2]:6s} w {w:14s} {short(k[0])}:{k[1]}  | {text(k[0], k[1])}")

    hist = collections.Counter()
    for r in rows:
        hist[min(r["width"], 33)] += 1
    print("\nlive width histogram (chains):", dict(sorted(hist.items())))
    if a.tsv:
        with open(a.tsv, "w") as f:
            f.write("file\tline\tkind\twidth\tcarry4\tdead\textra\tS\n")
            for r in rows:
                f.write(f"{short(r['file'])}\t{r['line']}\t{r['kind']}\t{r['width']}\t{r['c4']}\t{r['dead']}\t{r['extra']}\t"
                        + " ".join(f"{s}={n}" for s, n in sorted(r["s"].items())) + "\n")


if __name__ == "__main__":
    main()
