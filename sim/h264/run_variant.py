#!/usr/bin/env python3
"""Run one bench of sim/h264/run.py with toplevel parameters overridden,
e.g. a deliberately broken variant that the bench must catch:

    sim/h264/run_variant.py cavlc BUG=1      # expected: the bench FAILS

Builds go to build/h264/cocotb/<bench>_<params>/. Exit status 0 means the
bench failed (as a broken variant should); pass --expect-pass for the
opposite.
"""
import os
import sys

from cocotb_tools.check_results import get_results
from cocotb_tools.runner import get_runner

import run


def main(argv):
    expect_pass = "--expect-pass" in argv
    argv = [a for a in argv if a != "--expect-pass"]
    name, overrides = argv[0], dict(a.split("=", 1) for a in argv[1:])
    top, srcs, module, params = run.BENCHES[name]
    params = dict(params, **overrides)
    build = run.ROOT / "build/h264/cocotb" / ("_".join([name] + [f"{k}{v}" for k, v in overrides.items()]))
    build.mkdir(parents=True, exist_ok=True)
    runner = get_runner("icarus")
    runner.build(sources=srcs, hdl_toplevel=top, build_dir=build, always=True,
                 includes=[run.RTL, run.RTL / "sim"], parameters=params, timescale=("1ps", "1ps"),
                 build_args=["-DSIM", "-g2012"])
    results = runner.test(test_module=os.environ.get("BENCH_MODULE", module), hdl_toplevel=top,
                          test_dir=build, build_dir=build, extra_env={"PYTHONPATH": str(run.HERE)})
    n_tests, n_fail = get_results(results)
    print(f"{name} {overrides}: {n_fail} of {n_tests} tests failed"
          + ("" if expect_pass else " (a broken variant must fail at least one)"))
    return 0 if (n_fail == 0) == expect_pass else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
