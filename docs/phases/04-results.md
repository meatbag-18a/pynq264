# Phase 4 results: data-island and audio decode

## D1: data-island decoder (2026-12-10)

`rtl/hdmi/hdmi_island_dec.v` = `hdmi_pkt_ecc.v` (framing, BCH) +
`hdmi_pkt_parse.v` (packets), on the capture tap (`tap_isl`,
`tap_isl_start`, `tap_isl_nib`). Not yet in `hdmi_passthrough_top`; no
place-and-route yet (D2).

### Design notes
- Framing: a packet starts at an island's first character, 32 characters
  after the previous packet, or at a channel 0 bit 3 marker. A marker that
  disagrees with the count, or an island ending inside a packet, counts in
  `cnt_frm`; a cut-short packet is dropped.
- BCH: syndromes accumulated while the packet arrives; the header code is
  the subpacket code shortened by 32 bits, so one 64-entry syndrome table
  corrects all five words, one per clock. g(x) = 1 + x^6 + x^7 + x^8 has the
  factor (1 + x), so every double error gives a syndrome no single error
  gives (checked exhaustively in Python for all 2016 pairs): double errors are
  never miscorrected.
- Uncorrectable header: packet dropped (`cnt_hdr_bad`). Uncorrectable
  subpacket: an audio sample is still emitted as received with flag
  `aud_flags[10]`, so the sample count stays right; an InfoFrame needing
  that subpacket is rejected (`cnt_*_bad`); ACR uses the first good
  subpacket.
- Sample rate: fs = `ref_khz` x 1000 x N / (128 x CTS) by a sequential
  multiply/divide (~70 clocks after each ACR); `fs_code` is the CEA-861 SF
  code of the standard rate within 1 %. `ref_khz` is the TMDS clock in kHz
  (`rx_clock_ctrl.tmds_khz`); with 0 the PS can compute fs from N/CTS.
- Latency: a sample appears 8 clocks after its packet's last character.

### Simulation

`sim/hdmi/run.py island_dec` (unit, nibble streams from
`hdmi_model.packet_nibbles`):

| Test | Result |
|---|---|
| `clean_stream`: 188 packets (400 samples, 1-4 per packet, ACR, AVI, AIF, null, GCP, SPD), 1-3 packets per island | samples, flags, both 192-bit channel status blocks, N/CTS, 48000 Hz, InfoFrame bytes and all counters exact; fs for 32k / 44.1k / 48k / 96k, unknown ref, off-nominal (50914 Hz -> code 0) |
| `single_bit_errors`: same stream, 153 header and 538 subpacket single-bit errors over all 32 / 64 positions | all corrected, output identical, `cnt_hdr_corr` / `cnt_sub_corr` exact |
| `double_bit_errors`: 40 headers, 47 subpackets | all detected, none miscorrected; headers dropped; samples marked with data as received; bad AVI rejected, AVI with a bad subpacket beyond its length kept; ACR from the next good subpacket, all-bad ACR counted |
| `parity_checksum_framing` | IEC 60958 parity errors flagged and counted, sample_flat, layout 1 dropped, AVI/AIF checksum errors, truncated island, missing and stray start markers (4 framing errors), early and missing B flags |

`sim/hdmi/run.py island_e2e`: `hdmi_tx_core` (SIM_SMALL) -> serialisers ->
lanes (900 / 200 / 3100 ps skew, 200 ps jitter) -> RX PHY models ->
`hdmi_rx_core` -> `hdmi_repeater`, decoder on the tap, `ref_khz` = 148500:

| Check | Result |
|---|---|
| Samples | 340 consecutive `tone_1k.hex` values, L = R, none missing |
| B flags / channel status | B every 192 frames, on ROM entry 47 as the source's framing implies; `cs_l` = `cs_r` = bits 2, 25, 32, 33, 35 |
| ACR | N 6144, CTS 148500 -> 48000 Hz, code 3 |
| InfoFrames | AVI (35 received) and Audio InfoFrame (35) bytes exact |
| Errors | framing, ECC (corrected or not), parity, checksum, B, other-type counters all 0 |

Full suite (`sim/hdmi/run.py`, all 10 benches, 15 tests): all pass, 5 min 9 s.

### Synthesis (Yosys `synth_xilinx -flatten`, no P&R)

| Module | LUT | FF | CARRY4 | MUXF7/F8 | DSP / BRAM |
|---|---|---|---|---|---|
| `hdmi_pkt_ecc` | 538 | 769 | 59 | 4 / 2 | 0 / 0 |
| `hdmi_pkt_parse` | 1112 | 2087 | 107 | 24 / 12 | 0 / 0 |
| `hdmi_island_dec` (both) | 1653 | 2856 | 166 | 30 / 13 | 0 / 0 |

3.1 % of the 7020's LUTs and 2.7 % of its FFs. Most FFs are stored state:
correction queue and shift registers (576), the parser's packet copy (224),
four 192-bit channel status registers (768), two InfoFrames (496), and the
counters. Only warnings: register arrays mapped to FFs (intended).
