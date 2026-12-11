# Phase 4: Data-island and audio decode

**Goal:** decode HDMI data islands from the passthrough tap: recover the
audio as bit-exact 24-bit LPCM with hardware timestamps, and parse the
InfoFrames the capture path needs.

**Depends on:** Phase 3 (tap interface).
**Status:** in progress. RTL and benches done. The bitstream misses timing by
30 ps on an unchanged `hdmi_rx_core` path (see 04-results.md), and the
hardware check (D3) has not been run. D1: decoder (`rtl/hdmi/hdmi_island_dec.v`, `hdmi_pkt_ecc.v`,
`hdmi_pkt_parse.v`). D2: `hdmi_audio.v` in `hdmi_passthrough_top` (PTS
counter, audio FIFO, JTAG register and PCM capture). Results and the D3
procedure: [04-results.md](04-results.md).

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
- [x] Shared 90 kHz PTS counter (also used for video in later phases):
  `pts90k` (sysclk, exact 9/12500 accumulator) + `pts_sync` (Gray) into
  the pixel domain.
- [x] Audio FIFO with a PTS per sample block (`aud_fifo`: a header with the
  PTS of the first sample before each 192-sample block; never back-pressures,
  drops counted). Its read stream is the interface for the PS/DDR writer;
  the AXI side itself is Phase 5.
- [x] Register interface: current sample rate, InfoFrame contents, error
  counters, PTS, FIFO state, on JTAG (BSCANE2 USER2, `hdmi_status.py
  --audio`), plus a 16k-word PCM capture read over JTAG for the exit check.
  GP0 registers come with Phase 5.
- [x] Integrated in `hdmi_passthrough_top` on the capture tap only.
- [ ] Hardware exit check (D3): procedure in 04-results.md.

## Exit criteria
- PCM captured from a known source signal (e.g. a generated test file
  played by the PC) is **bit-identical** to the original. Check with a
  temporary readout path, e.g. JTAG/UART dumps, before Phase 5 exists.
- Sample-rate changes at the source are followed correctly.
