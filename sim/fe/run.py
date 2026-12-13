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
    "video": ("fe_video_tb", TB, "test_video", {}),
    # small FIFOs: overflow and recovery
    "video_ovf": ("fe_video_tb", TB, "test_video_ovf", {"FIFO_AW": 5}),
}
# broken variants: BUG value -> (bench that must fail, what is broken)
BUGS = {}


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
        wanted = [int(a) for a in args[1:]] or sorted(BUGS)
        missed = []
        for bug in wanted:
            bench, tests, what = BUGS[bug]
            _, n_fail = run(bench, {"BUG": bug}, tests=tests, tag=f"bug{bug}")
            print(f"BUG {bug} ({what}): {'caught' if n_fail else 'NOT CAUGHT'} by {bench}")
            if not n_fail:
                missed.append(bug)
        if missed:
            print("NOT CAUGHT:", missed)
            return 1
        print(f"all {len(wanted)} broken variants caught")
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
