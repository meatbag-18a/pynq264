#!/usr/bin/env python3
"""Append the "desktop" clip to test/data/rc_trace_1080p.txt (replacing an earlier copy).

Content of the first board recording (build/popping, 2026-12-15, mode A 1080p30, 20 Mb/s CBR,
IDR 10): a mostly still desktop with small changes. Two IDR periods as recorded (frame sizes
in bytes, slice QP): IDR 49.863 s (183489 B at QP 23; P 803 at 25, then 7295 2783 4821 5579
3111 4613 9769 18962 at 23) and IDR 50.530 s (190190 B at 23; P 15879 at 25, 30689 at 24,
then 39976 39650 44278 40958 40784 44354 41572 at 23). Sizes at other QPs: x2^(-0.1 per QP),
the slope of that recording's IDRs (183 KB at QP 23, 25.5 KB at QP 51). 20 P rows so that
the P row index (frame number mod 20) follows the position in the IDR period (rows 0 and 10
fall on IDRs and are not used)."""
import re, sys

PATH = sys.argv[1] if len(sys.argv) > 1 else "sw/pump/test/data/rc_trace_1080p.txt"
I = [(183489, 23), (190190, 23)]
PA = [(803, 25), (7295, 23), (2783, 23), (4821, 23), (5579, 23), (3111, 23), (4613, 23),
      (9769, 23), (18962, 23)]
PB = [(15879, 25), (30689, 24), (39976, 23), (39650, 23), (44278, 23), (40958, 23),
      (40784, 23), (44354, 23), (41572, 23)]
P = [PA[0]] + PA + [PB[0]] + PB


def row(b, q0):
    return " ".join(str(max(17, round(b * 2 ** (-0.1 * (q - q0))))) for q in range(52))


lines = ["# desktop: first board recording (rc_trace_desktop.py): IDR 183-190 KB at QP 23, P 0.8-44 KB"]
lines += ["desktop I %d %s" % (k, row(*v)) for k, v in enumerate(I)]
lines += ["desktop P %d %s" % (k, row(*v)) for k, v in enumerate(P)]
old = [l for l in open(PATH).read().splitlines()
       if not re.match(r"(desktop |# desktop:)", l)]
open(PATH, "w").write("\n".join(old + lines) + "\n")
