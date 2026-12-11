#!/usr/bin/env python3
"""Print signal transitions from a VCD in a time window (used to find HH-2).

    vcdq.py FILE.vcd T0 T1 SIG [SIG...]

T0/T1 are in the VCD's time unit (GHDL --vcd writes fs: 70255 ns = 70255000000).
SIG is a signal name, or scope.name for a signal inside an instance
(e.g. intra8x8cc.state, dctransform.enablei); the first match wins. Vectors
print as binary. One line per time where any listed signal changes.

Get a VCD from the GHDL bench, stopping just after the event of interest:
    ghdl --elab-run ... h264enc_tb ... --stop-time=70400ns --vcd=x.vcd
"""
import sys


def main():
    f, t0, t1 = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
    want = sys.argv[4:]
    ids, scope = {}, []
    lines = open(f)
    for l in lines:
        if l.startswith("$scope"):
            scope.append(l.split()[2])
        elif l.startswith("$upscope"):
            scope.pop()
        elif l.startswith("$var"):
            p = l.split()
            name = p[4].split("[")[0]
            full = ".".join(scope[1:] + [name])
            for w in want:
                if (w == full or w == name) and w not in ids.values():
                    ids.setdefault(p[3], w)
        elif l.startswith("$enddefinitions"):
            break
    val = {w: "?" for w in want}
    t, rows = 0, []

    def dump():
        if t0 <= t <= t1:
            rows.append((t, dict(val)))

    for l in lines:
        l = l.strip()
        if not l:
            continue
        if l[0] == "#":
            dump()
            t = int(l[1:])
        elif l[0] in "01xzUXZ-" and l[1:] in ids:
            val[ids[l[1:]]] = l[0]
        elif l[0] == "b":
            v, i = l[1:].split()
            if i in ids:
                val[ids[i]] = v
    dump()
    print("time", *want)
    prev = None
    for t, v in rows:
        s = [v[w] for w in want]
        if s != prev:
            print(t, *s)
            prev = s


if __name__ == "__main__":
    main()
