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

## D2: PTS, audio FIFO, JTAG register and capture, integration (2026-12-10)

`rtl/hdmi/hdmi_audio.v` in `hdmi_passthrough_top` (`hdmi_rx_board
#(.AUDIO(1))`, design code 4), on the capture tap only: the decoder, FIFO
and capture logic have no path back into `rx_lane_align` -> `rx_deskew` ->
`hdmi_repeater` -> OSERDES. `hdmi_rx_top` (AUDIO = 0) is unchanged.

### Design
- **PTS** (`pts90k`, sysclk): 33-bit 90 kHz count, accumulator += 9 mod
  12500 per 125 MHz clock: exactly 90 kHz relative to the board oscillator,
  no long-term drift (only the oscillator's own ppm error). Gray register ->
  `pts_sync` (two flops + Gray-to-binary) in the pixel domain. sysclk is the
  PL's 125 MHz pin, independent of the PS and of the HDMI input.
- **TMDS kHz -> decoder `ref_khz`**: `cdc_hold` (sysclk copies into a hold
  register and toggles every 2^16 clocks; the pixel domain copies 2-3
  clocks after seeing the toggle).
- **Pixel clock -> sysclk** (`aud_cdc`): the decoded samples cross right
  after the decoder through a 32-entry distributed-RAM async FIFO (Gray
  pointers); each entry carries fs_code and a break marker (RX reset or a
  dropped sample). Only the tap registers, the decoder, this FIFO's write
  side and the pixel snapshot run on the recovered clock.
- **Audio FIFO** (`aud_fifo`, 1024 x 64 bit, 2 RAMB36): a header word before
  every block of 192 samples (one IEC 60958 channel-status block, 4 ms at
  48 kHz: 250 headers/s for the PS, and with a regular source every block
  starts on a B frame once the first does; per-sample B flags are kept, as
  SMPTE 302M needs them). Header: PTS of the first sample, sequence number,
  fs_code, B-on-first-sample, discontinuity flag, samples dropped since the
  previous header. Per-sample word: L, R, all 11 decoder flags (ECC,
  parity, V/U/C, B, flat), so block error status is derivable per sample.
  Fixed-length blocks rather than B-aligned ones so that a source with
  missing or wrong B flags still produces blocks; a block ends early on a
  drop, an fs_code change or an RX reset. No ready towards the decoder: a
  sample that does not fit is dropped and counted (`fifo_ovf`), and the
  next header says so. Write side sysclk (block building with the native
  PTS), read side any clock (first-word-fall-through
  `m_valid`/`m_data`/`m_ready`, for Phase 5's AXI writer); Gray pointers that
  are never reset.
- **Capture** (`aud_capture`, sysclk): normally drains the FIFO; on ARM,
  stores 16384 consecutive stream words (headers included, 16299 frames:
  0.34 s at 48 kHz) in 32 RAMB36 from the next block header. The capture
  thus checks decoder + FIFO + PTS tagging, the path Phase 5 will use.
  HOLD stops draining (FIFO overflow test).
- **JTAG** (`aud_jtag` on BSCANE2 USER2, IR 0x03; USER1 unchanged): a scan
  returns 1536 status bits, then capture words from the address in the
  previous scan's ctrl, 64 bits each; ctrl = the last 32 bits shifted in, so
  a bulk scan carries the next chunk's address. Status values are snapshots
  taken in the pixel and system domains on a SNAP command (each with a
  sequence number), read by the following scan, so nothing is torn.

### Register map (USER2; USER1's 576 bits and offsets unchanged, design = 4)

(Map version 2 since the board-run fixes: rows marked v2 below.)

ctrl (last 32 bits shifted in): [0] snapshot, [1] clear audio counters,
[2] arm capture, [3] (with [2]) start at once instead of at a header, [4]
FIFO hold, [5] release, [6] flush, [31:16] capture word address for the
next scan. USER1 `--clear` also clears the decoder counters.

| Bits | Field (domain) |
|---|---|
| 0-31, 32-39, 40-47 | magic "AUD4" 0x41554434, map version (2; 1 before the board-run fixes), capture RAM log2 depth (14) |
| 48-55, 56-63 | snapshot sequence numbers: system, pixel domain (differ = no pixel clock) |
| 64-96 | PTS (sysclk) |
| 104-123 | TMDS clock kHz (sysclk, from `rx_clock_ctrl`) |
| 128-129, 130, 136-159 | capture state (0 idle, 1 waiting for header, 2 filling, 3 done), FIFO hold, words captured |
| 160-191, 192-207 | FIFO words drained, FIFO level seen by the read side |
| 208-219 | v2: `aud_cdc` entries skipped at RX resets (sysclk, saturating; discontinuity, not steady-state loss) |
| 224-243, 244-246, 247-250 | fs_hz, fs_code, valid flags {AIF, AVI, ACR, CS} (pixel domain from here on) |
| 256-275, 288-307 | ACR N, CTS (pixel domain from 224 on, except 384-479) |
| 320-352, 360-379 | PTS in the pixel domain, TMDS kHz as the decoder sees it |
| 276-287 | samples dropped at the pixel -> sysclk crossing (`aud_cdc` full, saturating; v2: a fault, never in steady state) |
| 384-415, 416-447, 448-463, 464-479 | FIFO samples dropped, blocks written, level, high-water mark (sysclk snapshot) |
| 480-751 | decoder counters, 16 bits each: pkt, framing, hdr corrected, hdr bad, sub corrected, sub bad, parity, B, layout 1, ACR, ACR bad, AVI, AVI bad, AIF, AIF bad, null, other (v2: cleared only by a clear command, not by RX resets) |
| 752-783, 784-791, 792-799 | samples (32 bit), last other packet type, v2: RX resets since the last clear |
| 800-823, 832-855, 864-874 | last sample L, R, flags |
| 880-895 | v2: packets that continue an island without a start marker (information, not an error) |
| 896-919, 928-1151 | AVI InfoFrame HB0-HB2, PB0-PB27 |
| 1152-1175, 1184-1407 | Audio InfoFrame HB0-HB2, PB0-PB27 |
| 1408-1471, 1472-1535 | channel status bits 0-63, left and right |

Field table in code: `sw/jtag/audcap.py` (`AUDIO_FIELDS`), shared by
`hdmi_status.py` and the `audio_e2e` bench.

### Simulation (D2)

| Bench | Result |
|---|---|
| `pts` | 40 ms run (5,000,001 sysclk edges): PTS = floor(N x 9 / 12500) exactly at every checkpoint (3600 ticks, zero drift), 33-bit wrap once; Gray register never changed more than one bit; `pts_sync` at 148.5 MHz and 15 MHz: always the old or new value, monotonic, longest lag 3 destination clocks. The suite runs a 12 ms window (1.5M edges, same checks) |
| `aud_fifo` | `block_tagging`: 937 samples in bursts of 1-4 like the decoder, blocks 192/192/116 (fs change) /192/192/53, header PTS = PTS at the first sample, B and fs tags, seq exact. `overflow`: reader stalled, FIFO full at 1021-1024 words, every sample either delivered in order or counted in `ovf`, next header disc=1 with dropped = ovf. `reset_and_flush`: RX reset cuts the block (next header disc=1), flush empties the FIFO |
| `audio_e2e` | `hdmi_tx_core` -> lanes (skew, jitter) -> RX + repeater -> `hdmi_audio` (CAP_AW 8), driven through a BSCANE2 TAP model and decoded with `sw/jtag/audcap.py`: capture armed before lock, 256 words = blocks of 46 (fs code 0, before the first ACR) / 192 / 15, 253 tone samples exact and in order, B every 192, seq continuous, PTS spacing as expected; status 48000 Hz, N 6144 / CTS 148500, AVI / AIF / channel status exact, all error counters 0, snapshot sequence numbers consistent |

Host tools checked offline: `pcm_compare.py` on synthetic captures
(bit-exact found; 16-bit vs 32-bit references), and `hdmi_status.py
--capture` against a model of the USER2 register in place of OpenOCD (Tcl
generation, chunk addressing, parsing: 32 chunks, BIT-EXACT).

### Timing closure (RTL changes, no seed changes)

The D1 decoder had not been through P&R before. Changes made to reach the
numbers below:
- `hdmi_pkt_ecc`: "correctable syndrome" as two 256-entry constant tables
  instead of OR-ing 64 comparators (8 LUT levels -> 1).
- `hdmi_pkt_parse`: packet type decoded when the packet is loaded; channel
  status, B tracking, sample and parity counters moved one clock after the
  registered sample (they need only its flags); InfoFrame byte from a
  shift register instead of `sb[8*step]`; checksum verdict and the 248-bit
  InfoFrame copy enables registered; sample-rate zero tests registered and
  the 1 % classification split over two clocks.
- `hdmi_audio`: two register stages on the tap inputs, registered clear and
  command pulses, the pixel snapshot enabled per 64-bit group by replicated
  flops (`xil_ff_rep`, FDRE: Yosys merges identical inferred flops).
- `aud_fifo`: fill level and room flags registered (3 words of margin), drop
  statistics one clock later.
- `aud_capture`: 8 RAM banks, each with its own registered address/data copy;
  capture depth 16384 words (32 RAMB36) instead of 32768.

Then, to finish (builds 11-13):
- `hdmi_rx_core`: `rx_decode` takes a registered copy of the deskewed
  symbols (tap side only; the repeater takes `s0..s2` directly, so the
  passthrough is unchanged; one clock more tap latency).
- `aud_cdc`: samples cross to sysclk right after the decoder; `aud_fifo`'s
  block building moved to sysclk.
- `rx_lane_align`: the scan-end test `tap == 31` comes from a registered
  `tap_last`. tap only changes on leaving S_COUNT, in S_LOCK or on reset, and
  S_COUNT is entered through S_LOAD/S_SETTLE, so the scan is unchanged:
  `rx_chain`, `repeater`, `island_e2e` and `audio_e2e` report the same eye
  widths [6, 6, 6], offsets [3, 5, 0], deskew delays [1, 1, 0], latencies and
  lock times (to the clock) as before the change.

### Place and route (XC7Z020-1, openXC7, seed 1)

`build/hdmi/hdmi_passthrough_top/hdmi_passthrough_top.bit` (build 13,
2026-12-11). All clocks meet timing:

| Clock | Phase 3 | D2 | Required |
|---|---|---|---|
| Recovered pixel clock (`core.clk` = `aud.a.clk_px`) | 168.4 MHz | **162.63 MHz, PASS** | 148.5 MHz |
| sysclk (`clkctl.clk` = `aud.a.clk_sys`) | 149.5 MHz | 139.14 MHz, PASS | 125 MHz |
| raw TMDS clock counter (`rxp.tclk_g`) | 611.6 MHz | 482.39 MHz, PASS | 148.5 MHz |
| TCK USER1 (`js.tck`) | 564.7 MHz | 431.03 MHz, PASS | 100 MHz (JTAG runs at 6 MHz) |
| TCK USER2 (`aud.a.cap.rclk`) | - | 163.75 MHz, PASS | 100 MHz |

Utilisation (P&R):

| | LUT | FF | CARRY4 | RAMB36 | BUFGCTRL | BSCAN | MMCM |
|---|---|---|---|---|---|---|---|
| Phase 3 `hdmi_passthrough_top` | 7315 | 4244 | 342 | 0 | 6 | 1 | 2 |
| D2 `hdmi_passthrough_top` | 13111 (25 %) | 11495 (11 %) | 674 | 34 (24 %) | 7 | 2 | 2 |

The added ~5.8k LUT / 7.3k FF: decoder ~1.7k LUT / 2.9k FF (D1 estimate),
the JTAG register (1536-bit shift/capture), the two snapshots (~1.5k FF),
FIFOs, capture banks, PTS. RAMB36: 2 FIFO + 32 capture. The capture RAM and
the JTAG register are for the D3 check; Phase 5 tops can drop them
(`aud_capture`/`aud_jtag`) and keep the FIFO's read stream.

## Board run findings and fixes (2026-12-11)

First board run of the D2 bitstream (d36c531) in the Phase 3 mode sweep
(source: AMD GPU NUC; dumps `docs/phases/data/p3-mode-*.txt`). Passthrough
was fine in every mode; the decoder showed three problems. Fixed in RTL,
checked in simulation, rebuilt together with the EDID proxy (03-results.md)
and the 1 s post-configuration HPD low; pending a hardware recheck (D3).

**1. `framing` saturated at 65535 in every mode, packets decoded fine.**
Root cause: `hdmi_pkt_ecc` required the packet-start marker (channel 0
bit 3 = 0) on the first character of *every* packet and counted a missing
one as a framing error. HDMI marks only the first character of the data
island; this source sends islands of several packets, so every packet
after the first counted (hundreds per frame). Decoding itself was right:
after 32 characters the next packet starts anyway (ECC 0 errors on the
board). Fix: a missing marker is an error only on the island's first
character; packets that continue an island without a marker are counted in
`cnt_nomark` (information, map v2 bits 880-895). Genuine violations (no
marker at island start, a marker inside a packet, an island ending inside
a packet) still count. Bench `island_dec` `real_source_islands`: 30
islands of 1-18 packets (audio, ACR, null, GCP, AVI/AIF), 75 % marked only
on the first character: 174 packets, 99 unmarked continuations, framing
errors 0, all 400 samples exact; the three violations injected into
unmarked islands are still counted (3). The tap-side register stage in
`hdmi_rx_core` (b1ad602) sits in front of `rx_decode`, so every tap output
(`de/hsync/vsync/rgb/isl/isl_start/isl_nib/hdmi`, error flags) is delayed by
the same one clock: `isl_start` and `isl_nib` stay aligned.

**2. 640x480p60: 576 samples dropped at the pixel -> sysclk crossing
(`aud_cdc`).** Root cause: `full = (wptr - rptr_w) >= (1 << AW) - 1` was
evaluated at 32 bits (the integer operand widens the expression), so right
after each write-pointer wrap, until the synchronised read pointer wrapped
too, the 6-bit difference went negative = huge = "full". A packet with two
or more samples on consecutive clocks at a wrap lost the 2nd..4th; at
640x480 (31.5k lines/s for 44.1 kHz) many packets carry two samples, at
720p/1080p mostly one, so it showed only there. Fix: the fill level is an
AW+1-bit wire. With the old RTL the new `aud_cdc` bench's `steady_state`
test fails (55 samples dropped at 25.2 MHz over 60 wraps); with the fix 0 drops over ~60 pointer wraps each at
25.2 / 74.25 / 148.5 / 250 MHz in worst-case bursts (2-4 samples every 32
clocks). Also made robust across RX resets (clock stopped / glitching while
the MMCM is reprogrammed): no writes during the reset, the Gray write
pointer is rebuilt from the binary one, the reader jumps to the write
pointer while it sees the reset, and entries skipped that way are counted
separately (`cdc_skip`, v2 bits 208-219: a discontinuity, not a loss) from
`cdc_ovf` (FIFO full: now a fault, never in steady state). Bench
`clock_change_and_reset`: 8 clock changes (4 with deliberately corrupted
write pointers): every run in order, nothing stale, break marker on the
first sample after each reset, `ovf` 0.

**3. 1080p30: no ACR / AIF / samples 26 s after the switch (720p60 at the
same clock had audio).** Verdict: **most likely the source, not the
decoder.** Evidence: in the 1080p30 dump the decoder framed and decoded AVI
InfoFrames (165, checksum good) and GCPs (other = 165, last type 0x03) with
0 header/subpacket ECC errors, but saw not a single ACR (0x01), audio
sample (0x02) or Audio InfoFrame (0x84) packet, not even a bad one; AIF
goes through exactly the same InfoFrame path as AVI. A source that has
stopped its audio stream (e.g. the driver re-creating the HDMI audio
endpoint after a mode change, with nothing playing) stops ACR, AIF and
samples together, which is what the counters show. The decoder side was
checked with a mode-switch bench (`audio_e2e` `mode_change_recovers_audio`:
RX reset asserted, pixel clock stopped 20 us, restarted at 74.25 then
148.5 MHz with the new measured TMDS kHz, reset released, source running
throughout): audio returns by itself ~200 us after the reset, `ref_khz`
re-latched through `cdc_hold` (fs 24000 / 48000 from the new clock), tone
samples consecutive after a discontinuity-flagged header, no errors or
drops. To make the next board reading unambiguous, the decoder counters
are no longer cleared by RX resets (only by `--aclear` / `--clear`), the
RX resets since the last clear are counted (`rx_resets`, v2 bits 792-799),
and `hdmi_status.py` says "no ACR since the last RX reset". On the board:
after a mode change, start playback (`aplay`) again and check that ACR /
AIF / samples count up.

**4. Cold-start HPD (Phase 3):** source HPD now low for 1 s after
configuration (was 100 ms), see 03-results.md.

Status map version 2 (USER2 magic "AUD4", version 2): fields above,
existing bit positions unchanged (`sw/jtag/audcap.py`, `hdmi_status.py`
show the new fields when the version is >= 2).

### Simulation (board-run fixes + EDID proxy integration)

| Bench | Result |
|---|---|
| `island_dec` (5 tests) | incl. `real_source_islands` (above); `clean_stream` also checks that `rst` keeps the counters and clears the valid flags |
| `aud_cdc` (new, 2 tests) | `steady_state`: ~3850 samples / ~60 pointer wraps at each of 25.2 / 74.25 / 148.5 / 250 MHz, 0 dropped, order and break marker exact (old RTL: 55 dropped at 25.2 MHz); `clock_change_and_reset`: 8 clock changes, 4 with corrupted pointers: 3774 sent, 3774 delivered in order, 0 lost, `ovf` 0 |
| `audio_e2e` (2 tests) | `audio_capture_over_jtag` as before (map version 2, `cdc_skip` 0); `mode_change_recovers_audio`: 148.5 -> 74.25 -> 148.5 MHz with the clock stopped 20 us: audio back 197 / 388 us after the reset, fs 24000 / 48000 Hz from the new TMDS kHz, 239 / 237 consecutive tone samples after the discontinuity header, RX resets 1 / 2, all error and drop counters 0 |
| `edid_proxy`, `edid_i2c` | pass, also after the timing changes in `edid_proxy` below (served EDIDs bit-exact as before) |
| full suite `sim/hdmi/run.py` | all 15 benches / 40 tests pass on the final RTL (build 3), 25.5 min |

### Place and route (XC7Z020-1, openXC7, seed 1)

`build/h3/hdmi_passthrough_top_<commit>.bit` = `build/h3/d3.bit`, sha256
0d83956a...fbfd (decoder fixes, 1 s HPD, EDID proxy; `<commit>` = the commit
that records this section). Three builds, RTL changes only (seed 1 throughout):

| Build | pixel (148.5) | sysclk (125) | critical path | fix |
|---|---|---|---|---|
| 1 | 139.59 FAIL | 114.42 FAIL | sysclk: `edid_proxy` LUTRAM read `rd` -> `be_w` add -> `be_w > endr` -> FSM (8.74 ns); pixel: `rx_decode` `r_ctrl` -> preamble compare -> `hdmi_age` load (7.16 ns, 6.0 ns routing) | M_CH registers the header byte / block end / overrun test a phase ahead; `rx_decode` reloads `hdmi_age` one clock after the preamble (`hdmi_hit`) |
| 2 | 144.97 FAIL | 118.39 FAIL | sysclk: `rd` -> payload transform -> `owd`; pixel: the RX reset (`reset_sync` output) across the domain to `hdmi_pkt_parse`'s sync set/reset (5.9 ns routing) | `edid_proxy`: registered RAM read, the filter FSM stalls one clock after every read address (`rwait`); `hdmi_audio`: the decoder takes the RX reset from a local register (`aud_cdc` keeps the asynchronous one) |
| 3 | **152.18 PASS** | **126.04 PASS** | | |

| Clock | D2 (build 13) | This build | Required |
|---|---|---|---|
| Recovered pixel clock (`aud.a.clk_px`) | 162.63 MHz | 152.18 MHz, PASS | 148.5 MHz |
| sysclk (`aud.a.clk_sys`) | 139.14 MHz | 126.04 MHz, PASS | 125 MHz |
| raw TMDS clock counter (`rxp.tclk_g`) | 482.39 MHz | 566.25 MHz, PASS | 148.5 MHz |
| TCK USER1 (`js.tck`) | 431.03 MHz | 473.93 MHz, PASS | 100 MHz |
| TCK USER2 (`aud.a.cap.rclk`) | 163.75 MHz | 165.95 MHz, PASS | 100 MHz |

The sysclk margin is small (0.8 %); the proxy (~1k LUT) shares sysclk with
the audio FIFO side.

| | LUT | FF | CARRY4 | RAMB36 | RAMB18 | BUFGCTRL | BSCAN | MMCM |
|---|---|---|---|---|---|---|---|---|
| D2 | 13111 (25 %) | 11495 (11 %) | 674 | 34 | 0 | 7 | 2 | 2 |
| This build | 15258 (28 %) | 12303 (11 %) | 821 | 34 | 1 | 7 | 2 | 2 |

+2.1k LUT / +0.8k FF: mostly `edid_proxy` + `ddc_master` (1036 LUT, 702 FF
in synthesis, 16 RAM256X1S, 1 RAMB18 for the served EDID).

## D3 run (2026-12-11, bitstream sha256 0d83956a...fbfd)

Run by the user on the timing-clean build 3 bitstream of the section above
(`build/h3/d3.bit`, identical to `build/h3/hdmi_passthrough_top_<commit>.bit`
of the commit that records it). Source: Hades Canyon NUC (AMD GPU), a TV on
HDMI OUT.

- Link, lanes, passthrough (picture and sound on the TV) and the EDID proxy
  work as intended; the source shows the TV's name (proxied EDID).
- 1080p60, 48 kHz played from VLC (through PipeWire). `--audio`: fs 47998 Hz
  code 3, N 6144 / CTS 148500; **framing 0** (finding 1 fixed); continuing
  an island without a start marker 65535 (saturated: normal for this
  source); header/subpacket corrected 0, bad 0; parity 0; B 6; FIFO
  dropped 0, +0 at the clock crossing, skipped at RX resets 0.
- Capture: 16384 words, 85 blocks, 16299 frames, fs code 3 throughout, ECC 0,
  parity 0, V 0; the IEC block start (B) at the same position (69) in every
  192-sample FIFO block, i.e. exactly every 192 frames. Comparison: "no
  alignment found in the reference", as expected: VLC through PipeWire is
  not a bit-exact path (low byte 00 = 16-bit content after mixing).
- `aplay -D hw:...` (the bit-exact path, step 3) gave no sound, probably the
  wrong HDMI PCM device or the IEC958 switch off, so the bit-exact
  comparison was not done. **Decision (user): move on; bit-exactness is
  proven at the Phase 5 exit (`mirrorctl record`).**
- 1080p30 (74.25 MHz) after a mode change: audio detected and heard, fs
  47998 code 3, N 6144 / CTS 74250, counters clean. Finding 3 was the
  source, as concluded above (the decoder recovers after a mode change).
- **B 6 is benign.** `cnt_blk_err` counts a B flag that arrives inside a
  block ("early B") or its absence after frame 191 ("missing B"). The
  counters now span RX resets and were not cleared before the playback, so
  they include stream boundaries: each time the source starts, stops or
  restarts its audio stream (VLC start/stop, PipeWire suspending the idle
  sink and resuming, the mode change) the encoder begins a fresh IEC block
  with B while the decoder's block was still open, which counts one early
  B. An RX reset itself does not count (it closes the block). During
  steady playback the capture shows B exactly every 192 frames and no
  other flag errors, so the stream itself is clean. Check if wanted:
  `--aclear` while playing, `--audio` after 10 minutes of continuous
  playback: B 0.

## D3: hardware exit check (procedure)

What it shows: PCM played by a PC arrives in the capture **bit-identical**,
at 44.1 and 48 kHz, and the decoder follows rate changes. Everything is read
over JTAG; no PS software is involved.

Equipment: the board with `hdmi_passthrough_top.bit`, USB/JTAG to the dev
machine, a **Linux PC** as the HDMI source (any GPU with HDMI audio), a
monitor on HDMI OUT (optional; keep its volume low, the test signal is white
noise at -24 dBFS). No HDCP content.

### 1. Test files (dev machine)

```bash
sw/jtag/gen_pcm_test.py --rate 44100 48000 96000 --seconds 60 --out-dir pcm
sha256sum pcm/*.wav > pcm/SHA256SUMS
```

Deterministic: the same command always writes the same files.
`test48k_s16.wav` (16-bit) and `test48k_s32.wav` (32-bit container, 24
significant bits), likewise `test44.1k_*` and `test96k_*`. Copy `pcm/` to
the source PC and check `sha256sum -c SHA256SUMS` there.

### 2. Board and link

```bash
openFPGALoader -c digilent build/hdmi/hdmi_passthrough_top/hdmi_passthrough_top.bit
sw/jtag/hdmi_status.py
```

Expect design "Phase 4", lanes locked, no symbol errors, and an `audio:`
section (magic found, snapshot sequence numbers equal). The source PC needs
to show a desktop through the board on HDMI OUT, or at least see a sink.

### 3. Source PC: bit-exact playback

The stream must reach the HDMI encoder unprocessed: no sound server (mixing,
resampling, volume), no `plug`/`default` ALSA device.

```bash
aplay -l                                   # find the HDMI device, e.g. card 0 device 3
cat /proc/asound/card0/eld#0.*             # monitor_name (the monitor's own with the EDID proxy, FPGA MIRROR without a monitor), sad: 2ch LPCM 32/44.1/48 kHz only
systemctl --user stop pipewire pipewire-pulse wireplumber pipewire.socket pipewire-pulse.socket   # or prefix aplay with pasuspender --
amixer -c 0 scontrols; amixer -c 0 sset 'IEC958',0 on       # HDMI output switch for that device, if it has one
aplay -D hw:0,3 pcm/test48k_s32.wav &
cat /proc/asound/card0/pcm3p/sub0/hw_params      # during playback: format S32_LE, rate 48000, channels 2
```

If `aplay` refuses S32_LE ("Sample format non available"), use the `_s16`
file. Do not use `plughw:`: it converts silently.

### 4. Capture and compare (dev machine, while the file plays)

```bash
sw/jtag/hdmi_status.py --audio             # fs 48000 Hz code 3, N/CTS, error counters 0, FIFO dropped 0
sw/jtag/hdmi_status.py --capture cap48_s32 --ref pcm/test48k_s32.wav
```

`--capture` arms the capture (it starts at the next block header), waits
for 16384 words (~0.34 s at 48 kHz), reads them over USER2 and writes
`cap48_s32.wav` (24-bit), `.bin` (raw 64-bit words incl. block headers) and
`.txt` (blocks, PTS, flags, comparison). Expected:
`run 0: 16299 frames at reference frame N: BIT-EXACT` (one run, sample flags
with ECC/parity 0, PTS step 360 per 192-frame block at 48 kHz = 4 ms).
`sw/jtag/pcm_compare.py cap48_s32.bin pcm/test48k_s32.wav` repeats the
comparison offline. If it reports mismatches, "differing bits" tells the
pattern: `00000f` = the source sends 20-bit samples (an HDA codec setting,
not a capture error); anything else is a real error.

Repeat with `test48k_s16.wav` (`--ref pcm/test48k_s16.wav`).

### 5. Sample-rate changes

- 44.1 kHz: play `pcm/test44.1k_s32.wav`; `--audio` shows 44100 Hz code 2
  (N 6272 typical); `--capture cap44_s32 --ref pcm/test44.1k_s32.wav`:
  BIT-EXACT; PTS step ~392 per block.
- Back to 48 kHz: play `test48k_s32.wav` again: 48000 / code 3 without
  reloading anything.
- Transition inside one capture (optional):
  `aplay -D hw:0,3 pcm/test48k_s32.wav -d 3; aplay -D hw:0,3 pcm/test44.1k_s32.wav`
  and start `--capture capx --immediate` about 3 s in (repeat if missed): the
  `.txt` shows blocks with fs code 3 and then 2, a short block at the change,
  sequence numbers continuous.
- 96 kHz: our EDID advertises only 32/44.1/48 kHz (PLAN §5), so a correct
  source refuses or resamples. Play `test96k_s32.wav` with `hw:` and record
  what happens (aplay error, or the rate in `hw_params`); if it does play,
  `--audio` should show 96000 / code 5 and the capture should compare
  bit-exact against `test96k_s32.wav`.

### 6. FIFO overflow and counters (optional)

```bash
sw/jtag/hdmi_status.py --hold; sleep 1; sw/jtag/hdmi_status.py --audio   # FIFO level ~1024, dropped rising
sw/jtag/hdmi_status.py --release; sw/jtag/hdmi_status.py --audio          # dropped stops rising
sw/jtag/hdmi_status.py --capture capo                                     # first header: disc 1, dropped = count
sw/jtag/hdmi_status.py --aclear
```

The picture and the monitor's sound must be unaffected throughout
(passthrough does not depend on the capture path).

### What to send back

- The `.txt` of every capture (and the `.bin` of any capture that is not
  BIT-EXACT), plus the `pcm_compare.py` output.
- `sw/jtag/hdmi_status.py` output (full, both registers) during each
  playback, and after a 10-minute playback with `--aclear` at the start.
- From the source PC: `aplay -l`, the ELD file, `hw_params` during
  playback, GPU/OS/kernel version.
- What happened at 96 kHz.
