# Phase 3: Passthrough

**Goal:** mirror HDMI IN to HDMI OUT **bit-exact**, audio and all InfoFrames
included, by re-serialising the received 10-bit TMDS symbols unchanged
(a symbol-level repeater). Passthrough must never depend on the capture
path, which later phases attach as a tap.

**Depends on:** Phases 1 and 2.
**Status:** not started.

## Steps
- [ ] Repeater: deskewed RX symbols → TX `OSERDESE2`, clocked from the
  recovered pixel clock, a few clocks of latency, no frame buffer.
- [ ] Clean behaviour on loss of lock or a mode change: blank the TX
  (or show a defined "no signal" state), re-lock, resume without a reboot.
- [ ] HPD handling: source unplug/replug, sink (monitor) unplug/replug.
- [ ] Optional: proxy the downstream monitor's EDID (filtered to the
  supported modes) instead of the fixed EDID.
- [ ] A tap interface for capture: decoded pixels + timing, and
  data-island symbols, exposed as streams for Phases 4–8.

## Exit criteria
- PC → board → monitor at 1080p60 with audio, no visible artefacts, over a
  long run.
- Survives hot-plug on both ends and resolution changes at the source.
- Audio passes through intact, checked by ear and with a known test signal.
