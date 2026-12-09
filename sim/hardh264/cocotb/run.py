#!/usr/bin/env python3
"""Block-level cocotb tests of the hardh264 fork under GHDL.

    source pynq/env.sh
    sim/hardh264/cocotb/run.py                 # all benches
    sim/hardh264/cocotb/run.py cavlc           # one bench
    CAVLC_BLOCKS=200000 CAVLC_SEED=3 sim/hardh264/cocotb/run.py cavlc
    DCT_SETS=100000 sim/hardh264/cocotb/run.py dctransform0 dctransform1

Builds go to build/h264/cocotb/<bench>/. Exit status is non-zero if any
test fails.
"""
import sys
from pathlib import Path

from cocotb_tools.runner import get_runner

ROOT = Path(__file__).resolve().parents[3]
SRC = ROOT / "vendor/hardh264/src"
HERE = Path(__file__).resolve().parent
GHDL_ARGS = ["--std=08", "-frelaxed", "-fsynopsys"]

# bench name -> (toplevel entity, VHDL sources, test module, generics, env)
BENCHES = {
    "cavlc": ("h264cavlc", ["h264cavlc.vhd"], "test_cavlc", {}, {}),
    "dctransform0": ("h264dctransform", ["h264dctransform.vhd"], "test_dctransform",
                     {"TOGETHER": 0}, {"DCT_TOGETHER": "0"}),
    "dctransform1": ("h264dctransform", ["h264dctransform.vhd"], "test_dctransform",
                     {"TOGETHER": 1}, {"DCT_TOGETHER": "1"}),
}


def main(names):
    names = names or list(BENCHES)
    failed = []
    for name in names:
        top, srcs, module, generics, env = BENCHES[name]
        build = ROOT / "build/h264/cocotb" / name
        runner = get_runner("ghdl")
        runner.build(sources=[SRC / s for s in srcs], hdl_toplevel=top,
                     build_args=GHDL_ARGS, build_dir=build, always=True)
        results = runner.test(test_module=module, hdl_toplevel=top,
                              test_dir=build, build_dir=build,
                              extra_env={"PYTHONPATH": str(HERE), **env},
                              parameters=generics,
                              test_args=GHDL_ARGS,	# ghdl -r options
                              # simulation options (after the toplevel)
                              plusargs=["--assert-level=error",
                                        "--ieee-asserts=disable"])
        from cocotb_tools.check_results import get_results
        _, n_fail = get_results(results)
        if n_fail:
            failed.append(name)
    if failed:
        print("FAILED:", " ".join(failed))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
