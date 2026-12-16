# Phase 10: Polish

**Goal:** make the mirror dependable for everyday use.

**Depends on:** Phases 7 and 8.
**Status:** not started; some items done during Phase 7 (ticked below). Revised 2026-12-15.

## Steps
- [ ] **Standalone boot** (no JTAG, no dev PC): SD card with U-Boot SPL (ps7_init), the mode A
  bitstream (PCAP) and the pump; today every board run loads over JTAG (`tools/boardtest`). Phase 0's
  SPL work is the base; `ps7_pre_config` / `post_config` around the PCAP load as `modea.tcl` does.
- [ ] `mirrorctl`: complete the CLI for every setting (mode, rate control,
  bitrate, QP limits, IDR interval, range, NEAR, frame rate, EDID profile),
  `status` with live statistics, clear errors.
- [ ] Settings persisted on the board (config file on the SD card,
  including the network address: compiled in as 192.168.2.254/24 since 2026-12-15, PLAN §13).
- [ ] Robustness:
  - source unplug/replug; the cold-start HPD TODO (PLAN "Later TODOs (HDMI)");
  - resolution, refresh or colour-format changes mid-stream (seen on the board: the PC switched
    1080p60 → 1080p24 during playback; the encoder followed, 3 audio discontinuities; make the
    TS signal it cleanly and the recording keep going);
  - [x] no audio from the source: the pump sends 302M silence (ca7f578; on the board 2026-12-16:
    59.9 s of silence, no jumps, capture clock locked to the PTS register);
  - TV drop-outs on the passthrough: fixes F1–F3 are in the mode A and passthrough bitstreams
    (03-dropout-survey §7–8); the passthrough build's sticky counters (`hdmi_status.py --diag`)
    classify any that remain;
  - network loss and recovery;
  - PC disappearing (keepalive timeout);
  - long soak tests (hours) in both modes (not a Phase 7 gate: user, 2026-12-15).
- [ ] Latency measurement: glass-to-glass for passthrough and for the
  live stream.
- [x] Board test and integration package (`tools/boardtest`: JTAG load, recording, stream checks,
  colour pattern, A/V sync, Phase 7 exit runs).
- [ ] Documentation: user guide (setup, recording recipes), protocol docs
  complete, build instructions current.

## Exit criteria
- Multi-hour recordings in both modes without intervention, across
  hot-plug and mode changes.
- Documentation good enough to rebuild and use the system from scratch.
