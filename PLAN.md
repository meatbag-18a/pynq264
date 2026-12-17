# FPGA HDMI Video Mirror: Feasibility & Plan

Goal: HDMI in → HDMI out (bit-exact passthrough with audio, 1080p60). In
parallel, the board captures video and audio and streams them over Gigabit
Ethernet in a form the PC can **record without re-encoding**. Open-source
toolchains wherever possible. Minimal use of the Zynq ARM cores (no Linux).
**No additional hardware purchases.**

Status: **plan only. Nothing implemented yet**, except the vendored PS init
data in `vendor/ps7_init/`.

Revision history:
- **Rev 2:** MJPEG → lossless JPEG-LS; no Linux.
- **Rev 3:** board confirmed as PYNQ-Z1; explored USB 3.0 add-ons.
- **Rev 4:**
  - No purchases or adapter boards, so the USB 3.0 option is dropped.
  - **H.264 via hardh264 is now the main recording path**: 1080p30 now,
    1080p60 in a later phase, configurable bitrate (now capped at 240 Mb/s, see Rev 5).
  - **JPEG-LS (lossless / near-lossless)** is kept as a second capture mode.
- **Rev 5:**
  - H.264 bitrate capped at **240 Mb/s (default 240)**, with no work to go
    beyond it. If the encoder tops out lower, its practical maximum becomes
    the default.
  - Keyframe (IDR) every **10 frames** by default.
  - Fixed board IP address **192.168.2.254**.
- **Rev 6 (current):**
  - **CBR is the default** rate-control mode.
  - **`mirrorctl` becomes the single PC tool:** control, receive, record.
    It can record H.264 as-is (`--video copy`) or re-encode with **x265** at
    any bitrate or quality, and in mode B it can record losslessly with
    FFV1.
  - **Full range** by default.
  - **MPEG-TS only** for mode A (RTP dropped).

---

## 1. Summary

| Item | Decision / answer |
|---|---|
| Board | **PYNQ-Z1** (XC7Z020-1CLG400C). The Atlys and Spartan-3 boards are unused: no open toolchain, too slow, and no usable link (§10). |
| Passthrough | **1080p60**, bit-exact, audio included. Phase 2 is a go/no-go for 1080p60 *input* on the `-1` I/O. |
| Main capture mode | **H.264 Baseline (new Phase 6b core)** at **1080p30**, **CBR (default)** or capped VBR, **1–240 Mb/s (default 240)**, IDR every 10 frames, full range, sent as MPEG-TS over UDP from **192.168.2.254**. `mirrorctl` records it as-is (`--video copy`: the only lossy step is on the board) or re-encodes with x265 at any bitrate or quality. |
| Second capture mode | **JPEG-LS**, RGB 4:4:4. Lossless when the frame fits the link, otherwise near-lossless with a hard bound (every sample within ±1 or ±2), flagged per frame. |
| Future | H.264 at **1080p60** using two slice-parallel encoder engines (Phase 11). |
| Audio | Always lossless (24-bit LPCM) in both modes. |
| Not feasible on this hardware | 4K30 (no transceivers); H.265 (CABAC entropy coding and size); full-strength H.264 at 1080p60 in the first pass. |
| PS (ARM) role | Boot (U-Boot SPL + vendored ps7_init), then a bare-metal program: stream muxing, rate control, GEM/UDP, and a control port. No Linux. The ARM never touches pixel data. |
| Toolchain | openXC7 (Yosys + nextpnr-xilinx + Project X-Ray; nextpnr from the project fork, `vendor/nextpnr.md`). The mode A core is Verilog; the hardh264 reference (VHDL) goes through **ghdl-yosys-plugin**. No Vivado is needed to build. |

---

## 2. Hardware: PYNQ-Z1

- XC7Z020-1: 53k LUT, 220 DSP, 140 BRAM36. Dual Cortex-A9 @ 650 MHz.
- 512 MB DDR3, 16-bit, PS-side (~2.1 GB/s peak, plan on ~1.3 GB/s usable).
- HDMI in + HDMI out, with TMDS wired directly to the PL (HR banks).
- GbE: RTL8211E PHY on PS MIO pins (GEM0). This is the only fast link (§10).
- The vendored `vendor/ps7_init/pynq-z1/ps7_init_gpl.c` is for exactly this
  board.

---

## 3. Capture mode A: H.264 (main recording path)

### Encoder: new mode A core (Phase 6b), informed by hardh264
- [docs/h264-core.md](docs/h264-core.md); Verilog, one 100 MHz clock, 4
  samples per cycle; one core, one slice per frame. Baseline, CAVLC with
  K = 2 levels per cycle. hardh264 (fork in `vendor/hardh264`) stays as a
  reference and source of algorithms only.
- Intra 4×4 (V/H/DC) + Intra 16×16 (4 modes) + chroma DC/H/V/plane;
  P_16x16 + P_Skip, one reference, predictive integer ME (even MVs,
  ±32 × ±16, ±2 refinement), SAD + λ·bits.
- **Deblocking off** (`disable_deblocking_filter_idc = 1`); the filter is a
  Phase 9 option.
- Reference and reconstructed frames MB-tiled in DDR (384 B per MB) behind
  the core's reference-store channels (refill reads, recon writes); a
  3-MB-row window cache inside the core. Input via DDR, read in MB order
  at the core's pace.
- As built (docs/phases/06b-results.md): ≤ ~135 cycles/MB up to 1,100
  bits/MB for I and P pictures, ≤ 204 up to ~2,400 bits/MB (1080p60
  headroom); conformant on the corpus (decoder == reconstruction, every
  frame). yosys after the area pass: ~27.5k logic LUT + ~1.7k LUT-eq
  LUT-RAM, ~21k FF, ~56 BRAM36, 25 DSP. **Timing closure is in progress**;
  the target is the group-average clock for 1080p60 plus ~10 % margin
  (≈ 72 MHz; per-frame ≈ 91 MHz later). P&R so far: run 2 57.65 MHz
  after placement, run 4 (fixed RTL, density-limited placement) 69.5 MHz.

### Pipeline (1080p30)
1. **Frame-rate selection:** inputs ≤ 30 fps are encoded every frame. 50 or
   60 fps inputs are encoded every second frame (→ 25 or 30 fps).
   Passthrough is unaffected.
2. **Colour conversion:**
   - RGB (or YCbCr from the source, read from the AVI InfoFrame) → YCbCr
     4:2:0, 8-bit, BT.709. **Full range (0–255) by default**, limited
     (16–235) selectable, signalled in the VUI (`video_full_range_flag`).
   - The input's own range (RGB full/limited, from the AVI InfoFrame) is
     honoured by the conversion matrix, so blacks and whites map correctly
     whatever the source sends.
   - The EDID advertises selectable RGB quantization range (the QS bit), so
     sources that respect it send full-range RGB.
   - Baseline H.264 only supports 4:2:0. This chroma subsampling is part of
     the one lossy step. Mode B (JPEG-LS) stays 4:4:4 for desktop/text
     content where that matters.
3. **Raster → macroblock conversion through DDR** (decision 2026-12-11):
   the colour converter writes each encoded frame MB-tiled (384 B per MB,
   3.1 MB per frame) into an input frame buffer in DDR; the core reads it
   back in MB order at its own pace. ~3 BRAM36 instead of a ~23-BRAM36
   16-line buffer; +~187 MB/s of DDR at 30 encoded frames/s.
4. **H.264 core** (Phase 6b, [docs/h264-core.md](docs/h264-core.md)), a
   single core with deblocking off; reference store MB-tiled in DDR via
   `S_AXI_HP` (two channels: window refill reads, recon writes), window
   cache inside the core. One 100 MHz clock; the exit criterion is
   1080p30, but the core is **built with headroom for 1080p60** (Phase 11).
5. **Bitstream writer:** NAL units (Annex B) into a DDR ring, plus per-frame
   size/type records into an index FIFO.
6. **PS:**
   - writes the SPS/PPS/VUI headers;
   - runs rate control;
   - muxes video and audio into **MPEG-TS** and sends it over UDP. The
     CPU copies the compressed NAL bytes into the datagram slots (decision
     2026-12-11); the GEM sends the slots by DMA, and re-sends come from them.

### Rate control (configurable 1–240 Mb/s, default 240)
- Goal: **the highest quality that fits comfortably inside GbE.** 240 Mb/s
  uses about a quarter of the link and keeps the stream within H.264
  Level 5.1, so hardware decoders accept it too.
- Ceiling: `min(240 Mb/s, encoder's practical maximum)`. Phase 6 measures
  the encoder's maximum. If the CAVLC coder can't sustain 240 Mb/s at low
  QP, its practical maximum becomes both the ceiling and the default. No
  effort goes into raising it.
- Modes:
  - **CBR (default):** the TS stream runs at exactly the target rate.
    - The encoder's QP is steered frame by frame to spend the budget, down
      to a configurable QP floor. Simple or static scenes that hit the floor
      are padded with TS null packets.
    - The padding is discarded on remux, so recordings of static scenes
      stay small.
  - **Capped VBR:** constant-quality target (QP floor) with a maximum
    bitrate. Simple scenes use fewer bits, and complex scenes are held at
    the cap.
- Target bitrate, maximum bitrate, QP min/max and IDR interval are all set
  at runtime over the control port.
- Frame-level QP decisions run on the PS, from the actual bit counts.
- Optional macroblock-level QP adjustment in the PL, using a simple
  activity measure.
- **Keyframes: IDR every 10 frames by default** (1/3 s at 30 fps).
  Configurable: 1 = all-intra, 5, 10, 30, …
  - At these bitrates frequent IDRs cost little quality.
  - They make seeking and cutting precise and limit the spread of errors
    after a lost packet.
  - They also mean a player that joins the stream mid-way locks on almost
    immediately.
  - Every IDR is preceded by SPS/PPS, and the TS random-access indicator is
    set on it, for maximum compatibility with players and recorders.
- **Signalling:** `profile_idc = 66` (Baseline, flagged
  constrained-baseline where the encoder qualifies), **Level 5.1**. Its
  MaxBR is 240 Mb/s per H.264 Table A-1; verify the exact value and the CPB
  size.
- 240 Mb/s at 1080p30 is 8 Mbit per frame, about 980 bits per macroblock on
  average. Phase 6 measures whether CAVLC keeps up.

### Expected quality
Measured in Phase 6b (docs/phases/06b-results.md, steps 8–9): BD-rate
(PSNR-Y) versus x264 `-profile baseline` is about **+12 % all-intra** and
about **+100 % at IDR-10**; the P-frame gap is the motion search (±2-pel
refinement, even MVs only; see the quality TODOs). At up to 240 Mb/s this
is still high quality, e.g. crowd_run 40.6 dB at 148 Mb/s (IDR-10).

### Optional later items (nice to have)
- **SATD cost** (Hadamard-transformed differences) for mode decisions
  instead of SAD: better I16x16 vs I4x4 and inter choices, ~1.5k LUT.
  Phase 9, optional; v1 uses SAD + λ·bits.
- **P_Skip bypass of the transform loop** (SAD = 0 at the skip MV ⇒
  reconstruction = prediction): only if 1080p60 (Phase 11) or a later
  feature needs the cycles; not in v1.

### Later TODOs (verification)
- **Formal equivalence check of the S2 quantiser-arbiter refactor**
  (`s2_qarb` extracted from `s2_xform`, 0e0a5e5, against 38a1c62). A
  The full flattened yosys equivalence (`formal/s2_arb/equiv/full.ys`) did
  not converge in ~30 min on the shared dev VM (2 vCPUs, other jobs
  running). For now the refactor rests on: the S2 bench passing 6/6 with
  byte-identical log output (cycle counts, latencies) before and after;
  the `ARB` broken variant still failing; and a submodule-cut equivalence
  (`equiv/cut.ys`: glue + arbiter, unchanged submodules cut) proving
  427/427 `$equiv` cells. No per-cycle trace compare was done. Re-run the
  full check on a quiet machine (or with `eqy` per submodule) before
  Phase 7 puts S2 on hardware.
  *Done 2026-12-12:* the full check passed on the faster host through
  the hand-off package (`formal/s2_arb/equiv/make_package.sh`): 19,736
  of 19,736 `$equiv` cells proven in 1,852 s; the negative control
  failed as it must. See `docs/todo-results.md` F1.
- **Formal proofs of the arbiters and schedulers** (spec
  `docs/h264-core.md` §5; tooling pinned, toy proof in `formal/toy/`).
  Deferred 2026-12-11 (user): the first job, the S2 quantiser arbiter
  (`formal/s2_arb/`, unfinished), was stopped to keep the shared VM free.
  To do: grant one-hot, grant only to a requester, grant held for the whole
  transaction, bounded liveness, for `s2_qarb`, the S3 packer input
  arbiter, the I4x4 wavefront scheduler and the core scheduler. Until then
  these rest on the cocotb benches with protocol checkers and
  broken-variant tests. **Not a Phase 6b exit criterion** (user,
  2026-12-11).
  *Status 2026-12-12:* harnesses for all four targets written
  (`formal/`, e3870e7); shallow VM runs wait for memory; the deep and
  unbounded tasks go to the hand-off `build/handoff/formal_f2.tgz`. See
  `docs/todo-results.md` F2.
- **Long randomised stress of the new core** ("no hang in ≥ 10⁸
  macroblocks"; user, 2026-12-11: TODO list, not a Phase 6b exit
  criterion). `regress.py` /
  `tb_core` with random gaps, NAL back-pressure and slow memory, random
  QP, I and P frames; multi-hour, so run on a quiet machine.

### Later TODOs (HDMI)
- **Cold-start HPD** (2026-12-11, user: later). Board powered on with the
  source (AMD NUC) and TV already connected, then the bitstream loaded: the
  source shows no picture until BTN2 (200 ms HPD drop) or a re-plug, even
  with the source HPD held low 1 s after configuration (b41bd8e). A
  bitstream reload on a running board recovers by itself. Ideas: a longer
  or repeated HPD pulse after configuration, an HPD drop once the RX first
  locks or once the proxy has served its first EDID, or a pull-down on the
  HPD pin while the PL is unconfigured (pre-configuration pin state).
  *Status 2026-12-12:* not reproducible (a cold start with the existing
  passthrough bitstream got a picture without BTN2); closed for now
  (user). A fix candidate is in the RTL, off by default: `HPD_AUTOKICK`
  in `hdmi_rx_board` (one automatic 200 ms drop 4 s after HPD high;
  4f5b274, bench `sim/hdmi/run.py hpd_seq`). A pre-configuration
  pull-down cannot be set from the XDC. See `docs/todo-results.md` H.
  Workaround: press BTN2 once after a cold start.
- **Input range override** (2026-12-15, user: TODO). **Done** (b2eafb6 RTL + benches,
  b01069f pump `in_range`, boardtest `--in-range`; docs/phases/07-results.md "Input range
  override"; needs a new mode A bitstream). The video front end picks its
  colour conversion from the source's AVI InfoFrame with the CEA-861 defaults
  (`rtl/fe/fe_frame.v`: RGB with Q = 0 on a CE format such as 1080p60 is taken as
  limited 16-235). A PC that sends full-range RGB without setting Q = 2 then gets
  stretched: crushed blacks, clipped whites, oversaturated colour (suspected in the
  first board recordings: too dark, oversaturated; to be confirmed with
  `tools/boardtest/run.sh --pattern`). Add a setting `in_range=auto|full|limited`:
  two of the reserved `FE_CFG` bits ([3:2], docs/encoder-interface.md 0x7C,
  docs/frontend-interface.md `fe_cfg`) override `rgb_lim` (and YCbCr `YQ`) in
  `fe_frame`; the pump passes the setting through (`venc_pl_start`), docs/protocol.md.
  Small RTL change with sim/fe benches (`test_frame`, `test_csc`, `test_video`); a new
  bitstream but no floorplan change (the same plan D93 + `-o place-from` flow). Until
  then: set the source to limited RGB or to label full range (e.g. Intel
  `xrandr --set "Broadcast RGB" "Limited 16:235"`).

### Later TODOs (tooling)
- **nextpnr: count LUT sites, not cells (T1). Done** (fork commit
  `dce200b`, pinned; vendor/nextpnr.md). `check_part_limits` now refuses
  only when a lower bound on LUT positions (cells that need a whole
  position + half the pairable ones) exceeds the part; after packing and
  after placement the log prints the position counts. Finding: for the
  xc7z020 (whole die) the old code has no LUT check at all (from the
  source; not run through placement); the >100 % figure was the
  utilisation line only. Combined-design numbers:
  docs/phases/07-results.md, "Area: combined design".

- **yosys: `xilinx_dsp` asserts in the abc9 + flatten flow (TODO).** Found 2026-12-15 (agent F,
  DSP timing work): synthesising a small test design with an inferred `a*b` through
  `synth_xilinx -flatten -abc9` makes the `xilinx_dsp` pass hit an assertion, so the test
  instantiated the DSP48E1 directly. The real top still infers its multipliers (s2_quant,
  p_refwin, …), so the crash depends on the design or options. To do: a minimal reproducer
  (build/dspsdf/ has F's test), find whether it is a yosys bug or our flow, fix or report it, and
  check that no inferred multiplier in mode_a_top falls back to fabric.

### Later TODOs (timing: from the ~72 MHz group-average target to 91 MHz per frame)
Phase 6b closes at the group-average clock (≈ 72 MHz). Reaching the
per-frame 1080p60 clock (≈ 91 MHz, every frame in 1/60 s) needs both a
faster clock and a smaller per-frame cycle peak. Candidates, roughly in
order of expected value (measure each with a P&R A/B, no seed sweeps):
- **Remaining critical paths in RTL.** Pipeline whatever families run 4+
  report (the post-placement worst paths at 69.5 MHz are mostly routing
  delay, ~63 %). Known suspects: the `s2_quant` Qe stage (shift + clamp +
  negate + nonzero count in one cycle), the S1 decision tree, the `p_s1`
  /ME cost compare. Pipeline only where cycles/MB stay flat (latency in
  the I4x4 loop counts: L ≤ 22).
- **Placement density and routing.** `--placer-heap-beta` tuning (0.5 in
  run 4), post-placement FF replication (`-o replicate=on`), and RTL
  fanout trees / register duplication for the high-fanout selects found
  in the congestion analysis (`u_ip.lseq`, `ly_tag_out`, `u_mc.ca`,
  `s1_row`, `u_s1.lbeat`, `u_win` selects, `u_ldc.rnd`), plus locality
  (keep S1/S2/S3 clusters compact; region constraints if nextpnr-xilinx
  supports them).
- **Lower the per-frame peak (I frames).** Large I frames are S3-bound
  (~180 cycles/MB at ~1,750 bits/MB): a faster bitstream path (K = 4 CAVLC,
  merged header words, or a second CAVLC engine for chroma) would bring
  I frames near the ~135-cycle pipeline floor, which alone drops the
  per-frame requirement from ≈ 88 to ≈ 71 MHz. **Feasibility (forked agent, 2026-12-16, estimates):**
  K = 4 CAVLC (4 levels per clock; the per-level suffixLength update composed one stage ahead, carry-
  lookahead style, so the loop is one 7:1 mux of 3 bits, shallower than today's two chained `sl_upd`) +
  merged header words → ~120–130 cycles/MB on large I frames, +~550–950 LUT inside S3's corner (never
  congested so far; `u_cavlc`'s region needs room: plan D93f). Rejected: a second CAVLC engine (~2,400 LUT,
  packer still 1 word/clock), PS offload (coefficients are transformed pixel data; also too slow). Packer
  shift on spare DSPs only if K = 4 tokens spill past 32 bits. **No quality levers** (user, 2026-12-16):
  no I-frame caps or shorter IDR periods to save cycles; the bitrate budget is for quality.
- **Lower the floor (~129 cycles/MB for P).** Raise S2's quantiser-port
  throughput (0.93 rows/cycle), overlap more across MBs, the P_Skip
  bypass of S2 (optional list), keep ME at 8 refinement points.
- **Tooling.** The nextpnr fork's `carry-di-bypass=fit` mode and T1 (site
  counting) for when mode A joins the platform; timing-driven placement
  options of nextpnr-xilinx (`-o timing-opt=R,N`: tried on cp31 P7m, 07-results).
- **Post-placement register duplication ("Broseph optimization", user, 2026-12-16: TODO, not now).** A fork
  pass in the spirit of Vivado's phys_opt: after placement, replicate registers whose loads are far apart or
  numerous (each copy placed at its loads' centroid) and re-time. Every routed clk_core limit so far was
  distance, not depth (cp29 feeder, cp31 E7 nalwr, E8 a reset synchroniser). Likely in the parallel-nextpnr
  session's area; there is a proposal note referenced in xilinx.cc ("docs/physopt-pass-proposal.md in the
  tools repository").

### Later TODOs (quality)
- **A keyframe every frame (user's ideal, 2026-12-16).** Quality comes first and the bitrate (up to 240 Mb/s)
  is there to buy it. The user's (maybe unachievable) ideal is an intra frame every frame. H.264 all-intra
  needs the I-frame cycle work above at 1080p60 (at 1080p30 today's ~160–180 cycles/MB already fit: ~44 MHz
  needed); the pump's `idr=` setting may allow a short IDR period for a board test. Mode B (JPEG-LS, intra
  only, parked) is this ideal by construction.
- **Coarse motion search.** v1's predictive ME only refines ±2 pel
  around its candidates (zero, mvp, A/B/C, co-located), so motion that no
  candidate already lies near is never found: in the model a uniform 10 × 6
  pel/frame pan codes 99 % intra, a (−4, 2) pan 32 % (Track P checks,
  582e892). Accepted as good enough for Phase 6b (user, 2026-12-11). Later:
  add a coarse search (e.g. a few long-range or global-MV candidates, a
  coarse ring, or a subsampled pre-search). *Done 2026-12-13:* a coarse
  search by slot sharing (`ME_COARSE`, on by default: the previous P
  picture's dominant MV and one probe MV stepping through the range take
  existing candidate / ring slots, so it adds no evaluations), together
  with odd integer MVs and the c1c2 ring (next item). Model, against the
  even search: real pan clip −26 % BD-rate, corpus crops −8.7 % mean;
  (10, 6) pan 99.9 % → 25 % intra. **S1 has no spare cycles for more ME
  candidates** (measured: each extra evaluation costs whole-MB cycles
  almost 1:1; the P floor is S1-bound for inter MBs). See
  `docs/todo-me-combined.md`, `docs/todo-results.md` Q1/Q2.
- **Odd integer MVs with bilinear chroma MC** (Phase 6b step 7; not an
  exit criterion, user 2026-12-11). *Done 2026-12-13:* `ODD_MV = 1` with
  the 8-point one-pass ring c1c2 (`ME_RING = 2`: a ±1 cross and a ±2
  cross) is the default (user's decision), with bilinear chroma MC and
  `p_refwin`'s row-bank order (`ROWBANK`, which also saves 778 LUT in any
  build). `p_refwin` + `p_s1` are +37 LUT against master before these
  changes. Cycles: crowd_run 1080p P frames +~2.9 cycles/MB (128.3–128.75
  against 125.4–125.9), the corpus regression mean −1.1; the 1080p60
  group-average requirement goes from 61.6 to 62.9 MHz (crowd_run), inside
  the 71.67 MHz target (user, 2026-12-13: extra cycles are fine within the
  target's margin). Half/quarter-pel luma stays a stretch item.
- **Model disagreement on a panned clip** (user, 2026-12-12: TODO). With
  odd MVs, crowd_run frame 0 panned by (−5, 3) is 87–100 % intra in task
  Q2's runs and 10.6 % in task Q1's (a 30 × 17-MB crop, 16 points). Find
  the difference (crop, pan generator, search options) and which figure
  is right. `docs/todo-results.md` Q1, Q2.
- **Maybe: passthrough picture with fork-built bitstreams** (lowest
  priority; user, 2026-12-11). Board A/B of `hdmi_passthrough_top` on the
  same 1080p60 RGB source:
  - the eye-map build with the fork binary (T2 carry DI bypass on, 2,364
    DIs) looked blurry/mosaic and dropped out at the TV;
  - the same RTL with the original openXC7 binary looked normal;
  - the old RTL with the fork (2,383 bypassed DIs) looked fine, "maybe
    slightly worse".

  The input side was clean in all three (0 symbol errors, identical AVI),
  apart from 1 framing error in the old-RTL fork build, and the first
  impression may have been the source material. If it ever comes back,
  compare the output (TX) path of a fork build and an original build:
  carry DI on the AX-DX bypass pins, FF D-bypass collisions, and timing
  on those pins. Images: `build/hdmi/pt_X_eyemap_orig/`,
  `build/hdmi/pt_Y_prev_fork/`, `build/hdmi/hdmi_passthrough_top_eyemap/`.

### Recording on the PC
Use `mirrorctl` (§4a). The stream is also playable live with
`vlc udp://@:5004` or mpv, once `mirrorctl start` has asked the board to
send it to this PC.

---

## 4. Capture mode B: JPEG-LS (lossless / slightly degraded)

- RGB 4:4:4, 8-bit. Each line is split into K = 4 vertical tiles, each
  encoded as an independent, standard JPEG-LS image (line-interleaved RGB).
  Four encoders, each handling ~31 Mpixel/s at 1080p60, or half that at
  1080p30.
- **Policy, per frame:**
  - **Lossless** if the frame fits the link budget.
  - Otherwise **near-lossless** with `NEAR = 1`, or `NEAR = 2` if still too
    large. Every sample is guaranteed within ±NEAR of the original.
  - Each frame is flagged, so the receiver knows exactly which frames were
    bit-exact.
  - Whole frames are dropped (and flagged) only if even `NEAR = 2` would
    overflow the DDR buffer.
  - The maximum allowed NEAR and the frame rate (60 or 30) are configurable.
- Link: GbE, ~0.93 Gb/s. Lossless 1080p60 needs ~3.2:1 compression, which
  desktop/UI content usually reaches. Film and games will mostly run at
  NEAR = 1–2 at 60 fps. At 30 fps they will often be lossless (they need
  ~1.6:1).
- Transport: there's no standard container for JPEG-LS over UDP, so this
  mode uses a simple documented UDP protocol (`docs/protocol.md`).
- Reception, decoding (CharLS), tile stitching, display and recording are
  handled by `mirrorctl` (§4a).
- Open RTL to study or reuse (private project, so licences don't restrict
  reuse):
  WangXuan95/FPGA-JPEG-LS-encoder (GPL-3.0; supports NEAR),
  WangXuan95/UH-JLS, and hpcn-uam/LOCO-ANS-HW-coder.

---

## 4a. PC tool: `mirrorctl`

A single command-line tool (Rust) that controls the board and receives,
displays and records both modes. It drives `ffmpeg` for muxing and
encoding.

```
# Control
mirrorctl --board 192.168.2.254 status
mirrorctl set rc cbr --bitrate 240M --idr 10 --range full
mirrorctl set mode h264|jpegls

# Live view
mirrorctl view

# Mode A (H.264 from the board)
mirrorctl record out.mkv                                # = --video copy (default)
mirrorctl record --video copy out.mkv                   # bit-exact copy of the board's H.264
mirrorctl record --video x265 --crf 18 --preset slow out.mkv
mirrorctl record --video x265 --bitrate 20M out.mkv
mirrorctl record --video x265 --crf 16 --x265-params "tune=grain" out.mkv

# Mode B (JPEG-LS from the board)
mirrorctl record --mode jpegls --video ffv1 out.mkv     # lossless archive (huge)
mirrorctl record --mode jpegls --video x265 --crf 16 --pix-fmt yuv444p10 out.mkv
mirrorctl record --mode jpegls --video jpegls out/      # raw tiles as received
```

- **What each command does:**
  - sends `start` with keepalives, and `stop` when finished (§6
    Networking);
  - receives the stream;
  - runs `ffmpeg`, with `-c:v copy`, or `-c:v libx265` and the requested
    `-crf` / `-b:v` / `-preset` / `-x265-params`.
  - Audio always becomes FLAC (lossless) in both modes.
- **Colour metadata:** set correctly in every output (range, BT.709
  matrix/primaries/transfer), including x265 output, so full-range video
  plays back with the right levels.
- **x265 and generation loss:**
  - From **mode A**, x265 re-encodes already-lossy H.264. That's a second
    lossy step. It's small when the source is 240 Mb/s, but not zero. Use
    `--video copy` for maximum fidelity, and x265 when you want much smaller
    files.
  - From **mode B**, x265 is the **only** lossy step. The source is lossless
    or within ±1–2, and RGB 4:4:4. This is the best route to
    high-quality H.265 archives, and supports 4:4:4 and 10-bit x265 output.
- **Real-time limits:**
  - x265 at slower presets may not keep up with 1080p30/60 on every PC.
    `mirrorctl` watches the encoder speed. If it drops below real time,
    `mirrorctl` warns and, with `--later`, falls back to recording the
    source (copy, or FFV1 in mode B) and transcodes after capture ends:
    `mirrorctl transcode in.mkv out.mkv ...`.
  - The temporary space needed is shown up front: ~108 GB/hour at 240 Mb/s
    CBR before padding is removed.
- **Mode B tile reassembly:** `mirrorctl` checks every frame flagged
  lossless against its CRC, and reports per-recording statistics: % of
  frames lossless, NEAR=1, NEAR=2, dropped.

### Switching modes
- Preferred: **both encoders in one bitstream**, with the mode selected at
  runtime over the control port. Passthrough is never interrupted.
- If they don't fit together (§9): **two bitstreams**. The PS reloads the PL
  over PCAP to switch modes, which interrupts passthrough for about a
  second. Acceptable for a mode change that only happens between
  recordings.

---

## 5. Audio (both modes)

- HDMI data islands are passed through bit-exact (symbol-level repeater).
- For capture they are decoded:
  - TERC4 decode, BCH ECC check/correct;
  - ACR packets → sample rate;
  - Audio Sample Packets (IEC 60958) → LPCM;
  - AVI and Audio InfoFrames parsed.
- The EDID advertises LPCM 2-ch 32/44.1/48 kHz. Multichannel and compressed
  bitstream audio (AC-3 and so on) are later options.
- Packaging:
  - **Mode A:** 24-bit LPCM in MPEG-TS as **SMPTE 302M**, a standard format
    for LPCM in TS that ffmpeg can read.
  - **Mode B:** an audio record in the custom protocol.
- Timestamps: one shared 90 kHz PTS counter in the PL stamps video frames
  and audio blocks. MPEG-TS PCR is derived from it. A/V sync is exact.

---

## 6. Use of the Zynq PS

- **Why it can't be avoided:** the GbE PHY, the DDR3 and the SD boot path
  are all wired to the PS, and the PL can't configure itself.
- **Boot:**
  1. BootROM → U-Boot SPL, which runs the vendored ps7_init (MIO, PLLs,
     clocks, DDR3).
  2. SPL loads the bitstream from SD into the PL.
  3. SPL jumps to the bare-metal application.
- **The bare-metal application** (C, `arm-none-eabi-gcc`, no vendor BSP):
  - GEM0 + PHY driver with zero-copy scatter-gather TX descriptors and
    checksum offload;
  - minimal UDP/IP plus ARP/ICMP (hand-written, or lwIP in raw mode);
  - mode A: SPS/PPS/VUI writer, rate control, MPEG-TS mux (PAT/PMT, PES,
    PCR, null padding for CBR);
  - mode B: protocol framing of tiles and audio;
  - UDP control port (mode, bitrate, IDR interval, QP limits, NEAR, frame rate,
    EDID profile, stats);
  - PL reload over PCAP if a mode change needs a second bitstream.
- **Networking defaults:**
  - Fixed IPv4 **192.168.2.254/24**, no gateway, no DHCP. Values are
    compiled in as defaults and can be changed over the control port, saved
    to a config file on the SD card if needed.
  - **MAC address:** a locally administered address derived from the Zynq
    device DNA, so it is stable per board. Check whether the PYNQ-Z1 stores a
    factory MAC in its QSPI flash's OTP area, and use that if it does.
  - **Control port:** UDP 5000.
  - **Destination:** the board doesn't broadcast a 240 Mb/s stream. A PC
    sends `start` to the control port, and the board streams to that PC's
    IP address at the requested port (default 5004). It stops on `stop` or
    when keepalives stop arriving. This avoids flooding the LAN and needs no
    destination to be configured.
  - It answers ARP and ICMP echo, so `ping 192.168.2.254` works.
- The ARM never touches pixel data. It builds headers, and the GEM DMA reads
  payloads from DDR. Audio and mode B payloads are read straight from the
  rings the PL wrote. Mode A's compressed video (≤ 30 MB/s of NAL bytes) is
  copied by the CPU from the NAL ring into the datagram slots (decision
  2026-12-11).
- Fallback if the A9 can't keep up with mode B's ~900 Mb/s packet rate: move
  the UDP/IP header generation into the PL.
- PL designs must instantiate `PS7` and use or keep `FCLKCLK`.

---

## 7. Architecture

```
             ┌──────────────────────────── PL (fabric) ────────────────────────────┐
HDMI IN ──►  │ EDID ROM + HPD; MMCM clock recovery; ISERDES/IDELAY; align/deskew    │
             │        │ 10-bit symbols ×3                                           │
             │        ├────────────► OSERDES ───────────────────────────────────► HDMI OUT 1080p60
             │        │  symbol-level repeater (bit-exact, incl. audio)             │
             │        ▼                                                             │
             │ TMDS / TERC4 decode → pixels + timing │ data islands → BCH → PCM     │
             │        │                                              │              │
             │   ┌────┴──────────────── mode select ───────┐         │              │
             │   ▼ Mode A                                  ▼ Mode B  │              │
             │ frame-rate select (60→30)            K-tile splitter  │              │
             │ RGB→YCbCr 4:2:0                      4× JPEG-LS       │              │
             │ raster→MB, tiled in DDR              (NEAR 0/1/2)     │              │
             │ H.264 core (Baseline, CAVLC) ◄─ QP┐         │         │              │
             │   ▲ ref/recon frames ◄─► DDR      │         │         │              │
             │   ▼                               │         ▼         ▼              │
             │ NAL writer ────────────► DDR rings + index FIFO (90 kHz PTS) ◄───────┘
             └─────────────────────────────────┼──────────┬──────────────────────────┘
             ┌──── PS: bare-metal, no OS ──────┴──────────▼──────────────────────────┐
             │ rate control · SPS/PPS · MPEG-TS mux (A) / protocol framing (B)      │
             │ GEM0 DMA TX · ARP/ICMP · UDP control port                           │
             └──────────────────────────────── GEM0 ─► RTL8211E ─► GbE ───────────┘

PC: mirrorctl  Mode A → copy (bit-exact H.264) or x265 (any bitrate/CRF) → MKV
               Mode B → CharLS decode → FFV1 (lossless) / x265 / raw JPEG-LS
    VLC/mpv for live view of mode A.
```

### Out of scope: HDCP
This design does not implement or circumvent HDCP. Use sources without HDCP.

---

## 8. Toolchain

| Function | Tool |
|---|---|
| Synthesis | Yosys (`synth_xilinx -arch xc7`). The mode A core is Verilog; VHDL (the hardh264 reference) through **ghdl-yosys-plugin**. |
| Place & route / bitstream | nextpnr-xilinx (openXC7; project fork `meatbag-18a/nextpnr`, branch `carry-di-bypass`), Project X-Ray |
| Simulation | Verilator + cocotb (Icarus for block benches); GHDL for the hardh264 reference |
| Reference models | ffmpeg/libavcodec (H.264 decode, PSNR/SSIM/VMAF), x264 (quality baseline), CharLS (JPEG-LS bit-exact check) |
| JTAG / debug | openFPGALoader, OpenOCD |
| Toolchain pinning | `pynq/`: Debian `package=version` list, submodules at fixed commits (yosys v0.71, openXC7 nextpnr/prjxray/prjxray-db as pinned by openXC7's toolchain-installer, GHDL v6.1.0 built from source, ghdl-yosys-plugin, U-Boot v2026.10), `install.sh`. No containers. |
| Boot | U-Boot SPL + vendored ps7_init |
| PS software | `arm-none-eabi-gcc`, bare metal |
| PC tools | `mirrorctl` (Rust): control + receive + record, using CharLS and ffmpeg (libx265, FFV1, FLAC); VLC/mpv for live view |

Phase 0 must confirm that openXC7 supports and routes `ISERDESE2`,
`OSERDESE2`, `IDELAYE2`, `BUFIO`/`BUFR`, `MMCME2_ADV`, `PS7` (HP/GP/IRQ)
and `TMDS_33` at 742.5 MHz.

---

## 9. Rough resource budget (7020)

| Block | LUT (est.) | BRAM36 | DSP |
|---|---|---|---|
| HDMI RX + align + EDID | 2–3k | 1–2 | 0 |
| HDMI TX / repeater | 1k | 0 | 0 |
| Data islands + audio | 2k | 2 | 0 |
| Mode A: video half `fe_video` (colour conversion, 4:2:0, MB-tiled writer; yosys, 2026-12-13) | 1,116 | 3.0 | 9 |
| Mode A: H.264 core as synthesised (yosys, after A1/A2; P&R pending) | ~27.5k + 1.7k LUT-RAM | ~56 | 25 |
| Mode B: 4× JPEG-LS + tiler | 12–25k | 10–20 | 0–8 |
| Mode A: encoder half `enc_top` without the core (feeder, reference-store and NAL masters, index, registers, sequencer; yosys, 2026-12-13) | 1,513 | 1.5 | 0 |
| DDR rings, index FIFOs, AXI, regs | 3–5k | 8–16 | 0 |
| **Both modes together** | **~52–69k of 53k: does not fit → two bitstreams** | **~80–110 of 140** | **≤ 40** |

- Mode A alone fits; its first P&R placed the core in ~60 % of the LUT
  sites (Phase 6b step 8, before the A1/A2 area pass). Mode B alone fits.
- Mode A front end, as built (2026-12-13): ~2,630 LUT, 9 DSP, 4.5 RAMB36
  eq. for both halves (the A5 estimate was ~2,400 LUT, 4 RAMB36 eq., 9 DSP).
- Mode A whole design, the real top `mode_a_top` (2026-12-13, pack only):
  at most 41,054 of 53,200 LUT positions (77.2 %), at least 25,408; 30.7k
  flip-flops, 61 RAMB36 + 6 RAMB18, 34 DSP. The draft top without a front
  end (37,392, 70.3 %) placed at ~63 % and routed (07-results.md "cp15a").
- Both modes together do not fit: two bitstreams (decision 2026-12-11).
  Mode B (JPEG-LS) is parked for now (user, 2026-12-11).
- DDR bandwidth for mode A at 1080p30 is ~0.4 GB/s (MB-tiled reference
  read + recon write ~0.19, input frame write + read ~0.19, bitstream
  0.03), ~0.8 GB/s at 1080p60; within the ~1.3 GB/s usable.

---

## 10. Alternatives considered and rejected

| Option | Why not |
|---|---|
| USB 3.0 bridge (FT601) adapter | Requires a purchase or a custom PCB. Ruled out. |
| Pmod jumper wires to the Atlys, using its GbE as a second link | Its Pmod has only 8 signals (~0.4–0.7 Gb/s over jumpers). Total stays well below the ~3 Gb/s needed for worst-case lossless. Needs two NICs on the PC. Atlys requires ISE (proprietary). |
| Spartan-3 board | At most 10/100 Ethernet. ISE only. |
| USB 2.0 / SD on the Z1 | Slower than GbE. |
| H.265 | CABAC entropy coding is mandatory and hard to sustain in the 7020 fabric. The open HEVC hardware encoders found are intra-only and target large FPGAs. |
| Full-strength H.264 1080p60 | A commercial 1080p30 core used ~66% of the 7020's LUTs and nearly all BRAM, on a faster speed grade with 32-bit DDR. |
| Software encoding on the A9 | Far too slow for 1080p. |
| MJPEG | Superseded: H.264 gives better quality per bit, and JPEG-LS covers the high-fidelity case. |

---

## 11. Phased plan

Each phase has its own file under [`docs/phases/`](docs/phases/README.md),
with goal, dependencies, step checklist and exit criteria. Summary:

| # | Phase | Key result |
|---|---|---|
| 0 | [Platform and boot chain](docs/phases/00-platform-and-boot.md) | Open toolchain, SPL boot, DDR test, bare-metal GbE ≥ 900 Mb/s, SERDES spike |
| 1 | [HDMI output](docs/phases/01-hdmi-output.md) | 1080p60 pattern + tone on HDMI OUT |
| 2 | [HDMI input](docs/phases/02-hdmi-input.md) | Error-free 1080p60 receive (**go/no-go for 1080p60**) |
| 3 | [Passthrough](docs/phases/03-passthrough.md) | Bit-exact 1080p60 mirror with audio |
| 4 | [Data-island and audio decode](docs/phases/04-audio-decode.md) | Bit-exact LPCM + PTS |
| 5 | [Capture plumbing and MPEG-TS](docs/phases/05-capture-plumbing.md) | DDR rings → TS mux → UDP → `mirrorctl` (audio only) |
| 6 | [hardh264 evaluation](docs/phases/06-hardh264-evaluation.md) | **Go/no-go for mode A** (can run in parallel with 1–5) |
| 6b | [hardh264 extensions](docs/phases/06b-hardh264-extensions.md) | Bug fixes, Intra 16×16, P frames, single 1080p30 core |
| 7 | [H.264 1080p30 on hardware](docs/phases/07-h264-1080p30.md) | Mode A working end to end |
| 8 | [JPEG-LS mode](docs/phases/08-jpegls-mode.md) | Mode B working end to end |
| 9 | [H.264 quality improvements](docs/phases/09-h264-quality.md) | Closer to x264 quality |
| 10 | [Polish](docs/phases/10-polish.md) | Robustness, CLI, docs |
| 11 | [H.264 1080p60 (future)](docs/phases/11-h264-1080p60.md) | Mode A at 1080p60 |

---

## 12. Risks

| Risk | Impact | Mitigation |
|---|---|---|
| 1080p60 TMDS input beyond the `-1` I/O spec | No 1080p60 passthrough | Phase 2 go/no-go: **passed** 2026-12-11 (eyes 6-9 taps, 0 errors). Fallback (1080p30/720p60) not needed. |
| openXC7 gaps (SERDES/IDELAY/MMCM/PS7, timing) | Toolchain blocker | Phase 0 spike. Vendor-neutral RTL. |
| hardh264 VHDL through GHDL/Yosys/openXC7 | Synthesis friction | Try early (Phase 6). Port problem parts to Verilog if needed. |
| hardh264 quality or features weaker than hoped | Lower quality per bit | We have bitrate to spare (≤ 240 Mb/s). Phase 9 improvements. |
| CAVLC throughput at low QP below 240 Mb/s | Lower ceiling | Accepted: use whatever it sustains as the ceiling and the default. No dedicated work. |
| Logic or BRAM too tight for both modes | Mode switch needs a PL reload | Two-bitstream fallback (§4). |
| A9 packet rate for mode B | Lower mode B throughput | Move header generation into the PL. |
| Vendored ps7_init errors | Boot/DDR issues | Memtest. Cross-check against UG585. Regenerate once with Vivado as a last resort. |
| HDCP sources | No video | Documented limitation. |

---

## 13. Decisions log

- Board: PYNQ-Z1. No additional purchases.
- Mode A: hardh264 H.264 at 1080p30 (1080p60 later), CBR default,
  1–240 Mb/s, default 240. No work to exceed 240 Mb/s; if the encoder tops
  out lower, its maximum becomes the default.
- Keyframes: IDR every 10 frames.
- Colour range: full by default.
- Transport: MPEG-TS over UDP (RTP not planned).
- Network: fixed IP 192.168.2.254/24. Streams to the PC that requests it.
- PC tool: `mirrorctl`, with `--video copy` and `--video x265` (arbitrary
  CRF or bitrate), plus FFV1 for mode B.
- Mode A encoder (2026-12-09, after Phase 6 found hardh264 intra-only):
  extend hardh264 in Phase 6b: fix the upstream bugs (no deadlock
  permitted), add Intra 16×16 and simple P frames (integer-pel ME,
  P_16x16 + P_Skip), and make **one core** handle 1080p30 (one slice per
  frame, up to ~50 % of the LUTs) rather than several slice-parallel cores.
- Stream loss protection (2026-12-11): offer **both** stream formats,
  chosen per `start`: plain MPEG-TS over UDP (no retransmission; any
  `ffmpeg udp://` or VLC can receive it) and a retransmission mode spoken
  by `mirrorctl` (a sequence header ahead of the TS packets, NACKs on UDP
  5000, re-sent zero-copy from the DDR rings). Both are PS software; no
  PL cost. Details: docs/phases/05-capture-plumbing.md.
- MAC address (2026-12-11): any valid unicast MAC that works. The pump
  uses the board's factory MAC from the QSPI OTP (Digilent OUI), else a
  fixed locally administered one; no device-DNA derivation needed.
- Mode A core architecture (2026-12-11, docs/h264-core.md §8):
  - new Verilog CAVLC (4 coefficients in, **K = 2** levels per cycle) and
    a word-per-cycle packer with emulation prevention; the fork's
    `h264cavlc`/`h264tobytes` stay as references and in the old core;
  - **input via DDR**: the colour converter writes the frame MB-tiled to
    DDR and the core reads it back; supersedes "no input frame buffer"
    (§3);
  - Phase 6b's exit criterion stays 1080p30, but the core is built for
    1080p60 headroom: **one 100 MHz clock** (75 MHz only as a fallback
    note), K = 2, DDR input buffer;
  - deferred as optional: SATD mode decision (Phase 9) and a P_Skip
    bypass of the transform loop (Phase 11 or 9).
- Phase 6b exit, P frames (2026-12-11, user): **even integer MVs
  suffice** (odd MVs with bilinear chroma follow, non-blocking); long-
  sequence conformance (300 frames, IDR 10) **at small sizes only**,
  1080p as short smoke runs.
- 1080p60 passthrough (2026-12-11, Phase 2 go/no-go): **viable**, no
  fallback. On the board: 0 symbol errors, eyes 6-9 taps per lane (78 ps
  taps, ~8.6-tap UI) at 1080p60/50 from a PC source
  (docs/phases/02-results.md). Soak: 2.6 h at 1080p60, 0 errors.
- Phase 5 exit (2026-12-11, user): bit-exact audio is **not** required.
  `mirrorctl record` must capture working, intact-sounding audio; the
  decoder already shows clean counters on the board (Phase 4 D3), and
  bit-exactness is checked in simulation/host tests where it's cheap.
- 44.1/32 kHz audio (2026-12-11, user): sent unresampled as SMPTE 302M
  with the true PTS; the real rate is in the PMT `PMAI` descriptor and
  `status` (`aud_hz`); `mirrorctl` relabels with
  `asetrate=R,asetpts=PTS*R/48000` (docs/protocol.md).
- `mirrorctl` v1 behaviour (2026-12-11, user): `--port` is the control port
  before the command and the stream port after `start`/`record`; a sample-
  rate change mid-recording starts a new file (`name-2.mkv`, …); a video
  stream, when present, is copied into the MKV.

- Mode A core size and clock (2026-12-11, user): the "≤ ~50 % of the
  LUTs" limit for the one-core decision above is **relaxed**. It was a
  proxy for "small enough to place and route". The real goal is that the
  core fits and closes timing at **whatever clock is sufficient for
  1080p60**, not 100 MHz per se. Refined the same day: the Phase 6b
  target is the **group-average** clock (cycles/MB averaged over an IDR
  group through the DDR input buffers) **plus ~10 % margin, ≈ 72 MHz**
  (floor ≈ 63–66 MHz with today's ~129 cycles/MB P frames); overruns get
  a defined frame drop (Phase 7). The per-frame target (every frame in
  1/60 s, ≈ 91 MHz) is the longer-term goal ("Later TODOs (timing)").
- Mode A + mode B (2026-12-11): **two bitstreams**; mode B (JPEG-LS) is
  parked for now (user).
- Phase 6b exit (2026-12-11, user): formal proofs of the arbiters and
  schedulers and the ≥ 10⁸-macroblock stress run are **not** exit
  criteria (TODO list); odd MVs and the coarse search are on the TODO
  list too.
- Mode A video payload (2026-12-11, user): the CPU copies the compressed
  NAL bytes into the datagram slots, option (b) of the Phase 7 analysis
  (docs/phases/07-results.md, "PS side"). GEM's 6 descriptors per datagram
  are too few for zero-copy of 7 TS packets. A PL TS packetizer would cost
  fabric the core needs. This is compressed data only: the ARM still never
  touches pixels. Re-sends stay zero-copy from the slots. Measure the cost
  with the UART `copybw` command at bring-up.
- FCLK0 at 90.91 MHz (2026-12-13, user): the PS fabric clock FCLK0
  (`aclk`: GP0 registers, cap_audio, HP writes of the video half) drops
  from 100 MHz to 90.91 MHz (IO PLL 1000 MHz / 11) for timing slack and to
  allow cap_audio's FIFOs in BRAM. The pump sets the divider at boot; the
  vendored ps7_init stays unmodified. Bandwidth is ample (1080p60 input
  ~188 MB/s vs 727 MB/s peak on a 64-bit HP port). Routes are judged with
  `--freq 90.91`.
- FCLK0 may go lower (2026-12-15, user): "I don't care about reducing FCLK0
  even more if the DDR still has sufficient bandwidth". Floor IO PLL / 14 =
  71.43 MHz: the video half's writer needs 3.0 clocks per 16 pixels against
  7.7 available at 1080p60 (2.6x), the HP port peaks at 571 MB/s against
  259 MB/s in an active 1080p60 line. `rtl/top/bitstream.sh` accepts aclk
  down to 71.43 and names the divider (12, 13 or 14); the pump's
  `FCLK0_DIV0`/`FCLK0_HZ` follow. Still a board question: HP write latency
  (07-results "DDR write rate", MAXO).
- clk_core may route down to 63.31 MHz (2026-12-15, user): 1080p60 with no
  margin (after the s2_quant stages); 71.67 (1080p60 + 10 %) stays the aim.
  `rtl/top/bitstream.sh` passes 63.31–71.67 with a warning.
  **Superseded 2026-12-16 (user):** clk_core is **71.43 MHz** from cp35 on (msys
  moved to the bank-35 PLL, VCO 1000 / 14; the IDELAYCTRL reference is exactly
  200.0 MHz), freeing the bank-35 MMCM for HDMI OUT; bitstream.sh's target
  follows (63.31 stays the floor).
- Board IP 192.168.2.254/24 (2026-12-15, user): 192.168.1.0/24 is another
  network at the user's; the recording host is 192.168.2.100/24 on the
  board's port. Compiled into pump (`sw/pump/app.h`); mirrorctl's default.
- Phase 7 exit runs (2026-12-15, user): run from one board-test package
  (`tools/boardtest/exit.sh`): colour acceptance (`--pattern`), CBR on
  desktop/film/game, x265 at a CRF and at a bitrate, and a 1-hour A/V-sync
  recording. **No overnight passthrough soak** (with the TV on) as a Phase 7
  gate; the drop-out fixes' soak in docs/phases/03-dropout-survey.md §7.8 is
  dropped too.
- Passthrough TV drop-outs (2026-12-15, user): fix on master, in one
  bitstream with runtime switches (docs/phases/03-dropout-survey.md §7):
  sink HPD qualified for 99 ms before it starts the 200 ms source drop,
  RX/TX reset from the clock supervisor instead of the raw MMCM lock, a
  separate TX reset, sticky diagnostics; all on at power-up. Goes straight
  into mode A (no separate passthrough board test first); the passthrough
  bitstream is built on the VM with the original nextpnr. MMCM bandwidth
  (T4) only on counter evidence.
- Mode A timing/area rules (2026-12-13, user): a timing fix never deepens
  logic (no LUT-level regression against master). Area work lowers LUTs
  with no delay increase on critical and near-critical paths and only a
  mild increase elsewhere. The SAD adders of `s1_sad64` move into DSP48E1
  SIMD (FOUR12) as an option (`SAD_DSP`), first as a host-routed
  experiment. The capture placement region (`b.`, `fe.`) is widened from
  cp20 on.
- HDMI OUT clocking (2026-12-16, user): the TV drop-outs happen only with mode
  A images; the x5 serial clock (742.5 MHz at 1080p60) ran on a BUFG rated
  464 MHz (DS187, -1). HDMI OUT moves to Xilinx's OSERDES clocking: bank 35's
  MMCM (LOW bandwidth, its own DRP classes) → **BUFIO** (x5) + **BUFR / 5**
  (x1 and the TX-side logic, which gets a floorplan region in clock region
  X1Y2), via a TX elastic buffer from the RX clock domain (tx_cdc). Agents B,
  C, D (docs/phases/data/tx-B/C/D.md). The passthrough stays a symbol-exact
  repeater (fixed latency, ~12 pixel clocks more). 1080p60 HDMI out of a -1
  part stays out of spec (BUFIO 600 MHz, OSERDES 950 Mb/s): the goal is the
  most margin the silicon allows.
- Drop-out diagnostics in mode A (2026-12-16, user): only for diagnostic
  images, and trimmed: `DIAG = 2` (hdmi_diag LITE, 128 bits: the counters the
  TV question needs plus the TX clock status; 265 FF instead of 701).
  Production images: `DIAG = 0`, or `2` while the TV question is open.
- Floorplan (2026-12-16, user): `u_cavlc` must not overlap `u_mbw`; the
  capture rectangle keeps y 0–99 (D93h+: shrinking it with the full
  diagnostics did not place); S3 re-split for the CAVLC growth (D93i: u_mbw
  group x 119–140, u_cavlc group x 141–186, y 100–156).
- CAVLC speed-up (2026-12-16, user): **option A** (K = 4 levels per token,
  4-code run walker, trims T1/T2, 13-bit level path, merged header words;
  S3 +1,189 LUT; byte-identical streams). K = 3 (T3) not merged, documented
  in docs/phases/data/cavlc-k4-trim.md for later; the header merge can be
  removed for −213 LUT if area is needed. No quality levers (I-frame caps,
  shorter IDR periods) to save cycles: the bitrate budget is for quality.
- Toolchain (2026-12-16, user): one combined fork branch (`cp35-nextpnr`:
  BUFR sites for the xc7z020, OSERDES/ISERDES timing from DS187, PS7 timing
  from X-Ray's PSS2.sdf, the board-measured clock tree) and a meatbag-18a
  fork of `nextpnr-xilinx-meta`; pinned once a package routes. cp35/cp36
  run two flows side by side to judge the clock-tree model and its
  bram-place pass (on vs off).
- VM (2026-12-16, user): two heavy jobs at a time (`build/heavy.sh`, the
  second slot only with ≥ 2.5 GB free).

No open questions at the moment.
