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
| `rx_rst_ctrl.v` | Recovered-clock resets (drop-out fixes F2/F3, docs/phases/03-dropout-survey.md §7): `lockf` = reset on the supervisor's `cls_valid` instead of the raw MMCM LOCKED (glitches < 1 ms reset nothing), `txsplit` = TX serialisers out of IDELAYCTRL losses, `txresync` (off) = 16-clock TX-only reset after a filtered glitch; all off = the old `reset_sync(~LOCKED \| ~idc_rdy)` |
| `hdmi_diag.v` | Drop-out diagnostics on BSCANE2 USER3 (IR 0x22, 320 bits, sysclk): sticky counters (sink HPD edges + shortest level, qualified changes, source HPD drops by cause, repeater blanks + longest, lane unlocks, LOCKED lows + longest, RX/TX resets, msys/IDELAYCTRL losses, BTN0/BTN2), last-event seconds; holds the fix mode bits (`hdmi_status.py --diag / --diag-clear / --modes`) |
| `mmcm_drp.v` | XAPP888 DRP sequencer (read-modify-write of `mmcm_drp.vh` under MMCM reset) |
| `hdmi_repeater.v` | Phase 3 symbol-level repeater (blanking control tokens until locked) |
| `edid_i2c.v` | DDC slave, 256-byte EDID from `edid.hex`; `EXT = 1`: bytes from `edid_proxy` while it serves a proxied EDID (the ROM is the fallback) |
| `edid_proxy.v` | EDID proxy (Phase 3 option; in `hdmi_passthrough_top` via `EDID_PROXY = 1`): reads the monitor's EDID on HDMI OUT's DDC, filters it to what the design supports, serves it through `edid_i2c`; falls back to `edid.hex` (see below) |
| `ddc_master.v` | I2C master for `edid_proxy`: START/STOP/byte commands, 100 kHz standard mode, clock stretching, stretch timeout |
| `frame_crc.v` | Capture-tap consumer: CRC-32 of each frame's pixels, islands per frame |
| `hdmi_gp0_status.v` | Bring-up status words for builds without the JTAG chains (`hdmi_rx_board` `STATUS_GP0`): lock, mode and error flags, read through the capture engine's GP0 registers (docs/capture-interface.md "HDMI_ST") |
| `hdmi_island_dec.v` | Phase 4 capture-tap consumer: data-island decoder = `hdmi_pkt_ecc` + `hdmi_pkt_parse` |
| `hdmi_pkt_ecc.v` | Packet framing (32 characters; ch0 bit 3 start marker required on an island's first character, optional on later packets; framing errors = genuine violations) and BCH(32,24)/(64,56) correction: one bit corrected, two detected; counters |
| `hdmi_pkt_parse.v` | Audio Sample Packets (2-ch: L/R 24-bit + B/V/U/C/parity flags, channel status blocks), ACR (N, CTS, fs from `ref_khz`), AVI / Audio InfoFrames (bytes + checksum), null/other counters |
| `hdmi_audio.v` | Phase 4 audio subsystem on the tap: decoder, PTS, FIFO, capture RAM, JTAG USER2 register (status snapshots, ctrl, bulk readout) |
| `pts90k.v` | Shared 90 kHz PTS counter, 33 bits, fractional accumulator (125 MHz x 9 / 12500, no drift), Gray output |
| `pts_sync.v` | PTS into another clock domain (2-flop Gray sync, Gray -> binary) |
| `cdc_hold.v` | Quasi-static multi-bit value across domains (hold register + toggle), e.g. TMDS kHz -> pixel clock |
| `aud_cdc.v` | Decoded samples pixel clock -> sysclk: 32-entry distributed-RAM async FIFO, fs_code + break marker per sample; pointer resync during the RX reset (entries skipped then counted apart from overflow drops) |
| `aud_fifo.v` | Audio FIFO: 64-bit words, a header (PTS, seq, fs, B, discontinuity, dropped) before every 192-sample block; never back-pressures; async Gray-pointer BRAM FIFO, FWFT read stream for Phase 5 |
| `aud_capture.v` | D3 check: drains the FIFO stream (or holds it), captures 2^14 words (32 RAMB36, 8 banks) on request |
| `aud_jtag.v` | JTAG DR: status (1536 bits) then capture words from a given address, ctrl = last 32 bits shifted in |
| `gen_tables.py` | Writes `tone_1k.hex`, `edid.hex`, `tmds_tables.vh` (valid-code ROMs) and `mmcm_drp.vh` (DRP values per class) |
| `xil/` | Thin wrappers: OSERDESE2/ISERDESE2 pairs, IDELAYE2, IDELAYCTRL, MMCME2_ADV, BUFG, IBUFDS(_DIFF_OUT), OBUFDS, IOBUF, BSCANE2 (`xil_bscan`: status/ctrl DR; `xil_bscan_port`: raw TAP signals) |
| `top/` | Board tops: `hdmi_tx_top` (+`_720p`), `hdmi_rx_top`, `hdmi_passthrough_top` (both on `hdmi_rx_board.v`, 15-240 MHz input; the passthrough top has `AUDIO = 1`: `hdmi_audio` on the tap, design code 4, and `EDID_PROXY = 1`: `edid_proxy` on HDMI OUT's DDC, status in USER1 bits 544-575, ctrl bit 3 = re-read). Source HPD: low 1 s after configuration, 200 ms drops on BTN2 / JTAG / sink HPD change / `edid_proxy.replug`, held low while `edid_proxy.hold`. Sink HPD changes count only after 99 ms stable (`HPD_QUAL`, mode bit `hpdq`), also for `edid_proxy`. Every `hdmi_rx_board` top (mode A too) has `hdmi_diag` on USER3 and `FIX_MODES` = hpdq, lockf, txsplit on at configuration |
| `spike/spike_top.v` | Phase 0 primitive spike (P&R/bitstream check of every primitive used) |
| `spike/mmcm_probe_top.v` | MMCMs in RX classes C/D, for `sim/hdmi/check_mmcm_drp.py` |
| `../ps7/` | PS7 + M_AXI_GP0 register block (`ps7_gp0.v`, `ps7_regs.v`) and `top/ps7_gate_top.v` (from audio-mechanic; `jtag/bringup.sh gate`) |
| `build.sh` | yosys -> nextpnr-xilinx -> fasm2frames -> xc7frames2bit; `build/hdmi/<top>/<top>.bit` (also builds `rtl/ps7` tops; `make bits` builds all) |

Pins: `constraints/pynq_z1_hdmi.xdc`. Benches: `sim/hdmi/` (`sim/hdmi/run.py`).
JTAG status/control of the RX designs: `sw/jtag/hdmi_status.py` (USER1;
Phase 4 audio status and PCM capture readout on USER2).
Results and hardware procedures: `docs/phases/01-results.md`,
`02-results.md`, `03-results.md`, `04-results.md`.

`hdmi_island_dec`: inputs `tap_isl`, `tap_isl_start`, `tap_isl_nib` from
`hdmi_rx_core` in the recovered pixel clock domain, and `ref_khz` (TMDS clock
in kHz from `rx_clock_ctrl.tmds_khz`, crossed by `cdc_hold`). Outputs: a
sample stream (`aud_valid`, `aud_l`, `aud_r`, `aud_flags`: B, V/U/C/parity
error per channel, flat, uncorrectable ECC), `cs_l`/`cs_r` channel status
blocks, `acr_n`/`acr_cts`/`fs_hz`/`fs_code`, `avi_*`/`aif_*` InfoFrame bytes,
and 16-bit saturating counters (`clr` clears them).

`hdmi_audio` (in `hdmi_passthrough_top` via `hdmi_rx_board #(.AUDIO(1))`)
hangs off the tap only; nothing flows back into the repeater path. Clock
domains and crossings:

| Domain | Logic | Crossing |
|---|---|---|
| recovered pixel clock | tap registers, decoder, `aud_cdc` write side, pixel-domain snapshot | PTS in by Gray code (`pts_sync`, status only); TMDS kHz in by `cdc_hold`; samples out by `aud_cdc` (Gray pointers) |
| sysclk 125 MHz | `pts90k`, `aud_fifo` (block building and read side), `aud_capture`, system-domain snapshot | JTAG ctrl in by toggle + `sync_bits` (ctrl stable until the next Update-DR) |
| TCK (BSCANE2 USER2) | `aud_jtag`, capture RAM read port | captures snapshots that only change on a SNAP command |

The audio FIFO's read side (`m_valid`/`m_data`/`m_ready`, any clock) is
the interface for Phase 5's AXI writer: one 64-bit word per beat, a header
word (bit 63 set) before each block, see `aud_fifo.v` for the format. FIFO
write-pointer state is never reset, so an RX clock loss cannot corrupt it;
RX resets only cut the current block (next header: discontinuity flag).
`hdmi_rx_core` feeds `rx_decode` from a registered copy of the deskewed
symbols (tap side only; the repeater takes `s0..s2` directly).

```bash
source pynq/env.sh
sim/hdmi/run.py                          # all cocotb benches
rtl/hdmi/build.sh hdmi_tx_top            # Phase 1, 1080p60
rtl/hdmi/build.sh hdmi_passthrough_top   # Phase 3/4, 15-240 MHz input, with audio capture
```

openXC7 note: the pinned nextpnr-xilinx binds a slave ISERDESE2 by its D
input and rejects one with D unconnected, so `xil_iserdes10` drives the
slave's D (ignored by a 1:10 slave) from the N leg of an
`IBUFDS_DIFF_OUT`, which puts it in the N-side ILOGIC where it belongs.
Unused ISERDESE2 inputs (`CLKDIVP`, `DDLY`/`D`, `OFB`, `DYNCLK*`) must be
left unconnected rather than tied to 0, or routing fails.

## EDID proxy (`edid_proxy.v`, Phase 3 option)

Instantiated in `hdmi_rx_board.v` when `EDID_PROXY = 1` (`hdmi_passthrough_top`;
`hdmi_rx_top` keeps the ROM): SCL/SDA on M17/M18 through `xil_iobuf_od`
(XDC `PULLUP true` as a backup to the board's pull-ups), `hold` ANDed into
the source HPD, `replug` ORed into the 200 ms drop, `rescan` = USER1 ctrl
bit 3 (`hdmi_status.py --edid-rescan`), `status` in USER1 bits 544-575
(decoded by `hdmi_status.py`, "EDID proxy:" line). The reference for its output is
`sim/hdmi/edid_tools.py` `proxy_model` (bit-exact; the bench compares).

- **When it reads:** after reset, on every debounced (20 ms) change of the
  HDMI OUT HPD level (either polarity: an unplugged monitor simply NAKs),
  and on `rescan`. Up to 3 attempts 100 ms apart, then the fallback.
- **How:** `ddc_master`, open drain on M17/M18, 100 kHz (SCL 5 us low / 5 us
  high), clock stretching (10 ms timeout). Block 0 (after a 9-clock bus
  clear), then extension blocks 1..min(N, 3) until the first CEA-861 block;
  one transaction per block (`[S 60 seg] S A0 off Sr A1` + 128 bytes + P),
  E-DDC segment pointer for blocks >= 2. About 12 ms per block: ~25 ms for a
  base + CEA EDID, ~50 ms with three extensions.
- **Fallback to `edid.hex`:** no monitor (NAK), SCL stretched > 10 ms, base
  or extension checksum wrong, header or version (1.x) wrong, CEA block
  unparseable (`d` 1-3 or > 127, a data block running past `d`).
- **Filter:** video <= 1920x1080, progressive, 15-148.5 MHz, <= 60 Hz
  (DTDs by their fields, VICs by a table, standard timings by size/aspect/
  rate); unsupported preferred DTD -> the best supported DTD (largest H,
  then V, then pixel clock; its old slot becomes a dummy descriptor), else
  a builtin 1080p60 / 720p60 / 640x480 DTD chosen from the SVDs and
  standard timings; RGB 8-bit only (CEA YCbCr flags, HDMI VSDB deep colour
  and Y444 cleared, EDID 1.4 colour depth 8 bpc and RGB-only feature bits;
  4:2:0 blocks and the HF-VSDB dropped); max TMDS 165 MHz (VSDB), max pixel
  clock 150 MHz and no CVT/GTF2 data (range limits); audio: one LPCM 2-ch
  SAD (32/44.1/48 kHz, sizes as the monitor gives, plus basic audio),
  speakers FL/FR, compressed formats dropped; VCDB with QS = 1 (added when
  missing and there is room); HDMI_Video_present cleared (no HDMI VICs/3D);
  other data blocks dropped; name and other descriptors unchanged;
  extension count 1 (CEA) or 0; checksums recomputed.
- **Memory:** `raw` and the work buffer 256 x 8 each (distributed RAM; `raw`
  read through a register, the filter FSM stalls one clock per read address),
  `serve` 2 x 256 x 8 (one RAMB18) read by `edid_i2c`. The result goes
  into the inactive half; the served EDID switches (bank flip, or to/from
  the ROM) only while the source HPD is low and `edid_i2c` is idle (a
  transaction with no byte read for 50 ms counts as stuck), and
  only if the content changed (Fletcher-32), so the source never reads a
  half-written EDID.
- **HPD interface:** `hold` is high from the trigger until the new EDID is
  in place: AND it into the source HPD so the source sees HPD low for the
  whole read. `replug` pulses (every 1 s) while a change waits with the
  source HPD high; OR it into the 200 ms HPD-drop trigger.
- **Status** (`status[31:0]`): [3:0] last result (0 ok, 1 NAK, 2 timeout,
  3 base checksum, 4 header, 5 extension checksum, 6 CEA unparseable,
  15 none yet), [4] serving the proxied EDID, [5] bank, [6] hold, [7] sink
  HPD (debounced), [8] preferred DTD replaced by another of the monitor's,
  [9] by a builtin one, [10] CEA block used, [13:11] extension count
  (saturated at 7), [15:14] attempts - 1, [23:16] acquisitions,
  [31:24] served-EDID changes.
- **Size** (yosys `synth_xilinx`, synthesis only, `edid_proxy` +
  `ddc_master`): 1036 LUT, 702 FF, 1 RAMB18, 16 RAM256X1S, 109 CARRY4.

```bash
# synthesis-only resource check of the proxy
mkdir -p build/hdmi/edid_proxy_synth && cd build/hdmi/edid_proxy_synth && \
yosys -p "read_verilog -sv ../../../rtl/hdmi/edid_proxy.v ../../../rtl/hdmi/ddc_master.v; \
  synth_xilinx -flatten -abc9 -arch xc7 -top edid_proxy; check -assert; stat"
```
