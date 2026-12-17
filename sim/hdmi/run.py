#!/usr/bin/env python3
"""cocotb benches for the HDMI RTL (Phases 1-4), under Icarus Verilog.

    source pynq/env.sh
    sim/hdmi/run.py                # all benches
    sim/hdmi/run.py tmds_encode    # one bench

Builds go to build/hdmi/cocotb/<bench>/ ($HDMI_COCOTB_ROOT/<bench>/ if set);
BENCH_PARAMS='{"NAME": value}' overrides toplevel parameters (broken variants). Xilinx primitives are replaced by
the behavioural models in sim/hdmi/models/ (written for these benches; no
Vivado unisims). Exit status is non-zero if any test fails.
"""
import os
import sys
from pathlib import Path

from cocotb_tools.runner import get_runner

ROOT = Path(__file__).resolve().parents[2]
RTL = ROOT / "rtl/hdmi"
HERE = Path(__file__).resolve().parent
MODELS = sorted((HERE / "models").glob("*.v"))


def rtl(*names):
    return [RTL / n for n in names]


# bench -> (toplevel, sources, test module, parameters)
BENCHES = {
    "tmds_encode": ("tmds_encode_tb", rtl("tmds_encode.v", "tmds_classify.v") + [HERE / "tb/tmds_encode_tb.v"],
                    "test_tmds", {}),
    "hdmi_tx_core": ("hdmi_tx_core", rtl("hdmi_tx_core.v", "video_timing.v", "test_pattern.v",
                                          "hdmi_packet.v", "audio_tone.v", "tmds_encode.v"),
                     "test_tx_core", {"SIM_SMALL": 1}),
    "oserdes": ("oserdes_tb", rtl("xil/xil_oserdes10.v") + [HERE / "tb/oserdes_tb.v"] + MODELS,
                "test_oserdes", {}),
    "rx_chain": ("rx_chain_tb", rtl("hdmi_tx_core.v", "video_timing.v", "test_pattern.v", "hdmi_packet.v",
                                    "audio_tone.v", "tmds_encode.v", "tmds_classify.v", "rx_lane_align.v",
                                    "rx_deskew.v", "rx_decode.v", "rx_mode_detect.v",
                                    "xil/xil_oserdes10.v", "xil/xil_iserdes10.v")
                 + [HERE / "tb/rx_chain_tb.v", HERE / "tb/serial_line.v"] + MODELS, "test_rx_chain", {}),
    "repeater": ("repeater_tb", rtl("hdmi_tx_core.v", "video_timing.v", "test_pattern.v", "hdmi_packet.v",
                                    "audio_tone.v", "tmds_encode.v", "tmds_classify.v", "rx_lane_align.v",
                                    "rx_deskew.v", "rx_decode.v", "rx_mode_detect.v", "hdmi_repeater.v", "hdmi_rx_core.v", "hdmi_tx_phy.v", "xil/xil_tmds_obuf.v",
                                    "rx_rst_ctrl.v", "reset_sync.v", "sync_bits.v",
                                    "xil/xil_oserdes10.v", "xil/xil_iserdes10.v")
                 + [HERE / "tb/repeater_tb.v", HERE / "tb/serial_line.v"] + MODELS, "test_repeater", {}),
    "edid_i2c": ("edid_i2c", rtl("edid_i2c.v"), "test_edid", {"SIM_FILTER": 1}),
    "edid_proxy": ("edid_proxy_tb", rtl("edid_proxy.v", "ddc_master.v", "edid_i2c.v") + [HERE / "tb/edid_proxy_tb.v"],
                   "test_edid_proxy", {}),
    "rx_clock_ctrl": ("rx_clock_ctrl_tb", rtl("rx_clock_ctrl.v", "mmcm_drp.v") + [HERE / "tb/rx_clock_ctrl_tb.v"],
                      "test_rx_clock_ctrl", {}),
    "island_dec": ("hdmi_island_dec", rtl("hdmi_island_dec.v", "hdmi_pkt_ecc.v", "hdmi_pkt_parse.v",
                                           "xil/xil_ff_rep.v") + MODELS,
                   "test_island_dec", {}),
    "island_e2e": ("island_tb", rtl("hdmi_tx_core.v", "video_timing.v", "test_pattern.v", "hdmi_packet.v",
                                    "audio_tone.v", "tmds_encode.v", "tmds_classify.v", "rx_lane_align.v",
                                    "rx_deskew.v", "rx_decode.v", "rx_mode_detect.v", "hdmi_rx_core.v",
                                    "hdmi_repeater.v", "hdmi_island_dec.v", "hdmi_pkt_ecc.v", "hdmi_pkt_parse.v",
                                    "xil/xil_ff_rep.v", "xil/xil_oserdes10.v", "xil/xil_iserdes10.v")
                   + [HERE / "tb/island_tb.v", HERE / "tb/serial_line.v"] + MODELS, "test_island_e2e", {}),
    "pts": ("pts_tb", rtl("pts90k.v", "pts_sync.v") + [HERE / "tb/pts_tb.v"], "test_pts", {}),
    "aud_fifo": ("aud_fifo", rtl("aud_fifo.v"), "test_aud_fifo", {}),
    "aud_cdc": ("aud_cdc", rtl("aud_cdc.v", "sync_bits.v"), "test_aud_cdc", {}),
    "audio_e2e": ("audio_tb", rtl("hdmi_tx_core.v", "video_timing.v", "test_pattern.v", "hdmi_packet.v",
                                  "audio_tone.v", "tmds_encode.v", "tmds_classify.v", "rx_lane_align.v",
                                  "rx_deskew.v", "rx_decode.v", "rx_mode_detect.v", "hdmi_rx_core.v",
                                  "hdmi_repeater.v", "hdmi_island_dec.v", "hdmi_pkt_ecc.v", "hdmi_pkt_parse.v",
                                  "hdmi_audio.v", "aud_cdc.v", "aud_fifo.v", "aud_capture.v", "aud_jtag.v", "pts90k.v",
                                  "pts_sync.v", "cdc_hold.v", "sync_bits.v", "xil/xil_ff_rep.v",
                                  "xil/xil_oserdes10.v", "xil/xil_iserdes10.v")
                  + [HERE / "tb/audio_tb.v", HERE / "tb/serial_line.v"] + MODELS, "test_audio_e2e", {}),
    "ps7_regs": ("ps7_regs", [ROOT / "rtl/ps7/ps7_regs.v"], "test_ps7_regs", {}),
    "gp0_status": ("hdmi_gp0_status", rtl("hdmi_gp0_status.v", "sync_bits.v"), "test_gp0_status", {}),
    "hpd_seq": ("hpd_seq_tb", [HERE / "tb/hpd_seq_tb.v"], "test_hpd_seq", {}),
    "hdmi_diag": ("hdmi_diag_tb", rtl("hdmi_diag.v", "sync_bits.v", "xil/xil_bscan.v") + [HERE / "tb/hdmi_diag_tb.v"],
                  "test_hdmi_diag", {}),
    "rx_rst_ctrl": ("rx_rst_ctrl_tb", rtl("rx_rst_ctrl.v", "reset_sync.v", "sync_bits.v") + [HERE / "tb/rx_rst_ctrl_tb.v"],
                    "test_rx_rst_ctrl", {}),
    "tx_clock_ctrl": ("tx_clock_ctrl_tb", rtl("tx_clock_ctrl.v") + [HERE / "tb/tx_clock_ctrl_tb.v"],
                      "test_tx_clock_ctrl", {}),
    "tx_cdc": ("tx_cdc", rtl("tx_cdc.v"), "test_tx_cdc", {}),
    "tx_clock_ctrl_mmcm": ("tx_clock_ctrl_tb", rtl("tx_clock_ctrl.v") + [HERE / "tb/tx_clock_ctrl_tb.v"],
                           "test_tx_clock_ctrl_mmcm", {"PRIM": '"MMCM"', "INIT_CLASS": 0, "MMCM_BW": '"LOW"'}),
    "tx_bufio": ("tx_bufio_tb", rtl("tx_bufio_clk.v", "reset_sync.v", "tx_cdc.v", "hdmi_tx_phy.v",
                                    "xil/xil_bufio.v", "xil/xil_bufr.v", "xil/xil_oserdes10.v",
                                    "xil/xil_tmds_obuf.v") + [HERE / "tb/tx_bufio_tb.v"] + MODELS,
                 "test_tx_bufio", {}),
}


def main(names):
    names = names or list(BENCHES)
    failed = []
    for name in names:
        top, srcs, module, params = BENCHES[name]
        import json
        params = {**params, **json.loads(os.environ.get("BENCH_PARAMS", "{}"))}
        build = Path(os.environ.get("HDMI_COCOTB_ROOT", ROOT / "build/hdmi/cocotb")) / name
        build.mkdir(parents=True, exist_ok=True)
        for h in RTL.glob("*.hex"):            # $readmemh paths are relative to the run directory
            (build / h.name).write_bytes(h.read_bytes())
        runner = get_runner("icarus")
        runner.build(sources=srcs, hdl_toplevel=top, build_dir=build, always=True,
                     includes=[RTL], parameters=params, timescale=("1ps", "1ps"),
                     build_args=["-DSIM", "-g2012"])
        module = os.environ.get("BENCH_MODULE", module)
        results = runner.test(test_module=module, hdl_toplevel=top, test_dir=build, build_dir=build,
                              extra_env={"PYTHONPATH": str(HERE), "EDID_HEX": str(RTL / "edid.hex")})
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
