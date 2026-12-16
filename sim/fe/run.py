#!/usr/bin/env python3
"""cocotb benches for the mode A video front end (rtl/fe/), under Icarus Verilog.

    source pynq/env.sh
    sim/fe/run.py                  # all benches
    sim/fe/run.py video csc        # some benches
    sim/fe/run.py --bugs           # every broken variant must fail its bench
    BENCH_TESTS=rgb_small sim/fe/run.py video      # one test of a bench

Builds go to build/fe/cocotb/<bench>/. Exit status is non-zero if any test fails (or, with
--bugs, if a broken variant passes). BENCH_PARAMS='{"NAME": value}' overrides parameters.
"""
import json
import os
import sys
from pathlib import Path

from cocotb_tools.runner import get_runner

ROOT = Path(__file__).resolve().parents[2]
RTL = ROOT / "rtl/fe"
HDMI = ROOT / "rtl/hdmi"
HERE = Path(__file__).resolve().parent
CAPSIM = ROOT / "sim/capture"


def rtl(*names):
    return [RTL / n for n in names]


FE = rtl("fe_video.v", "fe_frame.v", "fe_csc.v", "fe_ds.v", "fe_pack.v", "fe_afifo.v", "fe_inwr.v") + \
    [HDMI / "sync_bits.v", HDMI / "pts_sync.v"]
TB = FE + [HDMI / "rx_mode_detect.v", HDMI / "pts90k.v", HERE / "tb/fe_video_tb.v"]
# bench -> (toplevel, sources, test module, parameters)
BENCHES = {
    "afifo": ("fe_afifo", rtl("fe_afifo.v") + [HDMI / "sync_bits.v"], "test_afifo", {"W": 16, "AW": 4}),
    "csc": ("fe_csc", rtl("fe_csc.v"), "test_csc", {}),
    "ds": ("fe_ds", rtl("fe_ds.v"), "test_ds", {}),
    "frame": ("fe_frame", rtl("fe_frame.v"), "test_frame", {}),
    "pack": ("fe_pack", rtl("fe_pack.v"), "test_pack", {}),
    "inwr": ("fe_inwr", rtl("fe_inwr.v"), "test_inwr", {}),
    # drain after the last active line against the vertical blanking of real video timings
    "drain": ("fe_inwr", rtl("fe_inwr.v"), "test_drain", {}),
    "video": ("fe_video_tb", TB, "test_video", {}),
    # small FIFOs: overflow and recovery
    "video_ovf": ("fe_video_tb", TB, "test_video_ovf", {"FIFO_AW": 5}),
}
# broken variants (parameter BUG of the RTL): (BUG, bench that must fail, test filter, what is broken)
BUGS = [
    (1, "csc", None, "fe_csc: no clamp at 255"),
    (2, "csc", None, "fe_csc: 4:2:2 odd pixels take the pair's chroma (no interpolation)"),
    (3, "csc", None, "fe_csc: second matrix input one clock early"),
    (4, "ds", None, "fe_ds: 2 x 2 mean rounds with + 1"),
    (5, "ds", None, "fe_ds: no chroma row for an even last row"),
    (6, "pack", None, "fe_pack: bytes of a luma beat reversed"),
    (7, "video_ovf", None, "fe_pack: a data entry lost to a full FIFO does not abort the frame"),
    (8, "afifo", None, "fe_afifo: full without margin (overwrites)"),
    (9, "afifo", None, "fe_afifo: no flush on the write-side reset"),
    (10, "inwr", None, "fe_inwr: last row not repeated"),
    (11, "inwr", None, "fe_inwr: Cr at the wrong offset"),
    (12, "inwr", None, "fe_inwr: hand-off without waiting for the B responses"),
    (13, "inwr", None, "fe_inwr: buffer of an abandoned frame not freed"),
    (14, "inwr", None, "fe_inwr: no frm_flags[0] after a drop"),
    (15, "frame", None, "fe_frame: every frame of a 60 fps source"),
    (16, "frame", None, "fe_frame: line length not checked"),
    (17, "frame", None, "fe_frame: PTS taken at vsync"),
    (18, "frame", None, "fe_frame: RGB default range ignores the VIC"),
    (19, "inwr", None, "fe_inwr: header tags of the two FIFOs not compared (fe_err[3])"),
    (20, "frame", "rate_rule_tight", "fe_frame: registered take from halve's current value"),
    (22, "pack", None, "fe_pack: busy_r ignores the chroma side's flags"),
    (23, "ds", None, "fe_ds: side signals not delayed with the registered line-buffer data"),
    (21, "csc", None, "fe_csc: offset / coefficient load strobes swapped"),
    (24, "frame", "range_override", "fe_frame: input range override not applied to YCbCr"),
    (25, "frame", "range_override", "fe_frame: input range override 3 taken as limited (not auto)"),
    # the same faults seen from fe_video end to end
    (4, "video", "rgb_small", "fe_ds rounding, end to end"),
    (11, "video", "rgb_small", "fe_inwr Cr offset, end to end"),
    (15, "video", "frame_rate", "fe_frame rate rule, end to end"),
    (16, "video", "mode_change_and_loss", "fe_frame line length, end to end"),
    (10, "video", "wide_backpressure", "fe_inwr row padding, end to end"),
    (24, "video", "range_override", "fe_frame range override for YCbCr, end to end"),
]


def run(name, params=None, tests=None, tag=None):
    top, srcs, module, base = BENCHES[name]
    params = {**base, **(params or {}), **json.loads(os.environ.get("BENCH_PARAMS", "{}"))}
    build = ROOT / "build/fe/cocotb" / (tag or name)
    build.mkdir(parents=True, exist_ok=True)
    runner = get_runner("icarus")
    runner.build(sources=srcs, hdl_toplevel=top, build_dir=build, always=True, includes=[RTL, HDMI],
                 parameters=params, timescale=("1ps", "1ps"), build_args=["-DSIM", "-g2012"])
    env = {"PYTHONPATH": f"{HERE}:{CAPSIM}"}
    module = os.environ.get("BENCH_MODULE", module)
    tests = tests or os.environ.get("BENCH_TESTS")
    kw = {"test_filter": tests} if tests else {}
    results = runner.test(test_module=module, hdl_toplevel=top, test_dir=build, build_dir=build,
                          extra_env=env, **kw)
    from cocotb_tools.check_results import get_results
    n_tests, n_fail = get_results(results)
    return n_tests, n_fail


def main(args):
    if args and args[0] == "--bugs":
        only = [int(a) for a in args[1:]]
        missed, n = [], 0
        for bug, bench, tests, what in BUGS:
            if only and bug not in only:
                continue
            n += 1
            _, n_fail = run(bench, {"BUG": bug}, tests=tests, tag=f"bug{bug}_{bench}")
            print(f"BUG {bug} ({what}): {'caught' if n_fail else 'NOT CAUGHT'} by {bench}"
                  f"{' ' + tests if tests else ''} ({n_fail} failing)", flush=True)
            if not n_fail:
                missed.append((bug, bench))
        if missed:
            print("NOT CAUGHT:", missed)
            return 1
        print(f"all {n} broken variants caught")
        return 0
    names = args or list(BENCHES)
    failed, total = [], 0
    for name in names:
        n_tests, n_fail = run(name)
        total += n_tests
        if n_fail:
            failed.append(name)
    if failed:
        print("FAILED:", " ".join(failed))
        return 1
    print(f"all benches passed ({total} tests):", " ".join(names))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
