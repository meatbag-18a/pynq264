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

Seed 1, final RTL (2026-12-10). The recovered-clock domain is constrained
at 148.5 MHz from the HDMI IN `create_clock` (6.734 ns) in both variants
(the 720p variant is therefore timed conservatively at 1080p60 rates).
Every top builds a `.bit` (`build/hdmi/<top>/<top>.bit`).

| Top | Recovered pixel clock Fmax | sysclk (EDID/HPD) | JTAG TCK | LUT | FF | MMCM |
|---|---|---|---|---|---|---|
| `hdmi_passthrough_top` | **150.9 MHz, PASS** (148.5) | 161.6 MHz, PASS (125) | 445 MHz (12) | 6861 | 4029 | 2 |
| `hdmi_passthrough_720p_top` | 161.2 MHz, PASS | 169.8 MHz, PASS | 533 MHz | 6861 | 4029 | 2 |

The repeater path itself is short (deskew delay-line mux -> register ->
OSERDES); the critical paths are in the aligners' scan logic and the
capture tap (decoder, frame CRC).

## Hardware test procedure (needs the board; not yet run)

Equipment: as Phase 2, plus a monitor/TV with speakers and a way to play a
known audio signal on the source (e.g. a 1 kHz sine file). No HDCP
content.

1. `openFPGALoader -b pynq_z1 build/hdmi/hdmi_passthrough_top/hdmi_passthrough_top.bit`;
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
7. Resolution changes at the source: 1080p60 <-> 1080p50 (same bitstream,
   same pixel-clock class) must recover by itself. 720p60 / 1080p30 need
   `hdmi_passthrough_720p_top.bit` (load it and repeat steps 1-6); a
   single bitstream for both classes needs the MMCM DRP follow-up.
8. Record everything below.

## Hardware results

Not yet run.
