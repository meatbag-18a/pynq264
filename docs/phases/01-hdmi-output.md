# Phase 1: HDMI output

**Goal:** drive the PYNQ-Z1's HDMI OUT port from the PL with a generated
test pattern and test-tone audio. This builds and proves the transmit half
(TMDS encoding, serialisation, data islands) that passthrough and every
later phase rely on.

**Depends on:** Phase 0 (toolchain, OSERDES/MMCM spike, HDMI OUT pinout).
**Status:** not started.

## Steps
- [ ] Video timing generator (CEA-861 720p60 and 1080p60: 74.25 /
  148.5 MHz pixel clock), with sync, data enable, and the active and blanking
  regions.
- [ ] Test-pattern generator (colour bars, ramp, moving element to spot
  dropped frames).
- [ ] TMDS 8b/10b encoder (DVI video and control periods) with a cocotb
  test against a reference model.
- [ ] 10:1 serialiser: `OSERDESE2` master/slave pair per lane, `TMDS_33`
  outputs, clocked from an MMCM (×1 and ×5 pixel clock).
- [ ] 720p60 on a real monitor, then 1080p60.
- [ ] HDMI data islands:
  - preambles and guard bands;
  - TERC4 encoding and BCH ECC;
  - packet scheduler in horizontal blanking.
- [ ] Packets: AVI InfoFrame (RGB full range, matching the plan's default),
  Audio InfoFrame, Audio Clock Regeneration (N/CTS for 48 kHz), Audio
  Sample Packets.
- [ ] 1 kHz 48 kHz-LPCM test tone through the data islands.
- [ ] Constraints: HDMI OUT pins (`constraints/`), clocks.

## Exit criteria
- 1080p60 colour bars plus a clean 1 kHz tone on a real TV/monitor, stable
  for an extended run.
- The display reports 1920×1080@60, RGB, full range.

## Notes
- hdl-util/hdmi (open source, with audio data islands) is a useful
  reference for packet formats and timing.
- The TX path written here is replaced in Phase 3 by a symbol-level
  repeater for passthrough. The data-island *generator* is kept for test
  modes and reused in testbenches.
