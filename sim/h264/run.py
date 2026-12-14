#!/usr/bin/env python3
"""cocotb benches for the Phase 6b Verilog RTL (rtl/h264/), under Icarus Verilog.

    source pynq/env.sh
    sim/h264/run.py                # all benches
    sim/h264/run.py checkers       # one bench

Builds go to build/h264/cocotb/<bench>/ ($H264_BUILD_ROOT/<bench>/ if set). Sources are compiled with -DSIM, so
the simulation-only checkers in rtl/h264/sim/ are available. Exit status is
non-zero if any test fails.
"""
import os
import sys
from pathlib import Path

from cocotb_tools.runner import get_runner
from cocotb_tools.check_results import get_results

ROOT = Path(__file__).resolve().parents[2]
RTL = ROOT / "rtl/h264"
HERE = Path(__file__).resolve().parent
CHECKERS = [RTL / "sim" / n for n in ("vr_check.v", "port_owner_check.v", "liveness_check.v")]
# build root: H264_BUILD_ROOT (relative paths from the repository root),
# default build/h264/cocotb; each bench builds in <root>/<bench>, the
# broken-variant scripts in their own <root>/<bench>_<variant> directories.
# Concurrent runs (several agents / sessions) should each set their own root.
BUILD_ROOT = ROOT / os.environ.get("H264_BUILD_ROOT", "build/h264/cocotb")

# bench -> (toplevel, sources, test module, parameters)
BENCHES = {
    "checkers": ("checkers_tb", CHECKERS + [HERE / "tb/checkers_tb.v"], "test_checkers", {}),
    "cavlc": ("h264_cavlc", CHECKERS + [RTL / "h264_cavlc.v"], "test_cavlc", {}),
    "packer": ("packer_tb", CHECKERS + [RTL / "h264_pack_arb.v", RTL / "h264_packer.v", HERE / "tb/packer_tb.v"],
               "test_packer", {}),
    "s3": ("s3_tb", CHECKERS + [RTL / n for n in ("h264_slicehdr.v", "h264_mbwriter.v", "h264_coef_feed.v",
                                                  "h264_cavlc.v", "h264_pack_arb.v", "h264_packer.v")]
           + [HERE / "tb/s3_tb.v"], "test_s3", {}),
    "s2_xform": ("s2_xform", CHECKERS + sorted((RTL / "s2").glob("s2_*.v")), "test_s2_xform", {}),
    "s2_ipred": ("ipred_tb", CHECKERS + sorted((RTL / "s2").glob("s2_*.v")) + [HERE / "tb/ipred_tb.v"],
                 "test_s2_ipred", {}),
    "intra": ("intra_tb", CHECKERS + sorted((RTL / "s1").glob("s1_*.v")) + sorted((RTL / "s2").glob("s2_*.v"))
              + [HERE / "tb/intra_tb.v"], "test_intra", {}),
    "core": ("h264_core", CHECKERS + sorted((RTL / "s1").glob("s1_*.v")) + sorted((RTL / "s2").glob("s2_*.v"))
             + sorted((RTL / "p").glob("p_*.v"))
             + [RTL / n for n in ("h264_coefbuf.v", "h264_slicehdr.v", "h264_mbwriter.v", "h264_coef_feed.v",
                                  "h264_cavlc.v", "h264_pack_arb.v", "h264_packer.v", "h264_core.v")],
             "test_core", {}),
    "p_mvpred": ("p_mvpred", [RTL / "p/p_mvpred.v"], "test_p_mvpred", {}),
    "p_refwin": ("refwin_tb", CHECKERS + [RTL / "p/p_refwin.v", RTL / "p/p_recwr.v", HERE / "tb/refwin_tb.v"],
                 "test_p_refwin", {}),
    "p_coarse": ("p_coarse", [RTL / "p/p_coarse.v"], "test_p_coarse", {}),
    "p_me": ("me_tb", [RTL / "p/p_me.v", RTL / "s1/s1_sad64.v", HERE / "tb/me_tb.v"], "test_p_me", {}),
    "p_s1": ("p_s1_tb", CHECKERS + [RTL / "p" / n for n in ("p_mvpred.v", "p_me.v", "p_coarse.v", "p_pdec.v", "p_mc.v", "p_s1.v",
                                                            "p_refwin.v")]
             + [RTL / "s1/s1_sad64.v", HERE / "tb/p_s1_tb.v"], "test_p_s1", {}),
}


def main(names):
    names = names or list(BENCHES)
    failed = []
    for name in names:
        top, srcs, module, params = BENCHES[name]
        build = BUILD_ROOT / name
        build.mkdir(parents=True, exist_ok=True)
        runner = get_runner("icarus")
        # H264_VFLAGS (e.g. -DSAD_DSP) / H264_EXTRA_SRC (e.g. the DSP48E1 model of yosys's
        # share/xilinx/cells_sim.v): a build variant of every bench
        extra = [Path(f) for f in os.environ.get("H264_EXTRA_SRC", "").split()]
        if extra and RTL / "s1/s1_sad64.v" in srcs and RTL / "s1/s1_sad_dsp.v" not in srcs:
            extra.append(RTL / "s1/s1_sad_dsp.v")
        runner.build(sources=srcs + extra, hdl_toplevel=top, build_dir=build, always=True,
                     includes=[RTL, RTL / "sim"], parameters=params, timescale=("1ps", "1ps"),
                     build_args=["-DSIM", "-g2012"] + os.environ.get("H264_VFLAGS", "").split())
        module = os.environ.get("BENCH_MODULE", module)
        results = runner.test(test_module=module, hdl_toplevel=top, test_dir=build, build_dir=build,
                              extra_env={"PYTHONPATH": str(HERE)})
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
