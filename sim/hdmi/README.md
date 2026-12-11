# sim/hdmi: cocotb benches for the HDMI RTL (Phases 1-4)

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
| `rx_clock_ctrl` | `tb/rx_clock_ctrl_tb.v` | `test_rx_clock_ctrl.py`: clock classes 25-148.5 MHz, DRP reprogramming against a Python MMCM (register file + lock model), kept bits, lock loss, no clock | ~20 s |
| `island_dec` | `hdmi_island_dec` | `test_island_dec.py`: nibble streams from `packet_nibbles`; audio/ACR/InfoFrames/null/other exact; single-bit errors in all 32 header / 64 subpacket positions corrected; double-bit errors detected, packets dropped or marked; parity, checksum, framing, B-flag errors; fs estimate | ~5 s |
| `island_e2e` | `tb/island_tb.v` | `test_island_e2e.py`: `hdmi_tx_core` -> lanes -> `hdmi_rx_core` + repeater -> `hdmi_island_dec`: tone samples from `tone_1k.hex` in order, B flags, channel status block, AVI/AIF bytes, N/CTS, 48 kHz, no errors | ~1.5 min |
| `pts` | `tb/pts_tb.v` | `test_pts.py`: `pts90k` count = floor(N x 9 / 12500) exactly at checkpoints over 1.5M sysclk edges (12 ms; also run once over 40 ms: zero drift), wrap at 2^33, Gray register one bit per step, `pts_sync` at 148.5 and 15 MHz: always old/new value, monotonic, lag <= 4 clocks | ~4 min |
| `aud_fifo` | `aud_fifo` | `test_aud_fifo.py`: block headers (PTS of first sample, seq, B, fs), block break on fs change and write reset; overflow with the reader stalled: drops counted, everything else delivered in order, discontinuity + dropped count in the next header; flush | ~10 s |
| `audio_e2e` | `tb/audio_tb.v` | `test_audio_e2e.py`: `hdmi_tx_core` -> lanes -> `hdmi_rx_core` + repeater -> `hdmi_audio`, read over a BSCANE2 USER2 model with `sw/jtag/audcap.py`: arm, capture 256 words, bulk readout; tone samples exact and in order, headers/seq/PTS spacing, status fields (fs, N/CTS, AVI/AIF/CS, PTS, counters 0) | ~2 min |
| `ps7_regs` | `rtl/ps7/ps7_regs.v` | `test_ps7_regs.py`: GP0 register block (AXI3 single beats, strobes, bursts) | seconds |

`check_mmcm_drp.py FASM CLASS ...`: compares the DRP table with the MMCM bits nextpnr wrote
into a bitstream (all four classes match: `hdmi_rx_top` = A, `mmcm_probe_top` = C and D).

- `hdmi_model.py`: reference models written from the DVI/HDMI specs (TMDS
  encoder/decoder, TERC4, BCH by polynomial division, a sink that splits
  periods and parses packets), `packet_nibbles` (packet encoder for the
  island decoder bench). Self-checks run on import.
- `models/`: behavioural stand-ins for the Xilinx primitives (no unisims).
- `tb/serial_line.v`: lane skew + jitter window.
- `test_rx_debug.py`: eye-map dump (`BENCH_MODULE=test_rx_debug run.py rx_chain`).
