#!/usr/bin/env python3
"""cocotb benches for the encoder half of the mode A front end (rtl/enc/), under Icarus.

    source pynq/env.sh
    sim/enc/run.py                 # all benches except the slow ones (SLOW below)
    sim/enc/run.py feeder nalwr    # some benches
    sim/enc/run.py pl              # fe_video + enc_top: video tap -> NAL ring (slow, as below)
    sim/enc/run.py enc_core core_ref   # enc_top with the real h264_core, then the core stand-alone
                                   # on the same frames (minutes; run them under
                                   # flock build/todo_heavy.lock on the shared VM)

Builds go to build/enc/cocotb/<bench>/ ($ENC_BUILD_ROOT/<bench>/ if set).
BENCH_DEFINES="A B" adds -DA -DB (deliberately broken variants: sim/enc/broken.py).
Exit status is non-zero if any test fails.
"""
import os
import sys
from pathlib import Path

from cocotb_tools.runner import get_runner
from cocotb_tools.check_results import get_results

ROOT = Path(__file__).resolve().parents[2]
RTL = ROOT / "rtl/enc"
H = ROOT / "rtl/h264"
HERE = Path(__file__).resolve().parent
# the runner hands sys.path to the simulator as PYTHONPATH: the benches also import the capture
# benches' GP0 master, the core benches' models and h264hdr.py
for p in ("sim/capture", "sim/h264", "sim/h264/models", "sim/hardh264"):
    sys.path.append(str(ROOT / p))
# the video half for the bench `pl`: $ENC_FE_ROOT/rtl/fe and $ENC_FE_ROOT/sim/fe (default: the
# working tree; e.g. a `git archive HEAD rtl/fe sim/fe` copy while rtl/fe is being edited)
FE_ROOT = Path(os.environ.get("ENC_FE_ROOT", ROOT)).resolve()
os.environ["ENC_FE_ROOT"] = str(FE_ROOT)
BUILD_ROOT = ROOT / os.environ.get("ENC_BUILD_ROOT", "build/enc/cocotb")

ENC = sorted(RTL.glob("enc_*.v")) + [ROOT / "rtl/ps7/cap_fifo.v"]
CORE = [H / "sim" / n for n in ("vr_check.v", "port_owner_check.v", "liveness_check.v")] \
    + sorted((H / "s1").glob("s1_*.v")) + sorted((H / "s2").glob("s2_*.v")) + sorted((H / "p").glob("p_*.v")) \
    + [H / n for n in ("h264_coefbuf.v", "h264_slicehdr.v", "h264_mbwriter.v", "h264_coef_feed.v",
                       "h264_cavlc.v", "h264_pack_arb.v", "h264_packer.v", "h264_core.v")]

# bench -> (toplevel, sources, test module, parameters)
BENCHES = {
    "feeder": ("enc_feeder", [RTL / "enc_feeder.v", RTL / "enc_axird.v"], "test_feeder", {}),
    "refstore": ("refstore_tb", [RTL / "enc_axird.v", RTL / "enc_axiwr.v", HERE / "tb/refstore_tb.v"],
                 "test_refstore", {}),
    "nalwr": ("enc_nalwr", [RTL / "enc_nalwr.v", ROOT / "rtl/ps7/cap_fifo.v"], "test_nalwr", {"DAT_AW": 5}),
    "nalwr_bram": ("enc_nalwr", [RTL / "enc_nalwr.v", ROOT / "rtl/ps7/cap_fifo.v"], "test_nalwr", {}),
    "cdc": ("cdc_tb", [RTL / "enc_cdc.v", HERE / "tb/cdc_tb.v"], "test_cdc", {}),
    # enc_top around a behavioural stand-in for h264_core (tb/core_stub.v): registers, control
    # sequences, sequencer, soft reset, errors
    "enc_stub": ("enc_top", ENC + [HERE / "tb/core_stub.v"], "test_enc_stub", {}),
    # enc_top with the real core: NAL ring + index read back, ffmpeg decode == recon
    "enc_core": ("enc_top", ENC + CORE, "test_enc_core", {}),
    # the core stand-alone on enc_core's frames (its dump): the same NALs
    "core_ref": ("h264_core", CORE, "test_core_ref", {}),
    # whole PL data path: the real video half (rtl/fe) in front of enc_top, video on the tap
    "pl": ("pl_tb", ENC + CORE + sorted((FE_ROOT / "rtl/fe").glob("fe_*.v"))
           + [ROOT / "rtl/hdmi" / n for n in ("sync_bits.v", "pts_sync.v", "rx_mode_detect.v", "pts90k.v")]
           + [HERE / "tb/pl_tb.v"], "test_pl", {}),
}
SLOW = ("enc_core", "core_ref", "pl")


def main(names):
    names = names or [n for n in BENCHES if n not in SLOW]
    defs = ["-D" + d for d in os.environ.get("BENCH_DEFINES", "").split()]
    failed = []
    for name in names:
        top, srcs, module, params = BENCHES[name]
        build = BUILD_ROOT / name
        build.mkdir(parents=True, exist_ok=True)
        runner = get_runner("icarus")
        runner.build(sources=srcs, hdl_toplevel=top, build_dir=build, always=True,
                     includes=[H, H / "sim", FE_ROOT / "rtl/fe"], parameters=params, timescale=("1ps", "1ps"),
                     build_args=["-DSIM", "-g2012"] + defs)
        module = os.environ.get("BENCH_MODULE", module)
        results = runner.test(test_module=module, hdl_toplevel=top, test_dir=build, build_dir=build)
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
