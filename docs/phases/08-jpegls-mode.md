# Phase 8: JPEG-LS mode (mode B, lossless / near-lossless)

**Goal:** the second capture mode: RGB 4:4:4 JPEG-LS, lossless whenever a
frame fits the GbE budget and otherwise near-lossless with a hard bound
(every sample within ±1 or ±2), with every frame flagged. `mirrorctl` can
record it as a lossless FFV1 archive or encode it with x265 as the only
lossy step.

**Depends on:** Phases 3 and 5. Phase 7 too, for the mode switching and
the shared resources.
**Status:** not started. Revised 2026-12-15 with what Phase 7 taught (notes below).

## Steps
- [ ] JPEG-LS encoder core: regular and run mode, context modelling, Golomb
  coding, NEAR parameter, line-interleaved RGB.
  - Bit-exact against CharLS on the corpus, for lossless and for
    NEAR = 1/2. WangXuan95/FPGA-JPEG-LS-encoder and UH-JLS can be reused or
    studied.
- [ ] K = 4 column-tile splitter; four encoder instances; output merger.
- [ ] Per-frame policy:
  - lossless → NEAR = 1 → NEAR = 2 depending on budget and buffer level;
  - frame flags;
  - drop (and flag) a frame only if NEAR = 2 would still overflow the DDR
    buffer;
  - maximum NEAR and frame rate (60 or 30) configurable.
- [ ] Mode B UDP framing (records: stream type, frame number, tile, length,
  PTS, flags, CRC), documented in `docs/protocol.md`. The PS builds the
  headers, with zero-copy payload.
- [ ] `mirrorctl --mode jpegls`:
  - receive and reassemble, decode with CharLS, stitch tiles, check CRCs on
    frames flagged lossless;
  - record to `--video ffv1`, `--video x265` (4:4:4 / 10-bit options), or
    raw JPEG-LS;
  - per-recording stats (% lossless / NEAR = 1 / NEAR = 2 / dropped).
- [ ] Mode switching: **two bitstreams** (mode A alone fills ~65 % of the LUT
  positions and needed a floorplan to route; mode B will need its own floorplan), switched by the
  pump through the PS's PCAP (devcfg) from a bitstream in DDR: no Linux, so the pump does the
  pre_config fence, the PCAP transfer and post_config itself (today JTAG does it:
  `tools/boardtest/modea.tcl`). Where the bitstreams come from (SD card, QSPI, or uploaded over the
  control port) is part of Phase 10's standalone boot. The passthrough drops for about 1 s.

## Notes from Phase 7 (2026-12-15)
- **Front end:** mode A's video half converts to YCbCr 4:2:0 (fe_csc, fe_ds). Mode B needs RGB 4:4:4
  unconverted: reuse the tap, the frame logic (fe_frame) and the DDR writer, not the converter.
  Keep the source's range as is and flag it (the PC sends full-range RGB unlabelled; mode A has
  `in_range` for that), so "lossless" means the source's codes.
- **DDR:** RGB 4:4:4 1080p60 is 373 MB/s of input writes, plus the encoders' reads. FCLK0 runs at
  76.92 MHz in v0.1 (the HP port peaks at 615 MB/s at 64 bit); plan the HP port use and FCLK0 (PLAN
  §13 allows / 12 … / 14) together.
- **Network:** GbE carried 254 Mb/s with 0 loss; mode B wants ~900 Mb/s. The rtx window at that rate
  is 0.56 s (pump README): size the DDR slots for it. The host needs `net.core.rmem_max` raised.
- **Timing and P&R:** plan the floorplan from the start (docs/pnr-tips.md §4.2): one region per
  block, the capture side where mode A has it (x 119–183, y 0–103), no unconstrained block that talks
  across the chip. The pixel-clock side (148.5 MHz) of the tile splitter is the risky clock.
- **Audio:** the pump's silence (no HDMI audio → 302M zeros) applies to mode B's TS-carried audio too.

## Exit criteria
- Lossless 1080p60 desktop capture.
- Film/game content runs at NEAR ≤ 2 when needed, and every frame is
  flagged correctly.
- Every frame flagged lossless is verified bit-exact (CRC) on the PC.
