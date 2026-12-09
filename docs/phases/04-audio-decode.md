# Phase 4: Data-island and audio decode

**Goal:** decode HDMI data islands from the passthrough tap: recover the
audio as bit-exact 24-bit LPCM with hardware timestamps, and parse the
InfoFrames the capture path needs.

**Depends on:** Phase 3 (tap interface).
**Status:** not started.

## Steps
- [ ] TERC4 decode, data-island framing, BCH ECC check and correction
  (with error counters).
- [ ] Packet parser:
  - ACR (N/CTS → sample rate: 32 / 44.1 / 48 kHz);
  - Audio Sample Packets (IEC 60958 subframes → L/R 24-bit samples,
    channel status, validity);
  - AVI InfoFrame: colour space (RGB/YCbCr), quantization range, VIC;
  - Audio InfoFrame.
- [ ] Shared 90 kHz PTS counter (also used for video in later phases).
- [ ] Audio FIFO with a PTS per sample block, exposed to the PS/DDR.
- [ ] Register interface: current sample rate, InfoFrame contents, error
  counters.

## Exit criteria
- PCM captured from a known source signal (e.g. a generated test file
  played by the PC) is **bit-identical** to the original. Check with a
  temporary readout path, e.g. JTAG/UART dumps, before Phase 5 exists.
- Sample-rate changes at the source are followed correctly.
