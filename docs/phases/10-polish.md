# Phase 10: Polish

**Goal:** make the mirror dependable for everyday use.

**Depends on:** Phases 7 and 8.
**Status:** not started.

## Steps
- [ ] `mirrorctl`: complete the CLI for every setting (mode, rate control,
  bitrate, QP limits, IDR interval, range, NEAR, frame rate, EDID profile),
  `status` with live statistics, clear errors.
- [ ] Settings persisted on the board (config file on the SD card,
  including the network address).
- [ ] Robustness:
  - source unplug/replug;
  - resolution, refresh or colour-format changes mid-stream;
  - network loss and recovery;
  - PC disappearing (keepalive timeout);
  - long soak tests (hours) in both modes.
- [ ] Latency measurement: glass-to-glass for passthrough and for the
  live stream.
- [ ] Documentation: user guide (setup, recording recipes), protocol docs
  complete, build instructions current.

## Exit criteria
- Multi-hour recordings in both modes without intervention, across
  hot-plug and mode changes.
- Documentation good enough to rebuild and use the system from scratch.
