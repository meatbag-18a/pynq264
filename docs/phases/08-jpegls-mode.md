# Phase 8: JPEG-LS mode (mode B, lossless / near-lossless)

**Goal:** the second capture mode: RGB 4:4:4 JPEG-LS, lossless whenever a
frame fits the GbE budget and otherwise near-lossless with a hard bound
(every sample within ±1 or ±2), with every frame flagged. `mirrorctl` can
record it as a lossless FFV1 archive or encode it with x265 as the only
lossy step.

**Depends on:** Phases 3 and 5. Phase 7 too, for the mode switching and
the shared resources.
**Status:** not started.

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
- [ ] Mode switching: both encoders in one bitstream if they fit, otherwise
  two bitstreams and a PCAP reload (passthrough drops for about 1 s during
  a switch).

## Exit criteria
- Lossless 1080p60 desktop capture.
- Film/game content runs at NEAR ≤ 2 when needed, and every frame is
  flagged correctly.
- Every frame flagged lossless is verified bit-exact (CRC) on the PC.
