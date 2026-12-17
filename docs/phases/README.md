# Implementation phases

Each phase has its own file with a goal, its dependencies, a step
checklist (`- [ ]` → `- [x]` as work lands) and exit criteria. Each phase
ends with a result you can demonstrate. Every RTL block is simulated
(cocotb) before it goes on hardware. Measurements go in a matching
`NN-results.md` next to the phase file.

The design itself (and the decisions log) is in [PLAN.md](../../PLAN.md).

| # | Phase | Delivers | Depends on | Status |
|---|---|---|---|---|
| 0 | [Platform and boot chain](00-platform-and-boot.md) | Open toolchain, U-Boot SPL + ps7_init, DDR test, bare-metal UART/GbE (≥ 900 Mb/s UDP), SERDES spike at 742.5 MHz | — | **in progress** (toolchain; board facts, PS7/GP0, DDR, U-Boot over JTAG proven on this board by audio-mechanic and copied in) |
| 1 | [HDMI output](01-hdmi-output.md) | 1080p60 test pattern + test tone on HDMI OUT | 0 | **done** (720p60/1080p60 + tone on a TV, 2026-12-10; long soak open) |
| 2 | [HDMI input](02-hdmi-input.md) | Error-free 1080p60 receive; **go/no-go for 1080p60** | 0 (1 helps) | **go: 1080p60 viable** (2026-12-11: 0 errors, eyes 6-9 taps; 2.6 h soak clean) |
| 3 | [Passthrough](03-passthrough.md) | Bit-exact 1080p60 mirror with audio; capture tap | 1, 2 | **works on the board** (2026-12-11: 1080p60 + audio, hot-plug, all clock classes, 2.6 h soak; open: cold-start HPD TODO) |
| 4 | [Data-island and audio decode](04-audio-decode.md) | Bit-exact LPCM + PTS, InfoFrames | 3 | **done** (D3 on hardware 2026-12-11; bit-exact comparison deferred to the Phase 5 exit, user decision) |
| 5 | [Capture plumbing and MPEG-TS](05-capture-plumbing.md) | DDR rings, PS TS mux, UDP, control port, `mirrorctl` v1 (audio only) | 0, 4 | **exit met on the board** (2026-12-11: real HDMI audio recorded with `mirrorctl`) |
| 6 | [hardh264 evaluation](06-hardh264-evaluation.md) | Quality/bitrate/resource numbers; **go/no-go for mode A** | 0 (parallel with 1–5) | **done**: go for mode A (the Phase 6b core runs on the board in v0.1) |
| 6b | [hardh264 extensions](06b-hardh264-extensions.md) | Upstream bugs fixed (no deadlock), Intra 16×16, P frames (P_16x16/P_Skip, integer ME), one core for 1080p30 | 6 | **done** (P&R in Phase 7: routed at 74.88 MHz, ~65 % of the LUT positions; stress/formal/`repro.sh` remain as later TODOs) |
| 7 | [H.264 1080p30 on hardware](07-h264-1080p30.md) | Mode A: H.264 + lossless audio, CBR ≤ 240 Mb/s, `mirrorctl` copy/x265 | 3, 5, 6, 6b | **complete** (2026-12-16, tag `v0.1`; exit runs on the board pass, game step skipped by the user) |
| 8 | [JPEG-LS mode](08-jpegls-mode.md) | Mode B: lossless / NEAR ≤ 2, FFV1/x265 recording | 3, 5, (7) | not started |
| 9 | [H.264 quality improvements](09-h264-quality.md) | Phase 6's improvement list, re-measured | 6, 7 | started (rate-control pumping fix confirmed on the board; colour range override passed on the board (cp31 E7, bt36); `qp_min`) |
| 10 | [Polish](10-polish.md) | Robustness, full CLI, latency, docs | 7, 8 | not started (board-test package and audio silence done; silence confirmed on the board) |
| 11 | [H.264 1080p60](11-h264-1080p60.md) | Mode A at 1080p60 (one core, `frames=all`) | 7, 9 | **largely working on the board** (2026-12-15: 60 fps, no dropped frames at 100/240 Mb/s; hard content and the exit runs at 60 fps open); CAVLC speed-up for dense I frames merged 2026-12-16 (cp36) |

Phase 6 needs only the toolchain, so it can run in parallel with Phases 1–5.
That's worth doing early, since it decides the main recording path.
