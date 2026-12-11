# Phase 3 results: passthrough

## Simulation (2026-12-10)

`sim/hdmi/run.py repeater`, serial in to serial out: the Phase 1 source
(with data islands and audio) -> lanes with 700 / 2600 / 100 ps skew and a
200 ps jitter window -> RX PHY models -> `hdmi_rx_core` -> `hdmi_repeater`
-> `hdmi_tx_phy` (OSERDES models). The test samples the four output lanes
at bit centres.

| Check | Result |
|---|---|
| Before lock: output is blanking control tokens (clock running) | pass |
| After lock (~20k clocks with the bench's short scan window): every output bit on all three lanes equals the source's bit stream | **57,188 bits per lane bit-exact**, latency 92 bits (9.2 pixel clocks) |
| Clock lane carries 0000011111 | pass |
| Capture tap: mode 32x6 of 152x13; invalid/disparity counters 0 | pass |
| Input cut (source unplugged): unlock, output back to blanking | unlocked after 263 clocks |
| Input restored: re-lock with no reset, bit-exact again | re-locked after ~20k clocks; 37,428 bits per lane bit-exact |

The repeater path is `rx_lane_align` -> `rx_deskew` -> `hdmi_repeater` ->
OSERDES. The decoder, mode detection, error counters and frame CRC hang off
the deskewed symbols as the capture tap; nothing on the tap side drives the
repeater path.

## Synthesis and P&R (XC7Z020-1, openXC7)

Seed 1, with the DRP clock supervisor (2026-12-10). One bitstream for
15-240 MHz input; the recovered-clock domain is constrained at 148.5 MHz
(the highest class's rate) from the HDMI IN `create_clock` (6.734 ns).
`build/hdmi/hdmi_passthrough_top/hdmi_passthrough_top.bit`.

| Top | Recovered pixel clock | sysclk (EDID/HPD/DRP supervisor) | raw TMDS clock counter | LUT | FF | MMCM | BUFG |
|---|---|---|---|---|---|---|---|
| `hdmi_passthrough_top` | **168.4 MHz, PASS** (148.5) | 149.5 MHz, PASS (125) | 611.6 MHz, PASS (148.5) | 7315 | 4244 | 2 | 6 |

(Before the DRP change: 150.9 MHz, 6861 LUT, with a separate 720p-class
bitstream.)

The repeater path itself is short (deskew delay-line mux -> register ->
OSERDES); the critical paths are in the aligners' scan logic and the
capture tap (decoder, frame CRC).

## Hardware test procedure (needs the board; not yet run)

Equipment: as Phase 2, plus a monitor/TV with speakers and a way to play a
known audio signal on the source (e.g. a 1 kHz sine file). No HDCP
content.

1. `openFPGALoader -c digilent build/hdmi/hdmi_passthrough_top/hdmi_passthrough_top.bit`;
   source -> HDMI IN at 1920x1080 @ 60 Hz, HDMI OUT -> monitor.
2. The monitor shows the source's picture, and its info screen reports
   what the source sends (1920x1080 @ 60, with the source's own InfoFrames,
   since they pass through unchanged). LD4 green = HDMI data islands seen.
3. Play the test signal on the source: it comes out of the monitor's
   speakers (audio is carried in the data islands, repeated bit for bit).
4. `sw/jtag/hdmi_status.py`: design "Phase 3", errors 0, islands/frame
   non-zero. With a static picture the frame CRC stays constant between
   readings.
5. Long run: `--clear`, then `--watch 60 --json > p3-1080p60.jsonl` for
   several hours, watching the picture for artefacts.
6. Hot-plug:
   - Unplug the source cable for a few seconds, re-plug: LEDs drop
     (monitor shows no signal or a black screen), then LED0-2 come back and
     the picture returns, without reloading the bitstream.
   - Unplug the monitor, re-plug: the source sees a 200 ms HPD drop
     (`source_hpd_out` blinks in `--watch 0.1` output), re-reads the EDID
     and resumes; the picture returns.
   - BTN2: forced 200 ms HPD drop, same result.
7. Resolution changes at the source, all with the same bitstream:
   1080p60 -> 1080p50 -> 720p60 -> 1080p30 -> 640x480p60 -> 1080p60. Each
   must recover by itself: the RX clock supervisor reprograms the MMCM when
   the pixel-clock class changes (`hdmi_status.py`: MMCM class,
   `reprograms`), the lanes re-scan, the monitor follows.
8. Record everything below.

## Hardware results

2026-12-11, run by the user with the D2 build 13 bitstream
(`hdmi_passthrough_top` + Phase 4 audio decode, d36c531; it has the Phase 3
repeater unchanged). Source: Hades Canyon NUC (AMD GPU); sink: a TV.

| Check | Result |
|---|---|
| Picture + sound through at 1080p60 | yes (also during the Phase 2 run) |
| Static picture: frame CRC between readings | identical; islands/frame non-zero |
| Source cable unplug/re-plug | picture returns |
| TV cable unplug/re-plug (200 ms HPD drop to the source) | picture returns |
| BTN2 (forced 200 ms HPD drop) | blanks briefly, returns |
| Bitstream reload with source and TV connected | picture returns by itself |
| Board **powered on** with source and TV connected, then bitstream loaded | **no picture** until the source cable was re-plugged (see below) |

Resolution changes, one bitstream (status files in `data/p3-mode-*.txt`):

| Mode | RX clock | MMCM class | Eyes (taps) | Errors | reprograms |
|---|---|---|---|---|---|
| 1080p60 / 1080p50 | 148.50 MHz | 120-240 | 6-9 | 0 | |
| 720p60 (VIC 4) | 74.256 MHz | 60-120 (x10) | 16/16/16 | 0 | 1 |
| 1080p30 (VIC 34) | 74.248 MHz | 60-120 (x10) | 16/16/16 | 0 | 3 |
| 640x480p60 (VIC 1) | 25.200 MHz | 15-30 (x40) | 30/30/29 | 0 | 5 |

The MMCM is reprogrammed across clock classes and every mode recovers by
itself with 0 symbol errors.

**Cold-start HPD issue.** With the source connected while the board
powers up, the PL is unconfigured for a while; the source sees no EDID and
gives up on the display. After configuration the design holds the source
HPD low for only 100 ms, the HDMI minimum, which the AMD driver did not
act on; a long physical re-plug did. A reload on a running board worked,
so the fix is a longer HPD low after configuration (~1 s); pending a
rebuild.

**Audio decoder findings (Phase 4, not on the passthrough path):**
- `framing` error counter saturated (65535) with this source in every mode.
- 640x480p60: 576 samples dropped at the pixel → sysclk crossing
  (`aud_cdc`), with the sysclk FIFO at most 3 deep.
- 1080p30 reading: no ACR, no Audio InfoFrame, 0 samples (fs 0) 26 s after
  the switch, while 720p60 and 640x480 carried 44.1 kHz audio. Either the
  source sent no audio then or the decoder missed it; to be investigated.
- Audio was 44.1 kHz from this source (N 6272), PCM, AIF and AVI valid.

Not covered: the long 1080p60 run (several hours), and the known test
signal for audio (that's D3, Phase 4).
