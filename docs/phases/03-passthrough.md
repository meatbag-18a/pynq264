# Phase 3: Passthrough

**Goal:** mirror HDMI IN to HDMI OUT **bit-exact**, audio and all InfoFrames
included, by re-serialising the received 10-bit TMDS symbols unchanged
(a symbol-level repeater). Passthrough must never depend on the capture
path, which later phases attach as a tap.

**Depends on:** Phases 1 and 2.
**Status:** passthrough works on the board (2026-12-11): 1080p60 with
audio, hot-plug on both ends, resolution changes across all MMCM classes,
0 symbol errors. Open: a ~1 s HPD low after configuration (cold-start
issue), the multi-hour run, and the known-signal audio check (Phase 4 D3).
The optional EDID proxy is written and simulated, not yet integrated.
See [03-results.md](03-results.md).

## Steps
- [x] Repeater: deskewed RX symbols → TX `OSERDESE2`, clocked from the
  recovered pixel clock, a few clocks of latency, no frame buffer.
- [x] Clean behaviour on loss of lock or a mode change: blank the TX
  (or show a defined "no signal" state), re-lock, resume without a reboot.
  - [x] Loss of lock / source unplugged: blanking control tokens, RX
    MMCM watchdog, automatic re-scan and re-lock (simulated).
  - [x] Mode changes across pixel-clock classes: the RX MMCM is
    reprogrammed over the DRP from the measured TMDS clock, 15-240 MHz in
    four classes, one bitstream (`rx_clock_ctrl`, `mmcm_drp`; simulated,
    DRP values checked against the bitstream writer).
- [x] HPD handling: source unplug/replug, sink (monitor) unplug/replug.
  (Sink HPD changes pulse the source HPD low for 200 ms.)
- [ ] Optional: proxy the downstream monitor's EDID (filtered to the
  supported modes) instead of the fixed EDID.
  - [x] `edid_proxy` + `ddc_master` RTL, `edid_i2c` external-memory mode,
    bench against five monitor EDIDs and the failure cases, bit-exact with
    a Python model; synthesis-only check (2026-12-11).
  - [ ] Integration in `hdmi_rx_board.v` (plan in
    [03-results.md](03-results.md), "EDID proxy").
  - [ ] Hardware test with the TV and a PC monitor.
- [x] A tap interface for capture: decoded pixels + timing, and
  data-island symbols, exposed as streams for Phases 4–8.

## Exit criteria
- PC → board → monitor at 1080p60 with audio, no visible artefacts, over a
  long run.
- Survives hot-plug on both ends and resolution changes at the source.
- Audio passes through intact, checked by ear and with a known test signal.
