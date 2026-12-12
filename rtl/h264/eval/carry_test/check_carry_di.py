#!/usr/bin/env python3
"""Check that nextpnr kept every carry's DI and S on the right logical net.

    check_carry_di.py PRE.json POST.json [--verbose]

PRE.json is the yosys netlist (synth_xilinx ... write_json). POST.json is what
nextpnr-himbaechel writes with --write: after --pack-only, or after routing.

nextpnr splits each CARRY4 into MUXCY/XORCY and packs the chains again
(pack_carry.cc). A packed CARRY4 is named after the MUXCY in its position 0,
"<yosys CARRY4>$split$muxcy<k>$PACKED_CARRY4$", so position z of it is
position k + z of the yosys chain (following CO[3] -> CI into the next
CARRY4). For each position this script compares:
  - DI: the net on the packed CARRY4's DI pin, seen through a packer
    feed-through LUT (a LUT1 buffer named "<net>$LUT$<cell>$<port>") if there
    is one, must be the net yosys connected to DI. Constants compare as
    $PACKER_GND_NET = 0 and $PACKER_VCC_NET = 1.
  - S: the same, also seeing through "$S_DUP" copies of a shared S LUT (the
    copy computes the source LUT's function, so the source's output net
    stands for it).
A dead position (O and CO, and every later position's, unread in PRE.json) may have S and DI
unconnected: -o carry-trim=on drops it.
A feed-out position (a carry-out with loads outside the chain) ends the walk:
the rest of that yosys chain is a packed CARRY4 of its own.
With placement in POST.json (NEXTPNR_BEL), it also reports where each DI comes
from: the 5LUT of the same position (through the [A-D]CY0 mux's O5 leg) or
the bypass pin, and checks that every S comes from the 6LUT of its own
position (the only S source on silicon). With routing (the ROUTING attribute
of each net), it checks which [A-D]CY0 leg the router used: AX-DX for a
bypassed DI, O5 for a DI from the own 5LUT.
Exits 1 on any mismatch.
"""
import collections
import json
import re
import sys

CONST = {"$PACKER_GND_NET": "0", "$PACKER_VCC_NET": "1"}


def top_module(d):
    mods = d["modules"]
    for n, m in mods.items():
        if m.get("attributes", {}).get("top"):
            return m
    return mods[next(iter(mods))]


def bit_aliases(mod):
    """yosys netlist: bit -> set of the net names nextpnr may give it"""
    names = collections.defaultdict(set)
    for name, nn in mod["netnames"].items():
        bits = nn["bits"]
        off = int(nn.get("offset", 0))
        upto = int(nn.get("upto", 0))
        for i, b in enumerate(bits):
            if len(bits) == 1:
                names[b].add(name)
            idx = off + (len(bits) - 1 - i if upto else i)
            names[b].add(f"{name}[{idx}]")
    return names


def split_bel(name):
    """(site, bel) of a NEXTPNR_BEL: "X163Y5/SLICE_X0Y0.B6LUT" after placement,
    "SLICE_X104Y142/B6LUT" in a routed netlist"""
    if name is None:
        return (None, None)
    m = re.match(r"(.*)[./]([A-Za-z0-9_]+)$", name)
    return (m.group(1), m.group(2)) if m else (name, None)


def main(argv):
    verbose = "--verbose" in argv
    args = [a for a in argv if not a.startswith("--")]
    pre, post = (top_module(json.load(open(p))) for p in args[:2])

    # ---- yosys side: CARRY4 chains
    alias = bit_aliases(pre)
    pre_c4 = {n: c for n, c in pre["cells"].items() if c["type"] == "CARRY4"}
    by_ci = {}
    for n, c in pre_c4.items():
        ci = c["connections"].get("CI", [])
        if ci and not isinstance(ci[0], str):
            by_ci[ci[0]] = n

    def pre_next(cell, k):
        if k < 3:
            return cell, k + 1
        co3 = pre_c4[cell]["connections"]["CO"][3]
        if isinstance(co3, str) or co3 not in by_ci:
            return None
        return by_ci[co3], 0

    def pre_net(cell, port, k):
        return pre_c4[cell]["connections"][port][k]

    # bits something reads in the yosys netlist (cell inputs, module outputs); a CARRY4 CI is
    # left out, so a carry position whose O and CO nothing else reads, nor any later position's,
    # is dead: -o carry-trim=on leaves its S and DI unconnected
    read_bits = set()
    for n, c in pre["cells"].items():
        for p, bits in c["connections"].items():
            if c["port_directions"].get(p) != "output" and not (c["type"] == "CARRY4" and p == "CI"):
                read_bits.update(b for b in bits if not isinstance(b, str))
    for pn, pd in pre.get("ports", {}).items():
        if pd["direction"] != "input":
            read_bits.update(b for b in pd["bits"] if not isinstance(b, str))

    def pre_dead(cell, k):
        pos = (cell, k)
        while pos is not None:
            c, j = pos
            if any(not isinstance(b, str) and b in read_bits
                   for b in (pre_net(c, "O", j), pre_net(c, "CO", j))):
                return False
            pos = pre_next(c, j)
        return True

    def pre_names(bit):
        if isinstance(bit, str):
            return {bit}
        return alias.get(bit, set()) | {f"$bit{bit}"}

    # ---- nextpnr side
    pcells = post["cells"]
    pname = {}
    for name, nn in post["netnames"].items():
        for b in nn["bits"]:
            if not isinstance(b, str):
                pname.setdefault(b, name)
    routing = {}
    for name, nn in post["netnames"].items():
        r = nn.get("attributes", {}).get("ROUTING", "")
        if r.strip():
            routing[name] = r
    pdrv = {}
    for cn, c in pcells.items():
        for p, bits in c["connections"].items():
            if c["port_directions"].get(p) == "output":
                for b in bits:
                    if not isinstance(b, str):
                        pdrv[b] = (cn, p)

    def bel(cn):
        return pcells[cn].get("attributes", {}).get("NEXTPNR_BEL")

    def lut_inputs(cn):
        """the LUT's logical inputs: after placement only the pins with an X_ORIG_PORT_ attribute
        (A6 of a shared LUT is tied to VCC without one)"""
        c = pcells[cn]
        attrs = c.get("attributes", {})
        placed = any(k.startswith("X_ORIG_PORT_") for k in attrs)
        return [b for p, bits in c["connections"].items() if c["port_directions"][p] == "input"
                and (not placed or f"X_ORIG_PORT_{p}" in attrs) for b in bits if not isinstance(b, str)]

    def is_buffer(cn):
        init = str(pcells[cn]["parameters"].get("INIT", ""))
        # LUT1 INIT 2'b10 (the cell keeps its logical INIT)
        return init.lstrip("0") == "10" and len(set(lut_inputs(cn))) == 1

    def logical(bit, problems, where):
        """the logical net (name) a packed pin sees, through packer feed-throughs"""
        if isinstance(bit, str):
            return bit
        name = pname.get(bit, f"$bit{bit}")
        if name in CONST:
            return CONST[name]
        d = pdrv.get(bit)
        if d is None:
            return name
        cn = d[0]
        if "$LUT$" in cn and pcells[cn]["type"] == "SLICE_LUTX":
            if not is_buffer(cn):
                problems.append(f"{where}: feed-through {cn} is not a buffer "
                                f"(INIT {pcells[cn]['parameters'].get('INIT')})")
            ins = set(lut_inputs(cn))
            if len(ins) == 1:
                return logical(ins.pop(), problems, where)
        m = re.match(r"(.*)\$S_DUP\d+$", cn)
        if m and m.group(1) in pcells:
            src = pcells[m.group(1)]
            if src["parameters"].get("INIT") != pcells[cn]["parameters"].get("INIT"):
                problems.append(f"{where}: {cn} INIT differs from its source")
            outs = [b for p, bits in src["connections"].items() if src["port_directions"][p] == "output"
                    for b in bits if not isinstance(b, str)]
            if len(outs) == 1:
                return logical(outs[0], problems, where)
        return name

    problems = []
    stats = collections.Counter()
    pat = re.compile(r"(.*)\$split\$muxcy(\d)\$PACKED_CARRY4\$$")
    for cn, c in sorted(pcells.items()):
        if c["type"] != "CARRY4":
            continue
        m = pat.match(cn)
        if not m or m.group(1) not in pre_c4:
            stats["CARRY4 not traced to yosys (dummy root)"] += 1
            continue
        pos = (m.group(1), int(m.group(2)))
        cbel = bel(cn)
        site = split_bel(cbel)[0] if cbel else None
        for z in range(4):
            if pos is None:
                break
            yc, k = pos
            where = f"{cn} z{z} (yosys {yc} [{k}])"
            # A carry-out with loads outside the chain ends the packed chain with a feed-out
            # position (pack_carries: a "$feed$zero" LUT on S and a dummy MUXCY); the yosys chain
            # goes on in a packed CARRY4 of its own, named after the next MUXCY.
            s_bits = c["connections"].get(f"S{z}", [])
            s_drv = pdrv.get(s_bits[0]) if s_bits else None
            if s_drv and "$feed$zero" in s_drv[0]:
                stats["feed-out positions (end of a packed chain)"] += 1
                break
            for port in ("DI", "S"):
                pbits = c["connections"].get(f"{port}{z}", [])
                ybit = pre_net(yc, port, k)
                if not pbits:
                    # an unconnected DI is fine only if yosys had a constant there, or the
                    # position is dead (carry-trim)
                    if pre_dead(yc, k):
                        stats[f"{port} unconnected on a dead position (carry-trim)"] += 1
                    elif not (isinstance(ybit, str) and ybit in "01x"):
                        problems.append(f"{where}: {port} unconnected, yosys had {sorted(pre_names(ybit))[:1]}")
                    continue
                got = logical(pbits[0], problems, where)
                want = pre_names(ybit)
                stats[f"{port} checked"] += 1
                if got not in want:
                    problems.append(f"{where}: {port} is {got}, yosys has {sorted(want)[:3]}")
                    continue
                if site is None:
                    continue
                d = pdrv.get(pbits[0])
                dbel = bel(d[0]) if d else None
                letter = "ABCD"[z]
                if port == "S":
                    if split_bel(dbel) != (site, f"{letter}6LUT"):
                        problems.append(f"{where}: S driven from {dbel}, not {letter}6LUT of {site}")
                    continue
                own5 = split_bel(dbel) == (site, f"{letter}5LUT")
                kind = "DI from own 5LUT" if own5 else "DI on bypass"
                if got in ("0", "1"):
                    kind += f" (const {got})"
                stats[kind] += 1
                net = pname.get(pbits[0])
                r = routing.get(net)
                if r is None:
                    continue
                # ROUTING: "wire;pip;strength;" triples. The wire into this position's DI is
                # SITEWIRE/<site>/[A-D]CY0_OUT, bound by the pip <tile>/<s>.ACY0_OUT/<s>.<source>,
                # source A5LUT_O5 or AX.
                parts = r.split(";")
                leg = None
                for i in range(0, len(parts) - 2, 3):
                    if parts[i] == f"SITEWIRE/{site}/{letter}CY0_OUT":
                        leg = parts[i + 1]
                if leg is None:
                    problems.append(f"{where}: no {letter}CY0 pip in the routing of {net}")
                    continue
                used_ax = leg.rsplit("/", 1)[-1].endswith(f".{letter}X")
                if verbose:
                    print(f"{where}: {kind}, pip {leg}")
                if own5 == used_ax:
                    problems.append(f"{where}: {kind} but routed through {leg}")
                stats[f"routed {'AX-DX' if used_ax else 'O5'}"] += 1
            pos = pre_next(*pos)

    for k, v in sorted(stats.items()):
        print(f"{k}: {v}")
    for p in problems[:50]:
        print("MISMATCH", p)
    if problems:
        print(f"{len(problems)} problem(s)")
        return 1
    print("OK: every CARRY4 DI and S is on its yosys net")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
