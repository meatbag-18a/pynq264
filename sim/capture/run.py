#!/usr/bin/env python3
"""cocotb benches for the Phase 5 capture path (rtl/ps7/), under Icarus Verilog.

    source pynq/env.sh
    sim/capture/run.py                 # all benches
    sim/capture/run.py cap_audio       # one bench

Builds go to build/capture/cocotb/<bench>/. Exit status is non-zero if any test fails.
"""
import os
import sys
from pathlib import Path

from cocotb_tools.runner import get_runner

ROOT = Path(__file__).resolve().parents[2]
RTL = ROOT / "rtl/ps7"
HERE = Path(__file__).resolve().parent
HDMI = ROOT / "rtl/hdmi"
HSIM = ROOT / "sim/hdmi"


def rtl(*names):
    return [RTL / n for n in names]


CAP = rtl("cap_audio.v", "cap_fifo.v", "axi_regif.v")
# bench -> (toplevel, sources, test module, parameters)
BENCHES = {
    "cap_audio": ("cap_audio", CAP, "test_cap_audio", {}),
    "cap_audio_idx16": ("cap_audio", CAP, "test_cap_audio", {"IDX_AW": 4}),
    # bring-up status words (EXT_ST): read back through the synchronisers; absent with EXT_ST = 0
    "cap_status": ("cap_audio", CAP, "test_cap_status", {"EXT_ST": 1}),
    "cap_status_off": ("cap_audio", CAP, "test_cap_status", {"EXT_ST": 0}),
    "hp0_probe": ("hp0_probe_sys", CAP + rtl("hp0_probe_sys.v", "hp0_probe.v", "cap_testsrc.v", "gp0_split.v",
                                             "ps7_regs.v"), "test_hp0_probe", {}),
    "capture_e2e": ("capture_tb", CAP + [HDMI / n for n in (
        "hdmi_tx_core.v", "video_timing.v", "test_pattern.v", "hdmi_packet.v", "audio_tone.v", "tmds_encode.v",
        "tmds_classify.v", "rx_lane_align.v", "rx_deskew.v", "rx_decode.v", "rx_mode_detect.v", "hdmi_rx_core.v",
        "hdmi_repeater.v", "hdmi_island_dec.v", "hdmi_pkt_ecc.v", "hdmi_pkt_parse.v", "hdmi_audio.v", "aud_cdc.v",
        "aud_fifo.v", "aud_capture.v", "aud_jtag.v", "pts90k.v", "pts_sync.v", "cdc_hold.v", "sync_bits.v",
        "hdmi_gp0_status.v", "xil/xil_ff_rep.v", "xil/xil_oserdes10.v", "xil/xil_iserdes10.v")]
        + [HERE / "tb/capture_tb.v", HSIM / "tb/serial_line.v"] + sorted((HSIM / "models").glob("*.v")),
        "test_capture_e2e", {}),
}


def main(names):
    names = names or list(BENCHES)
    failed = []
    for name in names:
        top, srcs, module, params = BENCHES[name]
        build = ROOT / "build/capture/cocotb" / name
        build.mkdir(parents=True, exist_ok=True)
        for h in HDMI.glob("*.hex"):           # $readmemh paths are relative to the run directory
            (build / h.name).write_bytes(h.read_bytes())
        runner = get_runner("icarus")
        runner.build(sources=srcs, hdl_toplevel=top, build_dir=build, always=True, includes=[HDMI],
                     parameters=params, timescale=("1ps", "1ps"), build_args=["-DSIM", "-g2012"])
        module = os.environ.get("BENCH_MODULE", module)
        results = runner.test(test_module=module, hdl_toplevel=top, test_dir=build, build_dir=build,
                              extra_env={"PYTHONPATH": f"{HERE}:{HSIM}",
                                                                   "EDID_HEX": str(HDMI / "edid.hex")})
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
