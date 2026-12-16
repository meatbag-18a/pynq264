# sim/hdmi: cocotb benches for the HDMI RTL (Phases 1-4)

Icarus Verilog 12 + cocotb 2.1 (pinned in `pynq/`). `run.py [bench...]`;
builds in `build/hdmi/cocotb/<bench>/`.

| Bench | Toplevel | Test | Time |
|---|---|---|---|
| `tmds_encode` | `tb/tmds_encode_tb.v` | `test_tmds.py`: encoder vs model, classifier over all codes | seconds |
| `hdmi_tx_core` | `hdmi_tx_core` (SIM_SMALL) | `test_tx_core.py`: model sink decodes 70 frames, packets, audio | ~20 s |
| `oserdes` | `tb/oserdes_tb.v` | `test_oserdes.py`: LSB-first serial order | seconds |
| `rx_chain` | `tb/rx_chain_tb.v` | `test_rx_chain.py`: skewed/jittery lanes, eye scan, deskew, bit-exact, decode, re-scan | ~2 min |
| `repeater` | `tb/repeater_tb.v` | `test_repeater.py`: Phase 3 serial in -> serial out bit-exact, cut/re-lock; `lock_glitch`: with `rx_rst_ctrl` `lockf`/`txsplit` RX MMCM LOCKED glitches of 2 ns and 1 us reset nothing (s_valid stays, output bit-exact across them), with the old reset the glitch resets the receiver | ~3 min |
| `rx_rst_ctrl` | `tb/rx_rst_ctrl_tb.v` | `test_rx_rst_ctrl.py`: modes 0 = the old reset (2 ns LOCKED glitch or IDELAYCTRL loss resets RX and TX, release after 16 clocks); `lockf`: 2 ns / 1 us / 0.9 ms glitches reset nothing and show on `lk_low`, `cls_valid` low asserts both at once; `txsplit`: IDELAYCTRL loss resets RX only; `txresync`: one TX-only reset per filtered glitch, none on a supervisor reset | ~25 s |
| `hdmi_diag` | `tb/hdmi_diag_tb.v` (BSCANE2 stand-in) | `test_hdmi_diag.py`: every counter, saturation, the 16 us widths, shortest HPD level, time stamps, clear; mode bits change only on ctrl bit 1; read with `sw/jtag/hdmi_status.py`'s DIAG_FIELDS | ~10 s |
| `edid_i2c` | `edid_i2c` | `test_edid.py`: E-DDC reads of the whole EDID | ~15 s |
| `edid_proxy` | `tb/edid_proxy_tb.v` | `test_edid_proxy.py`: monitor model on the HDMI OUT DDC -> `edid_proxy` -> `edid_i2c` (EXT) -> source-side read on HDMI IN. 1080p monitor, 4K TV (DisplayID + two CEA blocks: segment pointer; clock stretching), DVI-only EDID 1.4, 720p TV: served EDID == `edid_tools.proxy_model` and passes `edid_tools.check`; no monitor, bad checksum (3 attempts), bad header, unparseable CEA: exactly `edid.hex`; hot-plug sequence with `hold` (source HPD low until the new EDID is in place); re-read of the same monitor: no change; replug-only path; the source reading during a change never gets a torn EDID; served EDID never switches while the source HPD is high or a read is in progress | ~4 min |
| `rx_clock_ctrl` | `tb/rx_clock_ctrl_tb.v` | `test_rx_clock_ctrl.py`: clock classes 25-148.5 MHz, DRP reprogramming against a Python MMCM (register file + lock model), kept bits, lock loss, no clock | ~20 s |
| `island_dec` | `hdmi_island_dec` | `test_island_dec.py`: nibble streams from `packet_nibbles`; audio/ACR/InfoFrames/null/other exact; single-bit errors in all 32 header / 64 subpacket positions corrected; double-bit errors detected, packets dropped or marked; parity, checksum, framing, B-flag errors; fs estimate; `real_source_islands`: islands of 1-18 packets (audio, ACR, null, GCP, InfoFrames) marked only on their first character, as the AMD source does: no framing error, `cnt_nomark` exact, genuine violations still counted; counters survive `rst` | ~5 s |
| `island_e2e` | `tb/island_tb.v` | `test_island_e2e.py`: `hdmi_tx_core` -> lanes -> `hdmi_rx_core` + repeater -> `hdmi_island_dec`: tone samples from `tone_1k.hex` in order, B flags, channel status block, AVI/AIF bytes, N/CTS, 48 kHz, no errors | ~1.5 min |
| `pts` | `tb/pts_tb.v` | `test_pts.py`: `pts90k` count = floor(N x 9 / 12500) exactly at checkpoints over 1.5M sysclk edges (12 ms; also run once over 40 ms: zero drift), wrap at 2^33, Gray register one bit per step, `pts_sync` at 148.5 and 15 MHz: always old/new value, monotonic, lag <= 4 clocks | ~4 min |
| `aud_fifo` | `aud_fifo` | `test_aud_fifo.py`: block headers (PTS of first sample, seq, B, fs), block break on fs change and write reset; overflow with the reader stalled: drops counted, everything else delivered in order, discontinuity + dropped count in the next header; flush | ~10 s |
| `aud_cdc` | `aud_cdc` | `test_aud_cdc.py`: pixel -> sysclk sample FIFO alone: bursts of 1-4 samples per packet over ~60 pointer wraps each at 25.2 / 74.25 / 148.5 / 250 MHz, no drop, order, break marker; 8 clock changes (reset, clock stopped 20 us, new rate), 4 with corrupted write pointers: resynchronised, nothing stale delivered, `skip` counts the skipped entries, `ovf` 0 | ~1.5 min |
| `audio_e2e` | `tb/audio_tb.v` | `test_audio_e2e.py`: `hdmi_tx_core` -> lanes -> `hdmi_rx_core` + repeater -> `hdmi_audio`, read over a BSCANE2 USER2 model with `sw/jtag/audcap.py`: arm, capture 256 words, bulk readout; tone samples exact and in order, headers/seq/PTS spacing, status fields (fs, N/CTS, AVI/AIF/CS, PTS, counters 0); `mode_change_recovers_audio`: two mode changes mid-stream (RX reset, pixel clock stopped 20 us, 148.5 -> 74.25 -> 148.5 MHz, new TMDS kHz): audio back by itself, fs from the new clock, consecutive tone samples after a discontinuity header, no errors or drops, counters span the resets | ~9 min |
| `ps7_regs` | `rtl/ps7/ps7_regs.v` | `test_ps7_regs.py`: GP0 register block (AXI3 single beats, strobes, bursts) | seconds |
| `gp0_status` | `hdmi_gp0_status` | `test_gp0_status.py`: bring-up status words (mode A): every field's position, the sticky error flag set by one clock of `err_any`, cleared by BTN1, RX reset and the register-write toggle, kept when error and clear coincide. Read back through the registers in `sim/capture` (`cap_status`, `capture_e2e`) | seconds |
| `hpd_seq` | `tb/hpd_seq_tb.v` | `test_hpd_seq.py`: source HPD sequencing (`rtl/hdmi/hpd_seq.vh`, four copies): 1 s low after configuration, 200 ms drops, hold, autokick, cold/reload source model; with `HPDQ` the sink change drops 99 ms later; `sink_glitches`: sink HPD pulses of 1 clock / 10 ms / 98 ms drop nothing, 100 ms and a lasting change drop once (`BENCH_PARAMS='{"HPDQ": 0}'` fails it) | ~10 s |

`lane_align_eq.sh [first_seed [count]]` (not a cocotb bench; Icarus, ~2-4 min per seed):
`tb/lane_align_eq_tb.v` runs `rx_lane_align` (eye map in LUT-RAM) and `tb/rx_lane_align_ref.v`
(the previous flop-array version, 73bb940) side by side on the same stream, each through its
own IDELAY tap, and compares every output every clock: reset during the first scan, lock,
`rescan`, a bit slip (the lock monitor rescans), relock, a narrower eye. Default seeds 1-8.

`check_mmcm_drp.py FASM CLASS ...`: compares the DRP table with the MMCM bits nextpnr wrote
into a bitstream (all four classes match: `hdmi_rx_top` = A, `mmcm_probe_top` = C and D).

- `hdmi_model.py`: reference models written from the DVI/HDMI specs (TMDS
  encoder/decoder, TERC4, BCH by polynomial division, a sink that splits
  periods and parses packets), `packet_nibbles` (packet encoder for the
  island decoder bench). Self-checks run on import.
- `models/`: behavioural stand-ins for the Xilinx primitives (no unisims).
- `edid_tools.py` (stdlib only): EDID builders and the bench's monitor
  EDIDs, `proxy_model` (bit-exact reference of `edid_proxy`), `check`
  (property checker of a served EDID). Also a CLI for EDIDs read on the
  PC: `edid_tools.py check|model|dump FILE.bin`.
- `ddc_models.py`: cocotb DDC models: an E-DDC EEPROM monitor (segment
  pointer, optional clock stretching) and a source-side I2C master.
- `tb/serial_line.v`: lane skew + jitter window.
- `test_rx_debug.py`: eye-map dump (`BENCH_MODULE=test_rx_debug run.py rx_chain`).
