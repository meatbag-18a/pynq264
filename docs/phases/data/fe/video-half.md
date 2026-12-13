# Mode A front end, video half (`rtl/fe/`, `fe_video`): section draft for 07-results

Written 2026-12-12. Simulation and yosys only: nothing here was placed, routed or run on
the board. Contract: [docs/frontend-interface.md](../../../frontend-interface.md).

## What was built

`fe_video` listens on the capture tap of `hdmi_rx_board` (it has no output towards the
HDMI side) and writes the frames to encode into three input buffers in DDR, MB-tiled as
docs/h264-core.md D8 / §4.1, then hands them to the encoder half.

| module | clock | function |
|---|---|---|
| `fe_frame` | pixel | frame selection (mode supported and stable, input format, frame-rate rule), PTS, markers, line / frame checks |
| `fe_csc` (+ `fe_mac`) | pixel | YCbCr 4:2:2 unpack and chroma interpolation, 3 × 3 matrix in 9 multiply-adds, clamp |
| `fe_ds` | pixel | column padding to multiples of 16, 4:2:0 by 2 × 2 mean (1024 × 18 line buffer) |
| `fe_pack` | pixel | 64-bit beats, frame header and terminators for the two FIFOs |
| `fe_afifo` × 2 | pixel → FCLK0 | dual-clock FIFOs, 512 × 67 (luma, chroma) |
| `fe_inwr` | FCLK0 | tiled addresses, row padding, AXI3 write master, 3 buffers, hand-off / release / drop |
| `fe_video` | both | top; synchronisers (`sync_bits`, `pts_sync` from rtl/hdmi), video-reset stretch, `fe_err` |

Generated: `rtl/fe/fe_csc_coef.vh` from `rtl/fe/gen_csc.py` (`--check` verifies it).

### Ports of `fe_video`

| port | dir | width | clock | meaning |
|---|---|---:|---|---|
| `vid_clk`, `vid_rst` | in | 1 | – | recovered pixel clock and its reset (asynchronous assertion allowed) |
| `vid_tap` | in | 28 | pixel | {de, hsync, vsync, hdmi, rgb[23:0]} |
| `vid_mode` | in | 53 | pixel | {interlaced, h_pol, v_pol, v_active, v_total, h_active, h_total} |
| `vid_avi` | in | 21 | pixel | {avi_valid, vic[7:0], yq[1:0], q[1:0], ec[2:0], c[1:0], y[2:0]} (new board output, added by the encoder half) |
| `pts_gray` | in | 33 | any | shared 90 kHz PTS, Gray code; synchronised into the pixel clock here |
| `ps_clk` | in | 1 | – | FCLK0 |
| `fe_enable`, `fe_cfg[31:0]`, `in_base[31:0]`, `axi_cache[3:0]`, `axi_prot[2:0]` | in | | FCLK0 | as the contract; `fe_cfg[0]` output full range, `[1]` every frame |
| `rel_valid`, `rel_buf[1:0]` | in | | FCLK0 | release |
| `frm_valid`, `frm_ready`, `frm_buf[1:0]`, `frm_pts[32:0]`, `frm_mbw[7:0]`, `frm_mbh[7:0]`, `frm_flags[7:0]` | out / in | | FCLK0 | hand-off |
| `drop_pulse`, `fe_err[3:0]` | out | | FCLK0 | as the contract; `fe_err[3]` = internal framing error |
| `hp_awaddr[31:0]`, `hp_awlen[3:0]`, `hp_awcache[3:0]`, `hp_awprot[2:0]`, `hp_awvalid`, `hp_awready`, `hp_wdata[63:0]`, `hp_wstrb[7:0]`, `hp_wlast`, `hp_wvalid`, `hp_wready`, `hp_bresp[1:0]`, `hp_bvalid`, `hp_bready` | | | FCLK0 | AXI3 write master, same subset and names as `cap_audio` (AWSIZE = 3, AWBURST = INCR, one ID: tie off in the PS7 wrapper) |

Parameters: `IN_STRIDE` (4 MiB), `FIFO_AW` (9), `HALVE_BELOW` (2400 ticks), `MAXO` (8
bursts outstanding), `BUG` (bench self-test, 0).

## Decisions taken here (implementation level)

- **Frame-rate rule.** The frame period is measured between vsync edges with the 90 kHz
  PTS. Under 2400 ticks (faster than 37.5 fps: 50, 59.94, 60 fps, and anything faster,
  which is then also only halved) every second frame is taken; otherwise every frame.
  `fe_cfg[1]` takes every frame.
- **When a frame is captured.** Judged at its first active pixel: mode not interlaced,
  1..1920 × 1..1088, and equal (all of `vid_mode`) to the mode at the previous frame's
  first pixel; input format supported and unchanged; output range unchanged. So the first
  frame after any change is skipped and the next one carries `frm_flags[0]`. During the
  frame every line must have `h_active` pixels and `v_active` lines must arrive before the
  next vsync, else the frame is abandoned (never handed over).
- **Input format from the AVI InfoFrame.** DVI or no InfoFrame: RGB full. RGB: Q = 1
  limited, Q = 2 full, otherwise limited for CE formats (VIC ≥ 2) and full for IT. YCbCr
  4:4:4 and 4:2:2: YQ = 1 full, otherwise limited; BT.601 if C = 1, or C = 3 with EC = 0,
  2, 3, or C = 0 with ≤ 576 lines; otherwise BT.709. BT.601 input is converted to BT.709
  (the full 3 × 3 matrix is there anyway). BT.2020 is treated as BT.709 (not converted).
  Y ≥ 3 (4:2:0): unsupported, `fe_err[2]`.
- **Arithmetic.** 12-bit inputs (8-bit codes << 4; a 4:2:2 source's 12 bits are used in
  full), coefficients with 16 fraction bits (18-bit signed, the DSP48E1 B port), offsets
  with the rounding half, >> 20, clamp to 0..255 in both output ranges (limited-range
  output keeps excursions below 16 / above 235 that the source sends). Coefficients are
  derived with exact fractions from Kr, Kb and the range definitions; for RGB inputs the
  row sums are made exact, so grey gives Cb = Cr = 128 and black / white land on their
  codes. Twelve sets (6 input types × 2 output ranges).
- **4:2:2 input.** The chroma pair is co-sited with the even pixel; the odd pixel gets the
  mean of its pair and the next one (the pair itself at the line end), i.e. linear
  interpolation to 4:4:4 before the matrix.
- **Chroma siting of the 4:2:0 output: centre of the 2 × 2 block** (H.264
  `chroma_sample_loc_type` 1, the MPEG-1 / JPEG siting), because the brief's 2 × 2 mean
  produces exactly that; with the interpolation above this holds for 4:2:2 input too
  (the horizontal mean of the co-sited and the interpolated sample is 3/4 C[k] + 1/4
  C[k+1], the value half a luma pixel to the right). The encoder half should signal it
  in the VUI (`chroma_loc_info_present_flag = 1`, both fields 1); without it a decoder
  assumes type 0 and shows chroma shifted by half a luma pixel horizontally.
- **Padding.** Columns: the last pixel is repeated in the pixel domain (before the chroma
  mean), using up to 15 clocks of horizontal blanking. Rows: the writer repeats the bursts
  of the last luma row and of the last chroma row for the padding rows (no line buffer;
  the extra bursts wait in the FIFOs and drain in the vertical blanking). So padding
  chroma rows repeat the last chroma row. Odd heights: the last row's chroma is the row
  paired with itself.
- **Buffers and errors.** `fe_enable` = 0 frees all three buffers and clears `fe_err`
  (agreed, now in the contract). A frame is handed over only after both FIFO streams ended
  cleanly, the writer's own MB / row counts agree with the header, and every B response
  has arrived as OKAY.

## DDR write rate

Per frame 8,160 MBs × 384 B = 3,133,440 B, as 16-byte luma bursts (2 beats) and 8-byte
chroma bursts (1 beat): for 1920 × 1080, 120 × (1080 + 8) luma and 2 × 120 × (540 + 4)
chroma bursts = **261,120 bursts, 391,680 beats per frame**.

| | bytes/s | bursts/s | beats/s |
|---|---:|---:|---:|
| 30 encoded frames/s, average | 94.0 MB/s | 7.83 M | 11.75 M |
| while a 1080p60 frame arrives (every second frame encoded), averaged over that frame | 188 MB/s | 15.7 M | 23.5 M |
| in an active 1080p60 line with chroma (2200 clocks = 14.8 µs: 120 luma + 240 chroma bursts) | 259 MB/s | 24.3 M | 32.4 M |

At FCLK0 = 100 MHz the last row is one burst per 4.1 clocks and one beat per 3.1 clocks
on average.

Keeping up, in simulation (`sim/fe`, pixel clock 148.5 MHz, FCLK0 100 MHz, 1920-pixel
lines with the CEA 1080p horizontal timing, i.e. the 1080p60 line rate):

- `fe_inwr` alone with entries always available and the DDR model always ready: **3.0
  clocks per 16 pixels of picture** (one luma burst and, averaged, one chroma burst), where
  a 1080p60 source delivers 16 pixels per 10.77 clocks: a factor 3.6 of margin at the line
  rate (a factor 7 for 1080p30).
- `fe_video`, 1920 × 24 (8 padding rows, as 1080 → 1088), DDR always ready: the FIFOs stay
  nearly empty during the picture and peak at 169 (luma) and 112 (chroma) of 511 entries
  while the last line's copies (3,360 1-beat bursts for 1080p) are written.
- The same with 12 padding rows, AWREADY / WREADY low 40 % of the time, B responses up
  to 30 clocks late and a 25-line vertical blanking: peaks 227 / 215 entries, no
  overflow, same bytes (with an 8-line blanking this case overflows the luma FIFO).
- Drain after the last active line against the vertical blanking (bench `drain`:
  `fe_inwr` alone, FIFO entries fed at the real rate of each timing, the mode's width and
  row padding, AWREADY / WREADY low 40 % of the time; drain = last active pixel to the
  hand-off, i.e. all copies written and all B responses in; blanking = last active pixel
  to the next frame's first active pixel):

  | mode | padding rows | drain, B 0-30 clocks | vertical blanking | margin | peak FIFO fill luma / chroma (of 511) |
  |---|---:|---:|---:|---:|---|
  | 1080p60 | 8 | 107 µs (7.2 lines) | 669 µs (45 lines) | 561 µs (84 %) | 221 / 205 |
  | 1080p50 | 8 | 106 µs (6.0 lines) | 805 µs | 699 µs (87 %) | 221 / 206 |
  | 720p60 | 0 | 0.2 µs | 672 µs (30 lines) | 671 µs | 3 / 3 |
  | 576p50 | 0 | 0.2 µs | 1,573 µs (49 lines) | 1,573 µs | 2 / 3 |
  | 480p60 | 0 | 0.4 µs | 1,435 µs (45 lines) | 1,435 µs | 2 / 3 |

  720, 576 and 480 are multiples of 16: no row is repeated and the last row's luma is
  only split into 1-beat bursts. The bench fails if a drain exceeds half the blanking or a
  FIFO reaches 511. A stress setting (B 30-60 clocks late, logged only) shows a different
  limit: with at most 8 bursts outstanding the writer is latency bound at ~6 clocks per
  burst, below the 1080p60 rate already on ordinary rows (luma FIFO fill 951 before the
  last row, i.e. an overflow with the real 511 entries); 1080p50 drains in 220 µs, the
  others in under 6 µs. If the HP port's B latency is that long, `MAXO` (bursts
  outstanding, a parameter) must be raised if the port accepts more.
- Not measured: the real S_AXI_HP port. The design needs it to accept, in an active
  1080p60 line, an address every ~4 clocks and a beat every ~3 clocks with up to 8 bursts
  outstanding; whether the PS7's HP port and DDRC keep that up with 16- and 8-byte writes
  384 B apart is a board question (see "Not verified").

## Verification

`sim/fe/run.py` (cocotb, Icarus), builds in `build/fe/cocotb/`. All DDR contents are
compared byte for byte with the reference model `sim/fe/models/fe_model.py`.

**Reference model** (`sim/fe/check_model.py`):
- Matrix against float64 arithmetic written out from the standards' equations (not through
  the generator's matrix composition): all 12 sets, 601,068 samples each (random, grey
  ramp, range corners). Largest difference 1 LSB, in at most 761 samples of 601,068
  (0.13 %), every one within 0.01 of a rounding tie of the real value; the identity sets
  differ nowhere; grey gives Cb = Cr = 128 and black / white their codes for the RGB sets.
- RGB full → YCbCr BT.709 4:4:4 against ffmpeg / swscale (`accurate_rnd`): largest
  difference 1 LSB (236 of 49,152 samples for full-range output, 339 for limited; swscale
  has 15-bit coefficients).
- 4:2:0, padding and tiling against a plain per-pixel loop; 4:2:2 unpack on ramps.
- No independent reference for: the BT.601 → BT.709 sets beyond the float check, and the
  4:2:2 chroma interpolation beyond the ramp check (it is this document's definition).

**Benches** (46 tests in 9 benches). On the final RTL (`506c105`) all 46 pass: the block
benches `afifo` 6, `csc` 5, `ds` 4, `frame` 5, `pack` 5 in one full run whose RTL of these
blocks is unchanged since; `inwr` 9, `drain` 1, `video_ovf` 1 and `video` 10 re-run on the
final `fe_inwr`:

| bench | DUT | tests | covers |
|---|---|---:|---|
| `afifo` | `fe_afifo` (16 × 16) | 6 | order and loss-free transfer at 148.5 / 25 / 240 MHz against 100 MHz, writer pushing every clock, slow reader, `full` margin, flush on the write-side reset |
| `csc` | `fe_csc` | 5 | all 12 coefficient sets on 4:4:4, the YCbCr sets on 4:2:2; line lengths from 1 pixel, odd lengths, back-to-back lines; range corner values; marker alignment, latency 10, abort mid-line |
| `ds` | `fe_ds` | 4 | column padding and 4:2:0 for 12 sizes (odd widths / heights, 1 pixel, 1920 and 1912 wide), rounding points, markers, blanking shorter than the padding |
| `frame` | `fe_frame` | 5 | rate rule with the real 90 kHz periods (3000, 3003, 3750, 2400, 9000 → every frame; 1500, 1501, 1800, 2399, 750 → every second; `cfg_every`; PTS wrap); AVI decode for 341 field combinations against the model's table; stability, unsupported modes (interlaced, 1921 wide, 1089 high, zero) and 1920 × 1088 accepted; markers, PTS at the first pixel; short / long line, early vsync, missing lines, `disc_set` |
| `pack` | `fe_pack` | 5 | entries of whole frames in both FIFOs; FIFO full at the header, in the data, at the terminator; aborts at 8 points; frame start inside a frame; both FIFOs always carry the same frames, with equal header tags counting per frame |
| `inwr` | `fe_inwr` + DDR model | 9 | tiled layout and row padding for 8 sizes (vpad 0 / 12 / 15, one MB, 120 MBs wide) under AXI stalls; three buffers, drop, release, release of a buffer not held; hand-off queue; abort terminators; 8 kinds of framing error; SLVERR / DECERR incl. on the last burst with late B; disable and video reset mid-frame; throughput; the two FIFOs out of step by a frame in either direction (`fe_err[3]`, nothing written, resynchronised) |
| `drain` | `fe_inwr` + DDR model | 1 | drain after the last active line against the vertical blanking, 5 timings (DDR write rate section) |
| `video` | `fe_video` + mode detector + PTS counter + DDR model + encoder model | 10 | see below |
| `video_ovf` | the same with 32-entry FIFOs | 1 | WREADY low 97 %: overflow, `fe_err[1]`, no damaged frame handed over, recovery, flag cleared by `fe_enable`; short stalls (15 of every 40 µs) that end inside frames: those frames are aborted too, `fe_err` stays 2 (no framing error) |

End-to-end tests (`video`): every handed-over buffer must equal the model's bytes for
exactly one source frame; size, PTS (that of the source frame's first pixel, ± 1 tick) and
flags are checked; the encoder model fails the test if a beat lands in a buffer it holds.
- `rgb_small`: 64 × 48 DVI RGB, every frame.
- `formats_full`, `formats_limited`: ten input formats (RGB limited by Q and by CE default,
  RGB full, YCbCr 4:4:4 / 4:2:2 × BT.709 / BT.601 × limited / full, HDMI without InfoFrame)
  for each output range, sizes 64 × 32, 40 × 27, 48 × 33, 50 × 30, 38 × 21, changing on
  the fly.
- `frame_rate`: fast source halved, slow source and `fe_cfg[1]` every frame, switched on
  the fly.
- `wide_1080_timing`, `wide_backpressure`: 1920 × 24 and 1920 × 20 with the 1080p line
  timing, YCbCr 4:2:2 input (above).
- `buffers_drop_release`: encoder holding all buffers, drops, release, slow encoder.
- `mode_change_and_loss`: early vsync, short line, long first line, resolution switch
  mid-frame and back, video reset mid-frame and right after the last pixel.
- `axi_error_and_disable`: DECERR on one burst; `fe_enable` low / high between and inside
  frames.
- `unsupported`: AVI Y = 3 and a 1936-pixel-wide mode.

One whole frame at 1920 × 1080 was not simulated (2.5 M pixel clocks per frame, several
frames needed for the mode detector); 1920-wide frames of 20 to 30 lines and whole small
frames were.

**Found by the benches while building:** the row counter of `fe_frame` was not restarted
at a frame's first pixel (second and later frames never ended); `fe_inwr` accepted a frame
whose row count disagreed with its header; the model padded chroma rows from the padded
4:4:4 picture while the writer repeats the last chroma row (the model was changed: that
is now the definition); `fe_pack` counted an abort in the frame-start clock as an
overflow. Found by the end-to-end runs: after a disturbed raster `rx_mode_detect` can
report `interlaced` with otherwise equal values at two frames in a row (its vsync-position
test fires once for the disturbance and once for the return), which set `fe_err[2]`;
`fe_frame` now reports an unsupported mode only when it sees it at two judged frames in a
row (three equal modes).

**Broken variants** (`sim/fe/run.py --bugs`; parameter `BUG` of the RTL, 0 in every build):

| BUG | fault | caught by |
|---:|---|---|
| 1 | `fe_csc`: no clamp at 255 | `csc` |
| 2 | `fe_csc`: 4:2:2 odd pixels not interpolated | `csc` |
| 3 | `fe_csc`: second matrix input one clock early | `csc` |
| 4 | `fe_ds`: 2 × 2 mean rounds with + 1 | `ds`; `video` (`rgb_small`) |
| 5 | `fe_ds`: no chroma row for an even last row | `ds` |
| 6 | `fe_pack`: bytes of a luma beat reversed | `pack` |
| 7 | `fe_pack`: a data entry lost to a full FIFO does not abort the frame | `video_ovf` |
| 8 | `fe_afifo`: `full` without margin | `afifo` |
| 9 | `fe_afifo`: no flush on the write-side reset | `afifo` |
| 10 | `fe_inwr`: last row not repeated | `inwr`; `video` (`wide_backpressure`) |
| 11 | `fe_inwr`: Cr at the wrong offset | `inwr`; `video` (`rgb_small`) |
| 12 | `fe_inwr`: hand-off without waiting for the B responses | `inwr` |
| 13 | `fe_inwr`: buffer of an abandoned frame not freed | `inwr` |
| 14 | `fe_inwr`: no `frm_flags[0]` after a drop | `inwr` |
| 15 | `fe_frame`: every frame of a 60 fps source | `frame`; `video` (`frame_rate`) |
| 16 | `fe_frame`: line length not checked | `frame`; `video` (`mode_change_and_loss`) |
| 17 | `fe_frame`: PTS taken at vsync | `frame` |
| 18 | `fe_frame`: RGB default range ignores the VIC | `frame` |
| 19 | `fe_inwr`: header tags of the two FIFOs not compared (`fe_err[3]`) | `inwr` (`fifo_desync`) |

All 24 runs (19 faults, five of them also end to end) failed their bench as required on
the final RTL (the eight `fe_inwr` runs after its last change, the other 16 in a full
`--bugs` run with the other blocks' final RTL). BUG 7 had stopped being caught after the area pass:
with the fault, the frames that lost an entry were still cut by the next frame start,
because the 97 % stall lasted past their end; the short-stall phase of `video_ovf` now
catches it (`fe_err` 10 instead of 2). BUG 17 now means "PTS one tick early".

## Area and depth (yosys only), final

`rtl/fe/syn.sh` (`synth_xilinx -flatten -abc9`, each block alone, as `rtl/top/blk_syn.sh`),
yosys 0.71. Depth = longest combinational path in cells (`ltp` after deleting flip-flops,
RAMs and DSPs; LUT, CARRY4 and MUXF count one each). "First" is the first version (commit
`a9aab49`), "area pass" commit `9e5d020`, "final" commit `506c105`. LUT
counts LUT1-6 only; LUT-RAM is separate (flat: 9 RAM32M for the hand-off queue = 36 LUT
sites, 31 SRL16E = 67 in all). Flat results vary by ~±10 LUT with unrelated small changes
(ABC); per-block numbers are steadier.

| block | LUT first → area pass → final | FF first → area pass → final | RAMB36 eq. | DSP | depth first → area pass → final |
|---|---|---|---|---:|---|
| `fe_frame` | 207 → 141 → 141 | 261 → 233 → 233 | 0 | 0 | 11 → 6 → 6 |
| `fe_csc` | 223 → 110 → 110 | 249 → 376 → 376 | 0 → 0.5 | 9 | 7 → 7 → 7 |
| `fe_ds` | 93 | 113 | 0.5 | 0 | 6 |
| `fe_pack` | 301 → 102 → 106 | 382 → 194 → 196 | 0 | 0 | 5 → 5 → 5 |
| `fe_afifo` (each of two) | 80 → 82 → 77 | 103 → 103 → 93 | 1.0 | 0 | 6 → 6 → 6 |
| `fe_inwr` | 675 → 405 → 403 | 803 → 220 → 231 | 0 | 0 | 12 → 12 → 10 |
| **`fe_video`, flat** | **1,729 → 1,106 → 1,116** | **2,117 → 1,445 → 1,438** | **2.5 → 3.0 → 3.0** | **9** | 12 → 12 → 10 |
| A5 budget (colour converter + input-frame writer, with allowance) | ~860 | ~890 | 2.5 | 9 | |

Depth per clock domain (final; the only combinational paths between blocks are `fe_pack`
↔ FIFO write sides and FIFO read sides ↔ `fe_inwr`, measured by the wrappers in
`syn.sh`):
- pixel clock: `fe_frame` 6, `fe_csc` 7, `fe_ds` 6, `fe_dom_px` (`fe_pack` + both FIFO
  write sides) 8.
- FCLK0: `fe_dom_ps` (both FIFO read sides + `fe_inwr`) 9, flat `fe_video` 10 (was 12):
  the longest path is `vpad` → last-copy compare (`c_rep == vpad / 2`) → step
  multiplexer → 23-bit address adder (5 CARRY4) → register. The two 12-level paths of the
  area pass are gone: `h_mbw - 1` → end-of-line compare (now MB counters count down and
  the end-of-line flag is a register) and `16 · vpad` subtractions as carry chains (now
  four small per-frame registers set at the frame open).
- `frm_*` to the encoder half: one LUT-RAM read (RAM32M, address = the registered queue
  read pointer) and no further logic in `fe_video`; `frm_valid` is one LUT (pointer
  compare). Not registered again: one level, the consumer's logic comes after it.
- Cell counts, not timing; no place and route was run.

Steps after the area pass (per block; flat numbers by synthesis run):
1. `fe_err[3]` restored as a header-tag check (`fe_pack` +4 LUT, +2 FF; `fe_inwr` +3
   LUT, counted with step 2: 405 → 408 LUT, 220 → 214 FF, depth 12 → 10).
2. MB column / row counters count down, end-of-line registered (in the 408 above).
3. `fe_afifo` read side compares Gray pointers: 82 → 77 LUT, 103 → 93 FF each; flat
   1,106 → 1,096 LUT (flat depth still 11 then, the `vpad` path).
4. Last-row steps from four per-frame registers (+17 FF): `fe_inwr` 408 → 403 LUT, FCLK0
   domain 10 → 9, flat depth 11 → 10; flat LUT 1,096 → 1,116 in that run (a table
   version without registers gave 1,118 / depth 10, a 17-bit table version 1,128 / 9).
   The flat increase is not in `fe_inwr`'s own count; it is ABC's mapping of the whole.
- The DDR write rate is unchanged: `fe_inwr` alone needs 11,643 clocks for 1920 × 32
  (3.03 clocks per 16 pixels; 11,644 before), and the drain table above is identical
  before and after.
- Not done (rated medium risk in `HANDOVER.md`, or a behaviour change): sharing one
  address adder between the streams, the `fe_pack` header mux, DSP-register absorption in
  `fe_csc`, the 4:2:2 interpolation in the DSP pre-adder, comparing fewer mode bits in
  `fe_frame` (a blanking-only change, e.g. 1080p60 → 1080p50, would no longer count as a
  mode change).

## Changes outside `rtl/fe/`, `sim/fe/`

None by this task. Requested and done by the encoder half in `hdmi_audio` /
`hdmi_rx_board`: the output `vid_avi[20:0]`; `pts_gray[32:0]` was already exported by its
`CAPTURE = 2` work. `docs/frontend-interface.md` was updated by the orchestrator with
`fe_err[3]` and the `fe_enable = 0` rule.

## For the encoder half / the top

- Tie off on the HP port: AWSIZE = 3, AWBURST = INCR (01), AWLOCK = 0, AWID = WID = 0,
  no read channels. AWPROT[1] must be 0 (secure), as for the audio ring.
- VUI: `chroma_sample_loc_type_top_field = chroma_sample_loc_type_bottom_field = 1`.
- Constraints: the two clocks are asynchronous; the crossings are the Gray pointers of
  the two `fe_afifo`, `sync_bits` (`fe_cfg[1:0]`, `unsup`, the overflow toggle, the
  stretched video reset) and `pts_sync`. `fe_cfg[1:0]` should only change with
  `fe_enable` low or between frames (a change of `fe_cfg[0]` is treated like a format
  change: one frame skipped, the next flagged).
- A frame is handed over once the padding rows have drained: for 1080p about 7 line
  times after its last active line with a stalling DDR port (bench `drain`, write rate
  section), well inside the 45-line blanking.

## Not verified

- Anything on hardware; place and route; timing (yosys cell depth only).
- The S_AXI_HP port's acceptance rate for this burst pattern (above), and the DDR write
  bandwidth together with the encoder's own traffic.
- A whole 1920 × 1080 frame in simulation; pixel clocks other than 148.5 MHz end to end
  (`fe_afifo` alone ran at 25 and 240 MHz).
- `fe_video` behind the real `hdmi_rx_board` receive chain (TMDS decode, island decoder
  delivering `vid_avi`): the bench drives the tap and `vid_avi` directly; only
  `rx_mode_detect` and `pts90k` are the real modules.
- Clock-domain crossings under real asynchronous timing (the simulation has ideal
  clocks: no metastability, no skew between Gray bits).
- The video reset while the pixel clock is stopped (the bench keeps the clock running).
- BT.2020 and 4:2:0 input (flagged or treated as BT.709, not converted); deep colour
  other than 4:2:2's 12 bits (the tap is 8 bits per channel).
- Sources of 75 fps and more are halved like 60 fps ones (no 1/3, 1/4 rule).
- yosys inferred the nine DSP48E1; that nextpnr-xilinx packs and routes them with these
  register settings is the A5 assumption, untested here.
