# Phase 2 results: HDMI input

## Simulation (2026-12-10)

`sim/hdmi/run.py rx_chain edid_i2c`:

| Bench | What it checks | Result |
|---|---|---|
| `rx_chain` | Phase 1 source (small raster) -> OSERDES models -> lanes with 300 / 1500 / 4200 ps skew and a 200 ps window of random level after every transition (673 ps UI) -> IDELAYE2 + ISERDESE2 models -> `rx_lane_align` x3 -> `rx_deskew` -> `rx_decode` -> `rx_mode_detect` | all lanes lock at the eye centre (eye 6 taps = (673 - 200 ps) / 78 ps, as the model predicts), deskew delays found; **7,904 symbols x 3 lanes bit-exact** vs the transmitted symbols; zero invalid/disparity strobes; decoded pixels equal the model sink's; islands found; mode 32x6 of 152x13 |
| `rx_chain` | forced re-scan while locked | re-locks, bit-exact again |
| `edid_i2c` | I2C master model: E-DDC segment write, offset write, 256-byte sequential read, wrapping random read, foreign address NACKed; image has valid checksums and the CEA extension | pass |

The eye scan in simulation, lane 0, good (tap, bit offset) cells (`1`) for
taps 0..31: runs of 6 taps that move one bit offset every ~8.6 taps, as
they should:

```
off2: 11100000000000000000000000000000
off3: 00000111111000000000000000000000
off4: 00000000000000111111000000000000
off5: 00000000000000000000000111111000
off6: 00000000000000000000000000000001
```

## Design

- **Clock recovery:** TMDS clock (N18, MRCC) -> IBUFDS -> MMCM, VCO =
  5 x Fin (`hdmi_rx_top`, 120-240 MHz: 1080p50/60) or 10 x Fin
  (`hdmi_rx_720p_top`, 60-120 MHz: 720p50/60, 1080p24/25/30) -> BUFG
  742.5 / 148.5 MHz. A system-clock watchdog pulses the MMCM reset while it
  is unlocked, so it re-acquires after the cable is re-plugged. The TMDS
  clock frequency is measured against sysclk (1 ms gate).
- **Per lane:** IBUFDS_DIFF_OUT -> IDELAYE2 (VAR_LOAD, 200 MHz IDELAYCTRL
  reference, 78 ps/tap) -> ISERDESE2 1:10 DDR. Fabric gearbox with all 10
  bit offsets classified in parallel; scan of 32 taps x 2^16 clocks
  (~14 ms at 148.5 MHz); lock at the centre of the longest run of good taps
  (>= 3 wide). Re-scan on > 4 invalid symbols in a 2^16-clock window, on
  loss of control tokens, or on request.
- **Deskew:** 0-7 words per lane, measured on control-to-data transitions,
  8 consistent measurements to lock.
- **Decode:** preamble-based period detection, video, TERC4 nibbles;
  invalid-symbol and running-disparity checks per lane.
- **EDID (`rtl/hdmi/edid.hex`, from `gen_tables.py`):** 1080p60 preferred,
  720p60; VICs 16, 31, 4, 19, 34, 33, 32, 1; RGB 8-bit only; VCDB QS = 1;
  LPCM 2 ch 32/44.1/48 kHz 16/20/24-bit; HDMI VSDB (max TMDS 165 MHz).
  Display name "FPGA MIRROR", manufacturer ID "FVM".
- **Status/control:** 512-bit JTAG register (`sw/jtag/hdmi_status.py`),
  LEDs and buttons (see `rtl/hdmi/top/hdmi_rx_board.v`).

## Synthesis and P&R (XC7Z020-1, openXC7)

Seed 1, final RTL (2026-12-10). The recovered-clock domain is constrained
at 148.5 MHz from the HDMI IN `create_clock` (6.734 ns) in both variants
(the 720p variant is therefore timed conservatively at 1080p60 rates).
Every top builds a `.bit` (`build/hdmi/<top>/<top>.bit`).

| Top | Recovered pixel clock Fmax | sysclk (EDID/HPD) | JTAG TCK | LUT | FF | MMCM |
|---|---|---|---|---|---|---|
| `hdmi_rx_top` | **163.8 MHz, PASS** (148.5) | 176.4 MHz, PASS (125) | 664 MHz (12) | 7229 | 4089 | 2 |
| `hdmi_rx_720p_top` | 163.8 MHz, PASS | 176.4 MHz, PASS | 664 MHz | 7229 | 4089 | 2 |

Serial clocks: 742.5 MHz (371.25 MHz at 720p) on BUFG, ISERDESE2/OSERDESE2
DDR 1:10/10:1. About 1.5k of the LUTs are the 30 parallel symbol
classifiers of the eye scan (10 offsets x 3 lanes); the 512-bit status
snapshot is most of the FFs.

Timing closure history: the first route reached 92.7 MHz. Fixed in turn:
the decoder's disparity check (popcount moved a stage earlier), the deskew
measurement (evaluation pipelined), the eye search (row shift register
instead of a 320:1 mux), and the symbol classifier (1024-bit lookup
tables from `gen_tables.py` instead of re-deriving the encoder's choice).

## Hardware test procedure: the 1080p60 go/no-go (needs the board; not yet run)

Equipment: PYNQ-Z1 on USB/JTAG (JP4 = JTAG), a PC or other HDMI source
**without HDCP**, a monitor, two HDMI cables.

1. Cable the source to the board's **HDMI IN**, the board's **HDMI OUT**
   to the monitor. Source set to 1920x1080 @ 60 Hz.
2. `openFPGALoader -b pynq_z1 build/hdmi/hdmi_rx_top/hdmi_rx_top.bit`
3. The source should find a display called "FPGA MIRROR" (that's the
   EDID read; `edid_reads` in the status counts bytes) and pick 1080p60.
4. LEDs: LED0 RX MMCM locked, LED1 all lanes locked, LED2 deskew locked,
   LED3 steady = no symbol errors in the last second (blinking = errors).
   The monitor shows the source's picture, re-encoded as DVI (no audio:
   this is the visual check, not passthrough).
5. `sw/jtag/hdmi_status.py`: expect rx clock 148.500 MHz, mode 1920x1080
   of 2200x1125, refresh 60.000 Hz, `HDMI (data islands)` if the source
   sends audio/InfoFrames, all three lanes locked, eye widths and centres
   per lane, zero errors. **Record the three eye widths (taps) and
   centres.** At 78 ps/tap a 673 ps UI is ~8.6 taps.
6. `sw/jtag/hdmi_status.py --clear`, then
   `sw/jtag/hdmi_status.py --watch 60 --json > p2-1080p60.jsonl`
   for several hours. Pass = invalid and disparity counters stay at 0,
   `scans` and `deskew_relocks` do not increase.
7. Press BTN0 (re-scan) a few times, or run `--rescan`: record the eye
   widths each time (repeatability).
8. 720p60: `openFPGALoader -b pynq_z1 build/hdmi/hdmi_rx_720p_top/hdmi_rx_720p_top.bit`,
   source at 1280x720 @ 60 Hz; repeat steps 4-6. (The 1080p bitstream
   only locks 120-240 MHz pixel clocks; 720p and 1080p30 need this one.)
9. Record the results in the table below, then make the decision: if
   1080p60 shows errors or eyes under ~3 taps, the fallback is
   1080p30/720p60 passthrough (PLAN.md §12), and PLAN.md is updated.

## Hardware results

Not yet run.

| Mode | Source | Eye width lane 0/1/2 (taps) | Run length | Invalid / disparity errors | Re-scans |
|---|---|---|---|---|---|
| 1080p60 | | | | | |
| 720p60 | | | | | |
