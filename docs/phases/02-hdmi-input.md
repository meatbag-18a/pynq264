# Phase 2: HDMI input

**Goal:** receive HDMI on the PYNQ-Z1's HDMI IN port reliably: recover the
clock, align and deskew the three TMDS lanes, and decode the symbols. This
phase is the **go/no-go for 1080p60**. 1.485 Gb/s per lane is above the
datasheet limit of the XC7Z020-1's HR I/O, so it has to be proven on the
real board.

**Depends on:** Phase 0 (ISERDES/IDELAY/MMCM spike). Phase 1 helps: its TX
can feed IN over a loopback cable as a known source.
**Status:** not started.

## Steps
- [ ] EDID: I²C slave on DDC emulating a 256-byte EEPROM.
  - Advertises ≤ 1080p60, RGB 8-bit only, selectable RGB quantization
    range (the QS bit), and LPCM 2-ch 32/44.1/48 kHz.
  - Hot-plug detect (HPD) control.
- [ ] Clock recovery: MMCM locked to the TMDS clock (×1 pixel, ×5 bit
  clock), lock and frequency detection.
- [ ] Per-lane `ISERDESE2` 1:10 + `IDELAYE2`; `IDELAYCTRL` reference clock.
- [ ] Eye-centring calibration: sweep the IDELAY taps, find the error-free
  window on control tokens, centre in it, re-centre periodically or on
  error increase.
- [ ] Word alignment (bitslip on control tokens), then a lane deskew FIFO.
- [ ] TMDS decode, video/control/data-island period detection.
- [ ] Mode detection: H/V totals, active size, refresh rate, progressive
  or interlaced, reported over AXI-Lite.
- [ ] Error counters per lane: invalid symbols, disparity errors, and
  later TERC4/BCH errors.
- [ ] Simple visual check: decoded pixels → Phase 1 TX (re-encoded).
  This is not yet bit-exact passthrough.

## Exit criteria
- Zero-error lock at 720p60 and 1080p60 from a PC source over hours.
  Error counters stay at 0.
- Eye margin (window width in taps) recorded per lane at 1080p60 in
  `docs/phases/02-results.md`.
- **Decision:** 1080p60 input is viable, or fall back to 1080p30/720p60
  passthrough. Update PLAN.md accordingly.
