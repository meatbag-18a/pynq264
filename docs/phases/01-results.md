# Phase 1 results: HDMI output

## Simulation (2026-12-10)

`sim/hdmi/run.py tmds_encode hdmi_tx_core oserdes` (cocotb 2.1, Icarus 12):

| Bench | What it checks | Result |
|---|---|---|
| `tmds_encode` | 3 x `tmds_encode` against an independent Python encoder (`sim/hdmi/hdmi_model.py`, written from DVI 1.0 §3.2): 12,088 symbols of random video (skewed data to stress running disparity), control, TERC4, video and data guard bands | bit-exact |
| `tmds_encode` | `tmds_classify` over all 1024 codes: control, TERC4, the 460 valid video codes, decode | all agree |
| `hdmi_tx_core` | Small raster (32x6 of 152x13), 70 frames decoded by a model sink: preambles, guard bands, disparity, every pixel (bars, ramp, moving box), 691 data-island packets with BCH parity (model computes it by polynomial division), AVI InfoFrame (RGB, full range, 16:9, VIC), Audio InfoFrame, ACR (N 6144 / CTS 148500), 691 audio sample packets in tone order with IEC 60958 channel status, parity and block start | pass |
| `oserdes` | `xil_oserdes10` (OSERDESE2 model) puts 10-bit words out LSB first, contiguously | pass |

The OSERDESE2/ISERDESE2/IDELAYE2 models (`sim/hdmi/models/`) are written
for these benches; no Vivado unisims are used.

## Synthesis and P&R (XC7Z020-1, openXC7, seed 1)

| Top | Pixel clock | Fmax (pixel domain) | LUT | FF | DSP | BRAM | MMCM |
|---|---|---|---|---|---|---|---|
| `hdmi_tx_top` (1080p60) | 148.5 MHz (constraint 148.52, derived) | **160.2 MHz, PASS** | 1170 | 504 | 1 | 0 | 2 |
| `hdmi_tx_720p_top` | 74.25 MHz | 158.0 MHz, PASS | 1180 | 541 | 1 | 0 | 2 |

Serial clock: 742.5 MHz (371.25 at 720p) on a BUFG, OSERDESE2 DDR 10:1
(5:1 per clock edge). Clocking: sysclk 125 MHz -> MMCM (/5 x27 /5) 135 MHz
-> MMCM (/2 x11) VCO 742.5 MHz -> /1 = 742.5 MHz, /5 = 148.5 MHz. All
exact; no fractional divider needed.

Bitstreams: `build/hdmi/hdmi_tx_top/hdmi_tx_top.bit`,
`build/hdmi/hdmi_tx_720p_top/hdmi_tx_720p_top.bit`
(`rtl/hdmi/build.sh hdmi_tx_top`, `rtl/hdmi/build.sh hdmi_tx_720p_top`).

## Hardware test procedure (needs the board; not yet run)

Equipment: PYNQ-Z1, its micro-USB cable to this PC (PROG/UART port), an
HDMI monitor or TV, an HDMI cable.

1. Set jumper **JP4 to JTAG** (boot mode) and power the board from USB
   (or the barrel jack with JP5 set accordingly).
2. `source pynq/env.sh`, then `openFPGALoader --detect`. Expect the
   xc7z020 and the ARM DAP. (Phase 0 §1 sanity check.)
3. Cable the board's **HDMI OUT** port to the monitor. Turn the monitor's
   volume **down** first: the tone is -12 dBFS.
4. 720p60 first:
   `openFPGALoader -c digilent build/hdmi/hdmi_tx_720p_top/hdmi_tx_720p_top.bit`
   - LED3 blinks at ~1 Hz: the 125 MHz sysclk runs with the PS
     unconfigured (Phase 0 §3 blinky question).
   - LED1 on: both MMCMs locked. LED0 blinks at 1 Hz from the pixel clock.
   - LED2 shows the HDMI OUT HPD pin level; note whether it is high or low
     with the monitor connected, and whether it changes when you unplug it
     (settles the pin's polarity).
   - Monitor: colour bars (top 2/3), grey ramp (bottom), a white box moving
     smoothly left to right. Its info menu should show 1280x720 @ 60 Hz.
     A 1 kHz tone on the monitor's speakers.
5. 1080p60: `openFPGALoader -c digilent build/hdmi/hdmi_tx_top/hdmi_tx_top.bit`.
   Check the same, with 1920x1080 @ 60 Hz, RGB, full range if the
   monitor shows them. This is the 742.5 MHz OSERDES test.
6. Leave it running for at least an hour. Look for sparkles, dropouts,
   the box jumping, or tone dropouts.
7. Record here: monitor make/model, what its info screen reports, LED2
   behaviour, and the run length with any problems.

## Hardware results

2026-12-10, run by the user: JP4 = JTAG, board power-cycled first (PS
unconfigured), HDMI OUT to a TV (model not recorded).

| Check | 720p60 (`hdmi_tx_720p_top`) | 1080p60 (`hdmi_tx_top`) |
|---|---|---|
| Picture | bars, ramp, moving box: OK | 1080p, no visible sparkles or speckles |
| Tone | 1 kHz audible, clean | clean |
| Mode on the TV's info screen | not recorded | "1080p"; the TV shows no refresh rate, RGB or range |
| Run length | short | ~5 min |

- **LED3 blinks with the PS unconfigured:** the 125 MHz PL sysclk runs
  without ps7_init (answers the Phase 0 §3 blinky question).
- **HDMI OUT HPD polarity:** LED2 (the raw pin level) is **off with the TV
  connected and on with the cable unplugged**, so the pin is **active low**,
  matching Digilent's name `hdmi_tx_hpdn`. (The user wrote that LED2 "turns
  back on" on reconnecting; read as "off", since it was off while
  connected. Recheck if a later design depends on it.)
- 1080p60 means the OSERDESE2 run at 742.5 MHz (Phase 0 §3 spike, TX side)
  works on this board with the open flow.
- Not covered: an extended soak (exit criterion "stable for an extended
  run"), and a display that reports 1920x1080@60, RGB, full range.
