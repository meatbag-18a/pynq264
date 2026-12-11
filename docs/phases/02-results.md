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

- **Clock recovery:** TMDS clock (N18, MRCC) -> IBUFDS -> MMCM -> BUFG
  (x5 serial, x1 pixel clock). One bitstream covers 15-240 MHz pixel clocks
  (2026-12-10): `rx_clock_ctrl` measures the raw TMDS clock against sysclk
  (1 ms gate, 8 kHz steps; a BUFG'd copy of the input clock, independent of
  the MMCM), picks a class and reprograms the MMCM over the DRP
  (`mmcm_drp`, Xilinx XAPP888 sequence) under reset:

  | Class | Pixel clock | MULT (VCO) | CLKOUT0 / CLKOUT1 | e.g. |
  |---|---|---|---|---|
  | 0 | 120-240 MHz | 5 (600-1200) | /1 / /5 | 1080p50/60 |
  | 1 | 60-120 MHz | 10 | /2 / /10 | 720p, 1080p24-30, 1280x1024 |
  | 2 | 30-60 MHz | 20 | /4 / /20 | 800x600 |
  | 3 | 15-30 MHz | 40 | /8 / /40 | 640x480, 480p |

  Two consecutive identical 1 ms readings are needed before a change; no
  lock within 10 ms, or lock lost for 1 ms, gives a reset pulse and a
  retry; no clock holds the MMCM in reset. The DRP register values
  (`rtl/hdmi/mmcm_drp.vh`, from `gen_tables.py`) use the bitstream writer's
  own lock/filter tables, and `sim/hdmi/check_mmcm_drp.py` confirms they
  equal the MMCM bits nextpnr writes for each class (A and B from the
  earlier fixed-class RX builds, C and D from `mmcm_probe_top`; all four
  match). Below ~30 MHz the bit period exceeds the 32-tap (2.5 ns) IDELAY
  range, so the eye scan sees a run cut off at a tap limit and centres in
  what it saw; the eye is several ns wide there, so that still samples
  well inside it.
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

**With the DRP clock supervisor (2026-12-10), `hdmi_rx_top` misses timing:
recovered pixel clock 145.4 MHz against 148.5 (sysclk 173.1 MHz PASS; 7563
LUT, 4304 FF), so it has no bitstream.** The critical path is placement
(5.3 ns of routing) from the decoder's pixel register into the DVI
re-encoder. The user decided not to chase it (2026-12-10): the Phase 3
bitstream contains the same receiver (aligners, deskew, decoder, status
counters) and meets timing, so the Phase 2 hardware go/no-go runs on
`hdmi_passthrough_top.bit` instead (procedure below).

Before the DRP change both fixed-class RX builds met timing: `hdmi_rx_top`
163.8 MHz (7229 LUT, 4089 FF) and a 720p-class variant, 163.8 MHz.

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
2. `openFPGALoader -c digilent build/hdmi/hdmi_passthrough_top/hdmi_passthrough_top.bit`
   (the Phase 3 bitstream: same receiver, status and LEDs; HDMI OUT repeats
   the input instead of re-encoding it as DVI, so audio plays too)
3. The source should find a display called "FPGA MIRROR" (that's the
   EDID read; `edid_reads` in the status counts bytes) and pick 1080p60.
4. LEDs: LED0 RX MMCM locked, LED1 all lanes locked, LED2 deskew locked,
   LED3 steady = no symbol errors in the last second (blinking = errors).
   The monitor shows the source's picture.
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
8. Other modes, same bitstream: switch the source to 1280x720 @ 60 Hz,
   then 1920x1080 @ 30 and 640x480 @ 60. Each change: the picture returns
   by itself, `hdmi_status.py` shows the new clock and MMCM class
   (`reprograms` +1 per class change), errors stay 0. Repeat step 6 at
   720p60.
9. Record the results in the table below, then make the decision: if
   1080p60 shows errors or eyes under ~3 taps, the fallback is
   1080p30/720p60 passthrough (PLAN.md §12), and PLAN.md is updated.

## Hardware results

2026-12-11, run by the user. Source: Intel Hades Canyon NUC (AMD Radeon
GPU), HDMI to the board's HDMI IN; HDMI OUT to a TV. Bitstream: D2 build 13
(`hdmi_passthrough_top`, Phase 3 passthrough + Phase 4 audio decode,
commit d36c531, SHA256 1d0e2f9f…844ad; saved as
`build/h3/hdmi_passthrough_top_d2b13.bit`). Log:
[data/p2-1080p60.jsonl](data/p2-1080p60.jsonl) (`--watch 60`, 11 readings
over 10 min, with mode changes).

- **Video and audio pass through** (picture and sound on the TV).
- **0 invalid and 0 disparity errors** on all lanes in every reading;
  deskew relocks 0; the picture came back by itself after every mode
  change.
- **Eye widths 6-9 taps** (78 ps/tap, UI ~8.6 taps at 1080p60) across
  rescans, modes and refresh rates; ~7 taps on all lanes at 1080p60, 16 at
  1080p24. The go/no-go threshold was ~3 taps.

| Mode on the wire (from the totals) | Clock | Eye lane 0/1/2 (taps) | Errors | Notes |
|---|---|---|---|---|
| 1080p60 (2200x1125) | 148.50 MHz | 7/7/7 (6-9 over rescans) | 0 | ~5 min logged in two stretches |
| 1080p50 (2640x1125) | 148.50 MHz | 6/6/7 | 0 | ~4 min |
| 1080p23.976 (2750x1125) | 74.18 MHz | 16/16/16 | 0 | one reading, during a mode switch |
| 720p60, 1080p30, 640x480p60 | | | 0 | picture returned (user-reported; not in the log) |

**"Wrong refresh" report, explained.** The user saw 50.001 Hz while the
source's settings said 60 Hz. The board was right: the source was sending
1080p50. 1080p60 and 1080p50 share the 148.5 MHz clock and differ only in
the line total (2200 vs 2640), and the log shows 2640-pixel lines with
frames counted at 49.96-49.995/s in that stretch. AMD drivers can report a
nominal rate different from the mode they program. The 59.998/60.002
readings are the measurement step: `rx_clock_khz` moves in 8 kHz steps
(`rx_clock_ctrl`), ±0.003 Hz at 1080p60. `hdmi_status.py` now prints the
step and names the CEA mode (`= 1080p50 (CEA VIC 31)`).

**Soak (2026-12-11, 06:30-09:05):** 2.6 h at 1080p60 from the NUC on
`hdmi_passthrough_top` 890a1d7 (sha256 ba3a4533…), 156 readings at 60 s
([data/soak-1080p60-890a1d7.jsonl](data/soak-1080p60-890a1d7.jsonl)):
0 invalid and 0 disparity errors on all lanes, deskew relocks 0, MMCM
lock-loss resets 0, one eye scan per lane (no rescans), eyes 7/7/7 taps
throughout, the mode never changed; audio decoded the whole time (44.1 kHz,
4.1e8 samples), clock-crossing and FIFO overflows 0. Earlier: an 11-min run
on b41bd8e, also clean. The TV on HDMI OUT was off, so the soak checks
the receiver and decode, not the picture on a display.
A stated `--rescan` series per lane is summarised as 6-9 taps.

**Decision (user, 2026-12-11): 1080p60 passthrough is viable**; no
fallback. Recorded in PLAN.md §13 and §12.
