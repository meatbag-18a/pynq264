#!/usr/bin/env python3
"""Self-test of the S2 transform-loop bench (Phase 6b R2): build
rtl/h264/s2/ with each deliberately broken variant and check that
test_s2_xform.py fails on it.

    source pynq/env.sh
    nice sim/h264/s2_broken.py            # all variants
    nice sim/h264/s2_broken.py ARB GEN    # some

Variants (defines in the RTL, simulation self-test only):
  QP48    qP/6 = 7 for QP 48-51 (the old core's HH-7: no scale step 8)
  ARB     quantiser grant not held: a DC transaction cuts into an AC block
  CREDIT  coefficient-FIFO credit ignores words in flight (ready not
          accounting for in-flight data)
  SLOT    input ignores block-slot ownership (a block overwrites a slot
          still in use)
  RDY     s2_fwd's registered room test (rdy_r) does not count the row
          accepted in the same cycle (ready one clock late; cp38)
  GEN     deferred blocks take a DC of any generation (no MB pairing)
  LDCREP=k  s2_ldc: fanout copy k of hcol / hrow / rnd held at 0 (k = 0-14,
          see s2_ldc_rep; closure plan A4). The default set runs one copy
          of each group; name others on the command line.
  QSNEG   s2_quant: the sign is taken from Qd, not carried through the
          Qs stage (a side signal not delayed with the new stage)
  DBTAG   s2_quant: the dequant scale step reads the Da tag, not the Db
          one (tag not carried through the product register stage)
Builds go to build/h264/cocotb/s2_broken_<variant>/. Exit status 0 iff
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

VARIANTS = ["QP48", "ARB", "CREDIT", "SLOT", "RDY", "GEN", "LDCREP=0", "LDCREP=7", "LDCREP=8", "LDCREP=11", "QSNEG", "DBTAG"]
TESTS = "t2_ac_all_qp|t3_i16_all_qp|t5_mixed_overlap"


def main(names):
    names = names or VARIANTS
    top, srcs, module, params = BENCHES["s2_xform"]
    caught = {}
    for v in names:
        build = BUILD_ROOT / f"s2_broken_{v}"
        build.mkdir(parents=True, exist_ok=True)
        runner = get_runner("icarus")
        runner.build(sources=srcs, hdl_toplevel=top, build_dir=build, always=True,
                     includes=[RTL, RTL / "sim"], parameters=params, timescale=("1ps", "1ps"),
                     build_args=["-DSIM", "-g2012", f"-DS2_BROKEN_{v}"])
        results = runner.test(test_module=module, hdl_toplevel=top, test_dir=build, build_dir=build,
                              test_filter=TESTS,
                              extra_env={"PYTHONPATH": str(HERE), "S2_SCALE": os.environ.get("S2_SCALE", "0.5")})
        n_tests, n_fail = get_results(results)
        caught[v] = (n_fail, n_tests)
    print()
    for v, (f, t) in caught.items():
        print(f"S2_BROKEN_{v}: {f}/{t} tests fail -> {'caught' if f else 'NOT CAUGHT'}")
    return 0 if all(f for f, _ in caught.values()) else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
