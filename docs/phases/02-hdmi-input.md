# Phase 2: HDMI input

**Goal:** receive HDMI on the PYNQ-Z1's HDMI IN port reliably: recover the
clock, align and deskew the three TMDS lanes, and decode the symbols. This
phase is the **go/no-go for 1080p60**. 1.485 Gb/s per lane is above the
datasheet limit of the XC7Z020-1's HR I/O, so it has to be proven on the
real board.

**Depends on:** Phase 0 (ISERDES/IDELAY/MMCM spike). Phase 1 helps: its TX
can feed IN over a loopback cable as a known source.
**Status:** in progress. RTL and cocotb benches done (2026-12-10). The
Phase 2 DVI re-encode bitstream misses timing since the DRP change and is
not pursued (user decision); the go/no-go runs on the Phase 3 bitstream,
which has the same receiver. **Go/no-go passed on the board
(2026-12-11): 1080p60 viable** (0 errors, eyes 6-9 taps; user decision);
2.6 h soak at 1080p60 with 0 errors. See
[02-results.md](02-results.md).

## Steps
- [x] EDID: I²C slave on DDC emulating a 256-byte EEPROM.
  - Advertises ≤ 1080p60, RGB 8-bit only, selectable RGB quantization
    range (the QS bit), and LPCM 2-ch 32/44.1/48 kHz.
  - Hot-plug detect (HPD) control.
- [x] Clock recovery: MMCM locked to the TMDS clock (×1 pixel, ×5 bit
  clock), lock and frequency detection.
  - One bitstream for 15-240 MHz pixel clocks: the MMCM is reprogrammed
    over the DRP per pixel-clock class (`rx_clock_ctrl`, 2026-12-10).
- [x] Per-lane `ISERDESE2` 1:10 + `IDELAYE2`; `IDELAYCTRL` reference clock.
- [x] Eye-centring calibration: sweep the IDELAY taps, find the error-free
  window on control tokens, centre in it, re-centre periodically or on
  error increase.
  - Done: re-centres on error increase (or on request); a periodic
    re-centre would glitch the passthrough, so it is not automatic.
- [x] Word alignment (bitslip on control tokens), then a lane deskew FIFO.
  - Done as a fabric gearbox that evaluates all 10 bit offsets in
    parallel during the eye scan (no ISERDES BITSLIP), and an 8-deep
    delay line per lane.
- [x] TMDS decode, video/control/data-island period detection.
- [x] Mode detection: H/V totals, active size, refresh rate, progressive
  or interlaced, reported over AXI-Lite.
  - Reported over JTAG for now (BSCANE2, `sw/jtag/hdmi_status.py`); the
    AXI-Lite view comes with the PS software (Phase 5).
- [x] Error counters per lane: invalid symbols, disparity errors, and
  later TERC4/BCH errors. (TERC4/BCH: Phase 4.)
- [x] Simple visual check: decoded pixels → Phase 1 TX (re-encoded).
  This is not yet bit-exact passthrough.

## Exit criteria
- Zero-error lock at 720p60 and 1080p60 from a PC source over hours.
  Error counters stay at 0.
- Eye margin (window width in taps) recorded per lane at 1080p60 in
  `docs/phases/02-results.md`.
- **Decision:** 1080p60 input is viable, or fall back to 1080p30/720p60
  passthrough. Update PLAN.md accordingly.
