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
