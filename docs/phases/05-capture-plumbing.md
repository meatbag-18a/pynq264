# Phase 5: Capture plumbing and MPEG-TS

**Goal:** build the path from PL to network to PC that both capture modes
share:
- DDR ring buffers written by the PL;
- the bare-metal PS application muxing MPEG-TS;
- zero-copy UDP out of GEM0;
- the control port;
- `mirrorctl` v1.

It is proven end to end with audio only, before any video encoder exists.

**Depends on:** Phase 0 (bare-metal GEM/UDP) and Phase 4 (audio + PTS).
**Status:** not started.

## Steps
- [ ] PL: AXI writer → `S_AXI_HP0` → DDR ring buffers, plus an index FIFO
  (block address, length, PTS, flags) and an interrupt or poll interface
  for the PS.
- [ ] PS mux framework: descriptor rings for GEM0, building headers only.
  Payload is read by GEM DMA straight from the rings.
- [ ] MPEG-TS muxer:
  - PAT/PMT, PES, PCR derived from the 90 kHz PTS;
  - audio as SMPTE 302M LPCM;
  - null-packet padding (needed later for CBR).
- [ ] UDP control port 5000: `status`, `set`, `start` (stream to the
  requester's IP:port, default 5004), `stop`, keepalive/timeout.
- [ ] Network defaults: 192.168.1.254/24, MAC from the device DNA (or from
  the QSPI OTP if the board has a factory MAC).
- [ ] `docs/protocol.md`: the control protocol (plus the mode B framing,
  to be filled in during Phase 8).
- [ ] `mirrorctl` v1 (Rust, built on the recording PC): `status`, `set`,
  `start`/`stop` with keepalive, and `record` driving ffmpeg (audio → FLAC
  in MKV).

## Exit criteria
- `mirrorctl record` on the recording PC captures an audio-only MPEG-TS
  stream to MKV/FLAC, and the decoded audio is bit-exact against the
  source.
- The stream starts and stops cleanly on request, and stops by itself when
  keepalives stop.
