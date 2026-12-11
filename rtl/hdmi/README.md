# rtl/hdmi: HDMI transmit, receive, passthrough (Phases 1-3) and data-island decode (Phase 4)

Verilog-2005 (the tops use SystemVerilog `.*` port connections, which
yosys reads with `-sv`). Xilinx primitives only in `xil/`.

| File | What |
|---|---|
| `tmds_fn.vh` | TMDS q_m, control tokens, TERC4 table, guard bands, symbol-kind codes |
| `tmds_encode.v` | One channel: DVI 8b/10b with running disparity, control, TERC4, guard bands; 2-clock latency |
| `tmds_classify.v` | Combinational decode/classification of a 10-bit symbol (control, TERC4, valid video, invalid) |
| `video_timing.v` | CEA-861 progressive raster counters, DE/HS/VS |
| `test_pattern.v` | Colour bars, grey ramp, moving 64x64 box |
| `audio_tone.v` | 1 kHz / 48 kHz sine from `tone_1k.hex`, fractional-accumulator sample clock |
| `hdmi_packet.v` | Data-island packet serialiser with on-the-fly BCH parity |
| `hdmi_tx_core.v` | Phase 1 source: timing + pattern + tone + islands (AVI, Audio InfoFrame, ACR, audio samples) + 3 encoders |
| `hdmi_tx_phy.v` | 3 data lanes + clock lane: OSERDESE2 10:1 -> TMDS_33 |
| `rx_lane_align.v` | Gearbox (all 10 bit offsets in parallel) + IDELAY eye scan/centring per lane |
| `rx_deskew.v` | Lane-to-lane deskew on control->data transitions |
| `rx_decode.v` | Period detection (preambles, guard bands), pixels, TERC4 nibbles, invalid/disparity strobes |
| `rx_mode_detect.v` | H/V totals and active sizes, polarities, interlace |
| `hdmi_rx_core.v` | 3 aligners + deskew + decode + mode detect + error counters |
| `hdmi_rx_phy.v` | TMDS clock -> MMCM (x5/x1, DRP-reprogrammable), 3 x IDELAYE2 + ISERDESE2 1:10, raw-clock /16 toggle |
| `rx_clock_ctrl.v` | RX clock supervisor: measures the TMDS clock, picks the MMCM class (15-240 MHz in 4 classes), reprograms, resets until locked |
| `mmcm_drp.v` | XAPP888 DRP sequencer (read-modify-write of `mmcm_drp.vh` under MMCM reset) |
| `hdmi_repeater.v` | Phase 3 symbol-level repeater (blanking control tokens until locked) |
| `edid_i2c.v` | DDC slave, 256-byte EDID from `edid.hex` |
| `frame_crc.v` | Capture-tap consumer: CRC-32 of each frame's pixels, islands per frame |
| `hdmi_island_dec.v` | Phase 4 capture-tap consumer: data-island decoder = `hdmi_pkt_ecc` + `hdmi_pkt_parse` (the module to integrate) |
| `hdmi_pkt_ecc.v` | Packet framing (32 characters, ch0 bit 3 start marker, framing errors) and BCH(32,24)/(64,56) correction: one bit corrected, two detected; counters |
| `hdmi_pkt_parse.v` | Audio Sample Packets (2-ch: L/R 24-bit + B/V/U/C/parity flags, channel status blocks), ACR (N, CTS, fs from `ref_khz`), AVI / Audio InfoFrames (bytes + checksum), null/other counters |
| `gen_tables.py` | Writes `tone_1k.hex`, `edid.hex`, `tmds_tables.vh` (valid-code ROMs) and `mmcm_drp.vh` (DRP values per class) |
| `xil/` | Thin wrappers: OSERDESE2/ISERDESE2 pairs, IDELAYE2, IDELAYCTRL, MMCME2_ADV, BUFG, IBUFDS(_DIFF_OUT), OBUFDS, IOBUF, BSCANE2 |
| `top/` | Board tops: `hdmi_tx_top` (+`_720p`), `hdmi_rx_top`, `hdmi_passthrough_top` (both on `hdmi_rx_board.v`, 15-240 MHz input) |
| `spike/spike_top.v` | Phase 0 primitive spike (P&R/bitstream check of every primitive used) |
| `spike/mmcm_probe_top.v` | MMCMs in RX classes C/D, for `sim/hdmi/check_mmcm_drp.py` |
| `../ps7/` | PS7 + M_AXI_GP0 register block (`ps7_gp0.v`, `ps7_regs.v`) and `top/ps7_gate_top.v` (from audio-mechanic; `jtag/bringup.sh gate`) |
| `build.sh` | yosys -> nextpnr-xilinx -> fasm2frames -> xc7frames2bit; `build/hdmi/<top>/<top>.bit` (also builds `rtl/ps7` tops; `make bits` builds all) |

Pins: `constraints/pynq_z1_hdmi.xdc`. Benches: `sim/hdmi/` (`sim/hdmi/run.py`).
JTAG status/control of the RX designs: `sw/jtag/hdmi_status.py`.
Results and hardware procedures: `docs/phases/01-results.md`,
`02-results.md`, `03-results.md`, `04-results.md`.

`hdmi_island_dec` (not yet in a top): inputs `tap_isl`, `tap_isl_start`,
`tap_isl_nib` from `hdmi_rx_core` in the recovered pixel clock domain, and
`ref_khz` (TMDS clock in kHz, e.g. `rx_clock_ctrl.tmds_khz`, held/synchronised
by the top). Outputs: a sample stream (`aud_valid`, `aud_l`, `aud_r`,
`aud_flags`: B, V/U/C/parity error per channel, flat, uncorrectable ECC),
`cs_l`/`cs_r` channel status blocks, `acr_n`/`acr_cts`/`fs_hz`/`fs_code`,
`avi_*`/`aif_*` InfoFrame bytes, and 16-bit saturating counters (`clr`
clears them). Nothing feeds back into the repeater path.

```bash
source pynq/env.sh
sim/hdmi/run.py                          # all cocotb benches (~5-8 min)
rtl/hdmi/build.sh hdmi_tx_top            # Phase 1, 1080p60
rtl/hdmi/build.sh hdmi_passthrough_top   # Phase 3, 1080p50/60 input
```

openXC7 note: the pinned nextpnr-xilinx binds a slave ISERDESE2 by its D
input and rejects one with D unconnected, so `xil_iserdes10` drives the
slave's D (ignored by a 1:10 slave) from the N leg of an
`IBUFDS_DIFF_OUT`, which puts it in the N-side ILOGIC where it belongs.
Unused ISERDESE2 inputs (`CLKDIVP`, `DDLY`/`D`, `OFB`, `DYNCLK*`) must be
left unconnected rather than tied to 0, or routing fails.
