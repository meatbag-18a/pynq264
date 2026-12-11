# Phase 4: Data-island and audio decode

**Goal:** decode HDMI data islands from the passthrough tap: recover the
audio as bit-exact 24-bit LPCM with hardware timestamps, and parse the
InfoFrames the capture path needs.

**Depends on:** Phase 3 (tap interface).
**Status:** in progress. Decoder RTL and benches done (D1: `rtl/hdmi/hdmi_island_dec.v`,
`hdmi_pkt_ecc.v`, `hdmi_pkt_parse.v`; benches `island_dec`, `island_e2e`;
results in [04-results.md](04-results.md)). Not yet in `hdmi_passthrough_top`;
PTS counter, audio FIFO and register interface are next (D2).

## Steps
- [x] TERC4 decode, data-island framing, BCH ECC check and correction
  (with error counters). TERC4 decode is in `rx_decode` (tap); framing and
  BCH(32,24)/(64,56) single-bit correction, double-bit detection in
  `hdmi_pkt_ecc`.
- [x] Packet parser (`hdmi_pkt_parse`):
  - ACR (N/CTS → sample rate: 32 / 44.1 / 48 kHz; also 88.2-192 kHz, from
    N, CTS and the TMDS clock in kHz on `ref_khz`);
  - Audio Sample Packets (IEC 60958 subframes → L/R 24-bit samples,
    channel status, validity), 2-channel layout only;
  - AVI InfoFrame: colour space (RGB/YCbCr), quantization range, VIC
    (stored as raw bytes with a checksum check; field decode in the PS);
  - Audio InfoFrame.
- [ ] Shared 90 kHz PTS counter (also used for video in later phases).
- [ ] Audio FIFO with a PTS per sample block, exposed to the PS/DDR.
- [ ] Register interface: current sample rate, InfoFrame contents, error
  counters. (The decoder exposes them as ports; wiring to JTAG/GP0 is D2.)

## Exit criteria
- PCM captured from a known source signal (e.g. a generated test file
  played by the PC) is **bit-identical** to the original. Check with a
  temporary readout path, e.g. JTAG/UART dumps, before Phase 5 exists.
- Sample-rate changes at the source are followed correctly.
