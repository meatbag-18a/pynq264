#!/usr/bin/env python3
"""cocotb benches for rtl/top (the mode A draft top's own parts), under Icarus Verilog.

    source pynq/env.sh
    sim/top/run.py                 # all benches

fe_standin: smoke test of the front-end area stand-in (not functional logic; see the test).
Builds go to build/top/cocotb/<bench>/. Exit status is non-zero if any test fails.
"""
import sys
from pathlib import Path

from cocotb_tools.runner import get_runner

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent

BENCHES = {
    "fe_standin": ("fe_standin_tb", [ROOT / n for n in (
        "rtl/top/fe_standin.v", "rtl/ps7/cap_fifo.v", "rtl/ps7/gp0_split.v", "rtl/ps7/axi_regif.v",
        "rtl/hdmi/sync_bits.v", "rtl/hdmi/cdc_hold.v")] + [HERE / "tb/fe_standin_tb.v"],
        "test_fe_standin", {}),
}


def main(names):
    names = names or list(BENCHES)
    failed = []
    for name in names:
        top, srcs, module, params = BENCHES[name]
        build = ROOT / "build/top/cocotb" / name
        build.mkdir(parents=True, exist_ok=True)
        runner = get_runner("icarus")
        runner.build(sources=srcs, hdl_toplevel=top, build_dir=build, always=True, parameters=params,
                     timescale=("1ps", "1ps"), build_args=["-DSIM", "-g2012"])
        results = runner.test(test_module=module, hdl_toplevel=top, test_dir=build, build_dir=build,
                              extra_env={"PYTHONPATH": str(HERE)})
        from cocotb_tools.check_results import get_results
        _, n_fail = get_results(results)
        if n_fail:
            failed.append(name)
    if failed:
        print("FAILED:", " ".join(failed))
        return 1
    print("all benches passed:", " ".join(names))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
