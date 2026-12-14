#!/usr/bin/env python3
"""Self-test of the intra benches (Phase 6b R3): build the RTL with each
deliberately broken variant and check that the bench fails on it.

    source pynq/env.sh
    nice sim/h264/ipred_broken.py              # all variants
    nice sim/h264/ipred_broken.py DC OVL       # some

Variants (defines in the RTL, simulation self-test only):
  IP_BROKEN_DC     s2_ipred: I4x4 / chroma DC with only the left neighbour
                   available treated as "both" (wrong availability rule)
  IP_BROKEN_HV     s2_ipred: chroma H and V predictions swapped
  IP_BROKEN_DEP    s2_ipred: scheduler ignores the left neighbour inside
                   the MB (issues a block before its left neighbour's recon)
  IP_BROKEN_STALE  s2_ipred: x = 0 blocks and the MB-level parameters do not
                   wait for the left MB's reconstruction (stale edge data)
  IP_BROKEN_OVL    s2_ipred: an x = 0 I4x4 block of the newer of the two
                   issuing MBs waits only for the older MB's (3, y) block to
                   be issued, not reconstructed (cross-MB overlap rule)
  S1_BROKEN_PM     s1_intra: predicted I4x4 mode ignores the MB above
  S1_BROKEN_WIN2=k s1_intra: fanout copy k of win[2] (block column k of the
                   left-sample select and the DC / H prediction) stays 0 in
                   the chroma windows (WIN2_0..WIN2_3; closure plan A4)
  S1_BROKEN_PACC   s1_intra `PACC_DSP` (plane lanes in DSP48E1): lanes 0..7
                   add in a jn = 3 step (run with H264_VFLAGS=-DPACC_DSP and
                   H264_EXTRA_SRC=<DSP48E1 model>; without PACC_DSP it is a
                   no-op and NOT CAUGHT is expected)
H264_VFLAGS / H264_EXTRA_SRC (as for run.py) build every variant with those
defines and extra sources, e.g. the DSP variants of s1_sad64 and s1_intra.
Builds go to build/h264/cocotb/ipred_broken_<variant>/. Exit status 0 iff
every variant fails at least one test.
"""
import os
import sys
from pathlib import Path

from cocotb_tools.runner import get_runner
from cocotb_tools.check_results import get_results

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from run import BENCHES, BUILD_ROOT, ROOT, RTL  # noqa: E402

VARIANTS = {
    "DC": ("IP_BROKEN_DC", "s2_ipred", "t2_random_modes"),
    "HV": ("IP_BROKEN_HV", "s2_ipred", "t2_random_modes"),
    "DEP": ("IP_BROKEN_DEP", "s2_ipred", "t2_random_modes"),
    "STALE": ("IP_BROKEN_STALE", "s2_ipred", "t2_random_modes"),
    "OVL": ("IP_BROKEN_OVL", "s2_ipred", "t2_random_modes|t5_throughput"),
    "PM": ("S1_BROKEN_PM", "intra", "t1_smoke|t2_pictures"),
    "WIN2_0": ("S1_BROKEN_WIN2=0", "intra", "t1_smoke|t2_pictures"),
    "WIN2_1": ("S1_BROKEN_WIN2=1", "intra", "t1_smoke|t2_pictures"),
    "WIN2_2": ("S1_BROKEN_WIN2=2", "intra", "t1_smoke|t2_pictures"),
    "WIN2_3": ("S1_BROKEN_WIN2=3", "intra", "t1_smoke|t2_pictures"),
    "PACC": ("S1_BROKEN_PACC", "intra", "t5_plane"),
}


def main(names):
    names = names or list(VARIANTS)
    caught = {}
    for v in names:
        define, bench, tests = VARIANTS[v]
        top, srcs, module, params = BENCHES[bench]
        build = BUILD_ROOT / f"ipred_broken_{v}"
        build.mkdir(parents=True, exist_ok=True)
        runner = get_runner("icarus")
        extra = [Path(f) for f in os.environ.get("H264_EXTRA_SRC", "").split()]
        if extra and RTL / "s1/s1_sad64.v" in srcs and RTL / "s1/s1_sad_dsp.v" not in srcs:
            extra.append(RTL / "s1/s1_sad_dsp.v")
        runner.build(sources=srcs + extra, hdl_toplevel=top, build_dir=build, always=True,
                     includes=[RTL, RTL / "sim"], parameters=params, timescale=("1ps", "1ps"),
                     build_args=["-DSIM", "-g2012", f"-D{define}"] + os.environ.get("H264_VFLAGS", "").split())
        results = runner.test(test_module=module, hdl_toplevel=top, test_dir=build, build_dir=build,
                              test_filter=tests,
                              extra_env={"PYTHONPATH": str(HERE), "IP_SCALE": os.environ.get("IP_SCALE", "0.4")})
        n_tests, n_fail = get_results(results)
        caught[v] = (n_fail, n_tests)
    print()
    for v, (f, t) in caught.items():
        print(f"{VARIANTS[v][0]}: {f}/{t} tests fail -> {'caught' if f else 'NOT CAUGHT'}")
    return 0 if all(f for f, _ in caught.values()) else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
