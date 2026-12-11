#!/usr/bin/env python3
"""Per-stage cycle profile of the old hardh264 intra core (Phase 6b, A1).

Reads a GHDL VCD of sim/hardh264/h264enc_tb.vhd (one frame) and prints where
the CLK2 cycles per macroblock go:

  * the luma predictor (h264intra4x4) FSM, which paces the whole core: every
    CLK2 of the frame is put in one class (working, waiting for its own
    feedback = the I4x4 loop, waiting for the chroma hand-off, stalled on
    READYO because coretransform or xbuffer (CAVLC) is full, waiting for
    input, row-end drain, frame-end drain);
  * the chroma predictor (h264intra8x8cc) FSM, the same way;
  * the shared transform loop (coretransform, quantise, dequantise,
    invtransform, recon, chroma DC) as busy cycles per MB;
  * the bitstream side (xbuffer, cavlc, header, tobytes) as busy and
    back-pressure cycles per MB, and bits/MB;
  * the I4x4 feedback loop of 4x4 luma blocks: per-block timing from the
    predictor's first output row through the transform loop to the last
    reconstructed row, and on to the next block's first output row.

A waiting cycle with several causes at once (e.g. feedback pending and
xbuffer full) goes to the cause that clears last; in a wait episode the
causes own the stretches between their clearing times. So a class is the
cycles that would be saved by removing that cause alone.

Get the VCD with --run (GHDL, only the signals needed, written next to
--vcd), or analyse an existing one:

    sim/hardh264/stage_profile.py --run IN.yuv --size 960x32 --qp 20 --vcd x.vcd
    sim/hardh264/stage_profile.py --vcd x.vcd --size 960x32

IN.yuv is one raw yuv420p frame, both sizes multiples of 16. The GHDL bench
runs at ~4k CLK2/s of CPU, ~900 CLK2/MB: keep frames small (a 960x32 frame,
120 MBs, is ~30 s of CPU). Use a wide frame: the row-end drain is per row,
so narrow frames overstate it; the table also projects it to 1080p (120
MBs/row). The first MB row has no top neighbours (DC/H only): use >= 2 rows.
"""
import argparse
import json
import subprocess
import sys
from collections import Counter
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
GHDLWORK = ROOT / "build/h264/ghdl"

T0_FS = 5_000_000          # first CLK2 rising edge (bench: 5 ns low, 5 ns high)
TCLK2_FS = 10_000_000      # CLK2 period

TB = "/h264enc_tb/"
SIGNALS = """
top_newline top_newslice intra4x4_strobei intra4x4_strobeo intra4x4_readyo
intra4x4_chready intra4x4_xxinc coretransform_ready coretransform_valid
xbuffer_readyi xbuffer_done recon_fbstrobe recon_fbcstrobe intra8x8cc_strobei
intra8x8cc_strobeo intra8x8cc_dcstrobeo dctransform_valid dctransform_readyo
quantise_valid dequantise_valid invtransform_valid invdctransform_valid
cavlc_enable cavlc_ready cavlc_valid cavlc_vl header_valid header_vl
tobytes_ready tobytes_valid tobytes_strobe tobytes_done align_valid
intra4x4/state intra4x4/statei intra4x4/submb intra4x4/fbpending
intra4x4/chreadyi intra4x4/chreadyii
intra8x8cc/state intra8x8cc/istate intra8x8cc/crcb intra8x8cc/fbpending
coretransform/ixx coretransform/iyn
cavlc/state cavlc/eenable cavlc/hvalid tobytes/ptr
xbuffer/imb xbuffer/omb xbuffer/ochf xbuffer/osubmb
""".split()


def run_ghdl(yuv, w, h, qp, vcd, workdir):
    opt = vcd.with_suffix(".opt")
    opt.write_text("$ version 1.1\n" + "".join(TB + s + "\n" for s in SIGNALS))
    cmd = ["ghdl", "--elab-run", "--std=08", "-frelaxed", "-fsynopsys", f"--workdir={workdir}",
           "h264enc_tb", f"-gIMGWIDTH={w}", f"-gIMGHEIGHT={h}", "-gNFRAMES=1", f"-gINITQP={qp}",
           "-gFEEDDELAY=0", f"-gINFILE={Path(yuv).resolve()}", f"-gOUTFILE={vcd.with_suffix('.264')}",
           f"-gRECFILE={vcd.with_suffix('.rec.yuv')}", "--ieee-asserts=disable",
           f"--vcd={vcd}", f"--read-wave-opt={opt}"]
    r = subprocess.run(cmd, capture_output=True, text=True, cwd=vcd.parent)
    log = r.stdout + r.stderr
    vcd.with_suffix(".log").write_text(log)
    if r.returncode != 0 or "FRAME" not in log:
        sys.exit("GHDL run failed:\n" + log[-2000:])
    return log


def read_vcd(path):
    """{scope/name: (times[], values[])} with values as ints (X/U -> 0)."""
    ids, scope, names = {}, [], {}
    f = open(path)
    for line in f:
        if line.startswith("$scope"):
            scope.append(line.split()[2])
        elif line.startswith("$upscope"):
            scope.pop()
        elif line.startswith("$var"):
            p = line.split()
            full = "/".join(scope[1:] + [p[4].split("[")[0]])
            ids.setdefault(p[3], []).append(full)
        elif line.startswith("$enddefinitions"):
            break
    ch = {i: ([], []) for i in ids}
    t = 0
    for line in f:
        c = line[0]
        if c == "#":
            t = int(line[1:])
        elif c == "b":
            v, i = line[1:].split()
            if i in ch:
                try:
                    x = int(v, 2)
                except ValueError:
                    x = 0
                ch[i][0].append(t)
                ch[i][1].append(x)
        elif c in "01UXZWLH-uxzwlh":
            i = line[1:].strip()
            if i in ch:
                ch[i][0].append(t)
                ch[i][1].append(1 if c in "1H" else 0)
        # $dumpvars etc.: ignored
    for i, nl in ids.items():
        for n in nl:
            names[n] = ch[i]
    return names, t


def sample(sig, ncyc):
    """Value during each CLK2 cycle k (just after rising edge k)."""
    times, vals = sig
    edges = T0_FS + TCLK2_FS * np.arange(ncyc, dtype=np.int64)
    if not times:
        return np.zeros(ncyc, dtype=np.int64)
    idx = np.searchsorted(np.asarray(times, dtype=np.int64), edges, side="right") - 1
    v = np.asarray(vals, dtype=np.int64)
    return np.where(idx >= 0, v[np.maximum(idx, 0)], 0)


def bursts(x):
    """[(start, end_inclusive)] of runs of x != 0."""
    x = np.asarray(x != 0, dtype=np.int8)
    d = np.diff(np.concatenate([[0], x, [0]]))
    return list(zip(np.flatnonzero(d == 1), np.flatnonzero(d == -1) - 1))


def chunks(x, n):
    """Group the cycles where x != 0 into consecutive groups of n: [(first, last)]."""
    c = np.flatnonzero(x)
    m = len(c) // n
    return [(int(c[i * n]), int(c[i * n + n - 1])) for i in range(m)]


def attribute(wait, causes, fallback):
    """Class per waiting cycle. In each wait episode, a cycle goes to the cause
    that is true then and stays true latest in the episode (ties: first in
    `causes`); cycles with no cause true go to `fallback`. A cause's share is
    thus roughly what removing it alone would save."""
    out = np.full(len(wait), "", dtype=object)
    names = list(causes)
    for a, b in bursts(wait):
        last = []
        for c in names:
            idx = np.flatnonzero(causes[c][a:b + 1])
            last.append(idx[-1] if len(idx) else -1)
        prio = sorted(range(len(names)), key=lambda i: (-last[i], i))
        for t in range(a, b + 1):
            out[t] = fallback
            for i in prio:
                if causes[names[i]][t]:
                    out[t] = names[i]
                    break
    return out


def analyse(vcd, w, h, ghdl_log=None):
    names, tend = read_vcd(vcd)
    ncyc = int((tend - T0_FS) // TCLK2_FS) + 1
    S = {}
    for s in SIGNALS:
        if s not in names:
            sys.exit(f"signal {s} not in {vcd}")
        S[s] = sample(names[s], ncyc)
    mbw, mbh = w // 16, h // 16
    nmb = mbw * mbh

    # frame window: first luma input row .. tobytes DONE (as the bench's clk2=)
    f0 = int(np.flatnonzero(S["intra4x4_strobei"])[0])
    done = np.flatnonzero(S["tobytes_done"])
    f1 = int(done[done > f0][0]) if len(done[done > f0]) else ncyc - 1
    win = slice(f0, f1)
    total = f1 - f0
    xxinc = np.flatnonzero(S["intra4x4_xxinc"])
    xxinc = xxinc[(xxinc >= f0) & (xxinc < f1)]
    if len(xxinc) != nmb:
        print(f"warning: {len(xxinc)} MB ends seen, expected {nmb}", file=sys.stderr)
    last_mb = int(xxinc[-1]) if len(xxinc) else f1

    # ---- luma predictor FSM ------------------------------------------------
    st = S["intra4x4/state"]
    submb = S["intra4x4/submb"]
    yy = ((submb >> 3) & 1) * 2 + ((submb >> 1) & 1)
    statei = S["intra4x4/statei"]
    fbw = (S["recon_fbstrobe"] | S["intra4x4/fbpending"]).astype(bool)
    chw = (S["intra4x4/chreadyi"] | S["intra4x4/chreadyii"]).astype(bool)
    rdy = S["intra4x4_readyo"].astype(bool)
    xbf = ~S["xbuffer_readyi"].astype(bool)
    ctb = ~S["coretransform_ready"].astype(bool)
    # which source the block currently in coretransform came from (chroma / luma)
    ct_src = np.zeros(ncyc, dtype=bool)
    cur = False
    for k in range(ncyc):
        if S["intra8x8cc_strobeo"][k]:
            cur = True
        elif S["intra4x4_strobeo"][k]:
            cur = False
        ct_src[k] = cur
    wait_in = ((st == 0) & (statei == 0)) | ((st == 3) & ((statei >> 4) == yy))
    w11 = (st == 11) & (~rdy | fbw)
    w19 = (st == 19) & (fbw | chw)
    cls = np.full(ncyc, "", dtype=object)
    cls[(st >= 3) & (st <= 11)] = "predict: SAD + mode decision (states 3-11)"
    cls[(st >= 12) & (st <= 15)] = "predict: residual out (states 12-15)"
    cls[(st >= 16) & (st <= 19)] = "predict: block tail (states 16-19)"
    cls[(st <= 2) | (st == 20)] = "predict: MB/top load (states 0-2, 20)"
    causes = {"wait: own feedback (I4x4 loop)": fbw,
              "wait: xbuffer full (CAVLC back-pressure)": ~rdy & xbf,
              "wait: coretransform busy with chroma": ~rdy & ctb & ct_src,
              "wait: coretransform busy with luma": ~rdy & ctb & ~ct_src}
    wc = attribute(w11, causes, "wait: READYO other")
    cls[w11] = wc[w11]
    causes19 = {"wait: own feedback (I4x4 loop)": fbw, "wait: chroma hand-off (CHREADY)": chw}
    wc = attribute(w19, causes19, "wait: other")
    cls[w19] = wc[w19]
    # input waits: row-end (pipeline drained before NEWLINE), frame end, other
    k = np.arange(ncyc)
    mbs_done = np.searchsorted(xxinc, k, side="right")  # MBs finished before cycle k
    row_end = wait_in & (mbs_done > 0) & (mbs_done % mbw == 0) & (mbs_done < nmb)
    cls[wait_in] = "wait: input (feeder)"
    cls[row_end] = "row-end drain (NEWLINE after XBUFFER_DONE)"
    cls[k > last_mb] = "frame-end drain (after last MB)"
    lu = Counter(cls[win])
    row_end_cyc = int(np.sum(row_end[win]))

    # ---- chroma predictor FSM ---------------------------------------------
    cs = S["intra8x8cc/state"]
    cfbw = (S["recon_fbcstrobe"] | S["intra8x8cc/fbpending"]).astype(bool)
    ccls = np.full(ncyc, "active", dtype=object)
    ccls[(cs == 0) & (((S["intra8x8cc/istate"] >> 4) & 1) == S["intra8x8cc/crcb"])] = "wait input / idle"
    ccls[(cs == 8) & ~S["intra4x4_chready"].astype(bool)] = "wait CHREADY (luma lets chroma in)"
    ccls[(cs == 14) & cfbw] = "wait own feedback"
    ccls[(cs >= 4) & (cs <= 7)] = "DC sums (states 4-7)"
    ch = Counter(ccls[win])

    # ---- transform loop / bitstream units ---------------------------------
    def cnt(x):
        return int(np.count_nonzero(np.asarray(x)[win]))
    ct_busy = (S["coretransform/ixx"] != 0) | (S["coretransform/iyn"] != 0) | S["coretransform_valid"].astype(bool)
    clkedge = (np.arange(ncyc) % 2 == 0)   # CLK rises on even CLK2 edges
    clkwin = clkedge.copy()
    clkwin[:f0] = False
    clkwin[f1:] = False
    bits_cavlc = int(np.sum((S["cavlc_valid"] * S["cavlc_vl"])[clkwin]))
    bits_hdr = int(np.sum((S["header_valid"] * S["header_vl"])[clkwin]))
    units = [
        ("intra4x4 residual rows out (STROBEO)", cnt(S["intra4x4_strobeo"])),
        ("intra8x8cc residual rows out (STROBEO)", cnt(S["intra8x8cc_strobeo"])),
        ("coretransform busy (in + 16 serial out)", cnt(ct_busy)),
        ("coretransform VALID (coefficients out)", cnt(S["coretransform_valid"])),
        ("chroma DC: dctransform VALID", cnt(S["dctransform_valid"])),
        ("quantise VALID", cnt(S["quantise_valid"])),
        ("dequantise VALID", cnt(S["dequantise_valid"])),
        ("invtransform VALID (rows)", cnt(S["invtransform_valid"])),
        ("recon feedback rows (luma + chroma)", cnt(S["recon_fbstrobe"] | S["recon_fbcstrobe"])),
        ("xbuffer READYI=0 (full)", cnt(~S["xbuffer_readyi"].astype(bool))),
        ("cavlc reading block (ENABLE)", cnt(S["cavlc_enable"])),
        ("cavlc encoding (state != IDLE)", cnt(S["cavlc/state"] != 0)),
        ("cavlc busy (reading, holding or encoding)",
         cnt(S["cavlc/eenable"].astype(bool) | S["cavlc/hvalid"].astype(bool) | (S["cavlc/state"] != 0))),
        ("header VALID (CLK)", cnt(S["header_valid"])),
        ("tobytes packing (ptr != 0)", cnt(S["tobytes/ptr"] != 0)),
        ("tobytes READY=0 (FIFO >= 24 tokens)", cnt(~S["tobytes_ready"].astype(bool))),
        ("xbuffer has an MB to send but is frozen",
         cnt((S["xbuffer/imb"] != S["xbuffer/omb"]) & ~(S["tobytes_ready"].astype(bool) & S["cavlc_ready"].astype(bool))
             & ~S["cavlc_enable"].astype(bool))),
    ]

    # ---- I4x4 loop timing --------------------------------------------------
    lo_b = chunks(S["intra4x4_strobeo"], 4)           # luma residual rows, per block
    co_b = chunks(S["intra8x8cc_strobeo"], 4)
    fb_b = chunks(S["recon_fbstrobe"], 4)
    # coretransform blocks in input order, tagged luma/chroma
    ct_in = sorted([(a, "L") for a, _ in lo_b] + [(a, "C") for a, _ in co_b])
    ctv = chunks(S["coretransform_valid"], 16)
    dqv = chunks(S["dequantise_valid"], 16)
    inv = chunks(S["invtransform_valid"], 4)
    li = [i for i, (_, t) in enumerate(ct_in) if t == "L"]
    rows = []
    for j in range(min(len(lo_b), len(fb_b)) - 1):
        i = li[j]
        if i >= len(ctv) or i >= len(inv) or i >= len(dqv):
            break
        o0, o1 = lo_b[j]
        n0 = lo_b[j + 1][0]
        same_mb = (j + 1) % 16 != 0
        chroma_between = any(o0 < a < n0 for a, _ in co_b)
        rows.append(dict(
            out=o1 - o0, ct_lat=ctv[i][0] - o1, ct_ser=ctv[i][1] - ctv[i][0],
            qdq=dqv[i][1] - ctv[i][1], it=inv[i][0] - dqv[i][1], inv=inv[i][1] - inv[i][0],
            rec=fb_b[j][1] - inv[i][1], restart=n0 - fb_b[j][1], period=n0 - o0,
            same_mb=same_mb, chroma=chroma_between, even=(j % 2 == 0)))
    return dict(w=w, h=h, nmb=nmb, mbw=mbw, total=total, luma=lu, chroma=ch, units=units,
                bits_cavlc=bits_cavlc, bits_hdr=bits_hdr, loop=rows, row_end=row_end_cyc,
                mb_periods=np.diff(np.concatenate([[f0], xxinc])).tolist(), ghdl_log=ghdl_log)


def med(v):
    return float(np.median(v)) if len(v) else float("nan")


def report(r, title=""):
    nmb, total = r["nmb"], r["total"]
    out = []
    p = out.append
    bits = r["bits_cavlc"] + r["bits_hdr"]
    p(f"### {title}" if title else "")
    p(f"{r['w']}x{r['h']}, {nmb} MBs ({r['mbw']}/row); **{total / nmb:.0f} CLK2/MB** over the frame "
      f"({total} CLK2); {bits / nmb:.0f} bits/MB (CAVLC {r['bits_cavlc'] / nmb:.0f} + header {r['bits_hdr'] / nmb:.0f})")
    per = np.asarray(r["mb_periods"][1:])
    if len(per):
        p(f"MB period at the luma predictor (MB end to MB end): median {med(per):.0f}, "
          f"p95 {np.percentile(per, 95):.0f}, max {per.max()}")
    nrows = r["nmb"] // r["mbw"]
    if nrows > 1:
        per_row = r["row_end"] / (nrows - 1)
        p(f"Row-end drain: {per_row:.0f} CLK2 per row boundary = {per_row / r['mbw']:.1f} CLK2/MB here, "
          f"{per_row / 120:.1f} CLK2/MB at 1080p (120 MBs/row)")
    fe = sum(v for k, v in r["luma"].items() if k.startswith("frame-end"))
    steady = (total - r["row_end"] - fe) / nmb
    nrows = max(nrows, 2)
    p(f"Without row-end and frame-end drains: {steady:.0f} CLK2/MB; projected to 1080p "
      f"(row-end drain x 67 rows, frame-end drain once, over 8160 MBs): "
      f"{steady + (r['row_end'] / (nrows - 1) * 67 + fe) / 8160:.0f} CLK2/MB")
    p("")
    p("Luma predictor (h264intra4x4) FSM, every CLK2 of the frame:")
    p("")
    p("| class | CLK2/MB | % |")
    p("|---|---:|---:|")
    for k, v in sorted(r["luma"].items(), key=lambda kv: -kv[1]):
        p(f"| {k} | {v / nmb:.1f} | {100 * v / total:.1f} |")
    p(f"| **total** | **{total / nmb:.1f}** | 100 |")
    p("")
    p("Chroma predictor (h264intra8x8cc) FSM:")
    p("")
    p("| class | CLK2/MB | % |")
    p("|---|---:|---:|")
    for k, v in sorted(r["chroma"].items(), key=lambda kv: -kv[1]):
        p(f"| {k} | {v / nmb:.1f} | {100 * v / total:.1f} |")
    p("")
    p("Units (cycles where the unit is busy / signal asserted):")
    p("")
    p("| unit | CLK2/MB | % of frame |")
    p("|---|---:|---:|")
    for k, v in r["units"]:
        p(f"| {k} | {v / nmb:.1f} | {100 * v / total:.1f} |")
    L = r["loop"]
    if L:
        p("")
        p("I4x4 loop, per pair of consecutive 4x4 luma blocks N, N+1: median CLK2 between "
          "events; the steps add up to the block period (first residual row of N out of "
          "the predictor to first residual row of N+1). Even N: N+1 is its right "
          "neighbour (true dependency); odd N: with V/H/DC (all the old core does) N+1 "
          "uses none of N's pixels, but the core still waits for N's feedback before "
          "its output. Chroma blocks use coretransform while luma N is in quantise/inverse.")
        p("")
        keys = ["out", "ct_lat", "ct_ser", "qdq", "it", "inv", "rec", "restart", "period"]
        hdr = ["4 residual rows out", "-> first coeff out of coretransform", "-> 16th coeff",
               "-> 16th dequantised coeff (quantise, dequantise)", "-> first inverse row (inv. transform)",
               "-> 4th inverse row",
               "-> last recon row fed back", "-> N+1's first row out", "**block period**"]
        p("| blocks | n | " + " | ".join(hdr) + " |")
        p("|---|---:|" + "---:|" * len(keys))
        inmb = [x for x in L if x["same_mb"]]
        groups = [("all in-MB pairs", inmb),
                  ("even N (N+1 waits for N's recon, then runs SAD + mode decision)",
                   [x for x in inmb if x["even"]]),
                  ("odd N (N+1's SAD overlaps the loop; only its output waits)",
                   [x for x in inmb if not x["even"]]),
                  ("pairs with a chroma block in between", [x for x in inmb if x["chroma"]]),
                  ("MB boundary (N = 15)", [x for x in L if not x["same_mb"]])]
        for name, g in groups:
            if g:
                p(f"| {name} | {len(g)} | " + " | ".join(f"{med([x[k] for x in g]):.0f}" for k in keys[:-1])
                  + f" | **{med([x['period'] for x in g]):.0f}** (mean {np.mean([x['period'] for x in g]):.1f}) |")
    return "\n".join(out)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--vcd", required=True, help="VCD to write (with --run) or read")
    ap.add_argument("--size", required=True, help="WxH of the frame, e.g. 960x32")
    ap.add_argument("--run", metavar="YUV", help="run the GHDL bench on this one-frame yuv420p file first")
    ap.add_argument("--qp", type=int, default=28)
    ap.add_argument("--workdir", default=str(GHDLWORK), help="GHDL library (sim/hardh264/build.sh)")
    ap.add_argument("--title", default="")
    ap.add_argument("--json", help="also write the raw numbers here")
    a = ap.parse_args()
    w, h = map(int, a.size.lower().split("x"))
    vcd = Path(a.vcd).resolve()
    log = None
    if a.run:
        log = run_ghdl(a.run, w, h, a.qp, vcd, a.workdir)
        print(log.strip())
    r = analyse(vcd, w, h, log)
    print(report(r, a.title))
    if a.json:
        rr = dict(r)
        rr["luma"], rr["chroma"] = dict(r["luma"]), dict(r["chroma"])
        Path(a.json).write_text(json.dumps(rr, indent=1, default=int))


if __name__ == "__main__":
    main()
