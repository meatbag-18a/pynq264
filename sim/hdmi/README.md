# sim/hdmi: cocotb benches for the HDMI RTL (Phases 1-3)

Icarus Verilog 12 + cocotb 2.1 (pinned in `pynq/`). `run.py [bench...]`;
builds in `build/hdmi/cocotb/<bench>/`.

| Bench | Toplevel | Test | Time |
|---|---|---|---|
| `tmds_encode` | `tb/tmds_encode_tb.v` | `test_tmds.py`: encoder vs model, classifier over all codes | seconds |
| `hdmi_tx_core` | `hdmi_tx_core` (SIM_SMALL) | `test_tx_core.py`: model sink decodes 70 frames, packets, audio | ~20 s |
| `oserdes` | `tb/oserdes_tb.v` | `test_oserdes.py`: LSB-first serial order | seconds |
| `rx_chain` | `tb/rx_chain_tb.v` | `test_rx_chain.py`: skewed/jittery lanes, eye scan, deskew, bit-exact, decode, re-scan | ~2 min |
| `repeater` | `tb/repeater_tb.v` | `test_repeater.py`: Phase 3 serial in -> serial out bit-exact, cut/re-lock | ~2 min |
| `edid_i2c` | `edid_i2c` | `test_edid.py`: E-DDC reads of the whole EDID | ~15 s |

- `hdmi_model.py`: reference models written from the DVI/HDMI specs (TMDS
  encoder/decoder, TERC4, BCH by polynomial division, a sink that splits
  periods and parses packets). Self-checks run on import.
- `models/`: behavioural stand-ins for the Xilinx primitives (no unisims).
- `tb/serial_line.v`: lane skew + jitter window.
- `test_rx_debug.py`: eye-map dump (`BENCH_MODULE=test_rx_debug run.py rx_chain`).
