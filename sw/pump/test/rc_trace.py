#!/usr/bin/env python3
"""Bit-count trace of the mode A encoder core for the rate-control simulation
(pumphost rcsim, Phase 7), from the Phase 6b evaluation runs of the Verilator core model
at 1080p (build/h264/eval6b/{results,static,thru}.jsonl: sim/h264/eval_6b.py, frame
sizes of the real RTL at fixed QPs).

  rc_trace.py [EVAL_DIR] > sw/pump/test/data/rc_trace_1080p.txt

Per clip the runs give, at 1080p:
  - IDR-10 runs at QP 20/26/32/38 (crowd_run, old_town, minecraft): frame 0 IDR, 1-9 P;
  - all-intra runs (IDR 1) at the same QPs: 3 IDR frames;
  - throughput runs at QP 4 (crowd_run only), 12 and 20: frame 0 IDR, frame 1 P;
  - graphics and static: IDR-10 at QP 26 only (graphics also 12/20 in the throughput runs).
A clip's frame f at QP q is bytes_f(26) * r_t(q), with r_t (t = IDR or P) the clip's
size-vs-QP curve: log-linear through the measured points (the mean over frames at each
QP), extrapolated with the end slopes; static's P frames (all skip) use x1.41 per 6 QP
and its IDR the graphics curve (the same still image). The P size ignores the reference's
QP (the runs code every frame at one QP), a known simplification.

Output: '# comment' lines, then per line: clip type index bytes(QP 0) ... bytes(QP 51),
type I (IDR frames, from the all-intra runs where they exist) or P (frames 1-9)."""
import json
import math
import os
import sys

CLIPS = ["crowd_run", "old_town", "minecraft", "graphics", "static"]


def load(d):
    runs = []
    for f in ("results.jsonl", "static.jsonl", "thru.jsonl"):
        p = os.path.join(d, f)
        if os.path.exists(p):
            runs += [json.loads(x) for x in open(p) if x.strip()]
    return [r for r in runs if r.get("enc") == "core" and r.get("per_frame")]


def curve(points):
    """{qp: bytes} -> function qp -> ratio to qp 26 (log-linear, end slopes extrapolated)"""
    qs = sorted(points)
    lg = {q: math.log2(points[q]) for q in qs}
    ref26 = None

    def at(q):
        if len(qs) == 1:
            return lg[qs[0]] - (q - qs[0]) / 6.0          # x2 per 6 QP if only one point
        if q <= qs[0]:
            a, b = qs[0], qs[1]
        elif q >= qs[-1]:
            a, b = qs[-2], qs[-1]
        else:
            a = max(x for x in qs if x <= q)
            b = min(x for x in qs if x > q)
        return lg[a] + (lg[b] - lg[a]) * (q - a) / (b - a)
    ref26 = at(26)
    return lambda q: 2 ** (at(q) - ref26)


def main():
    d = sys.argv[1] if len(sys.argv) > 1 else "build/h264/eval6b"
    runs = load(d)
    out = ["# rc_trace.py from %s: clip type index bytes at QP 0..51 (1080p, Verilator core)" % d]
    curves = {}
    base = {}
    for clip in CLIPS:
        cr = [r for r in runs if r["clip"] == clip]
        ip, pp = {}, {}
        for r in cr:
            pf = r["per_frame"]
            if r["idr"] == 1:
                ip.setdefault(r["qp"], []).extend(x["bytes"] for x in pf)
            else:
                ip.setdefault(r["qp"], []).append(pf[0]["bytes"])
                pp.setdefault(r["qp"], []).extend(x["bytes"] for x in pf[1:])
        mean = lambda v: sum(v) / len(v)
        ic = {q: mean(v) for q, v in ip.items()}
        pc = {q: mean(v) for q, v in pp.items()}
        if clip == "static":
            ci, cp = curves["graphics"][0], (lambda q: 2 ** (-(q - 26) / 12.0))
        else:
            ci, cp = curve(ic), curve(pc)
        curves[clip] = (ci, cp)
        # frame sizes at QP 26: IDR frames from the all-intra run (else frame 0), P frames 1-9
        i26 = [r for r in cr if r["qp"] == 26 and r["idr"] == 1]
        p26 = [r for r in cr if r["qp"] == 26 and r["idr"] != 1 and len(r["per_frame"]) >= 10]
        ib = [x["bytes"] for x in i26[0]["per_frame"]] if i26 else [p26[0]["per_frame"][0]["bytes"]]
        pb = [x["bytes"] for x in p26[0]["per_frame"][1:]]
        base[clip] = (ib, pb)
        out.append("# %s: IDR points %s, P points %s" % (
            clip, {q: round(v) for q, v in sorted(ic.items())},
            {q: round(v) for q, v in sorted(pc.items())}))
    for clip in CLIPS:
        ci, cp = curves[clip]
        ib, pb = base[clip]
        for t, sizes, c in (("I", ib, ci), ("P", pb, cp)):
            for i, b26 in enumerate(sizes):
                out.append("%s %s %d %s" % (clip, t, i, " ".join(
                    str(max(16, round(b26 * c(q)))) for q in range(52))))
    print("\n".join(out))


if __name__ == "__main__":
    main()
