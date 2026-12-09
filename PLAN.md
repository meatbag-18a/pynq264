# FPGA HDMI Video Mirror — Feasibility & Plan

Goal: HDMI in → HDMI out (passthrough with audio) and, in parallel, capture
video and audio and stream them over Ethernet. Use open-source toolchains
wherever possible.

Status: **plan only — nothing implemented yet.**

---

## 1. Short answers

| Question | Answer |
|---|---|
| Which board? | **The PYNQ board (Zynq XC7Z020).** The Atlys is not a realistic option (see §2). |
| 1080p60 passthrough? | **Probably.** 1.485 Gb/s per TMDS lane is above the datasheet limit for the 7020's HR I/O at the `-1` speed grade, but many 7020 boards run 1080p60 in practice. Phase 2 tests this first. |
| 4K30? | **No, on either board.** 4K30 needs 2.97 Gb/s per lane. The 7020 has no multi-gigabit transceivers (GTX), and the Spartan-6 LX45 on the Atlys has no GTP transceivers. This needs different hardware. |
| Audio capture and passthrough? | **Yes, on the PYNQ.** HDMI audio travels in "data island" packets. We pass them through untouched and decode a copy for capture. |
| H.264/H.265 encoding on the board? | **Not realistic.** The 7020 has no video encoder block, its fabric is far too small for an H.265 encoder at 1080p60, and the dual Cortex-A9 is far too slow to encode in software. **Plan: encode MJPEG in the fabric, then transcode to H.264/H.265 on the receiving PC** (ffmpeg/GStreamer, with GPU encoding if available). |
| Without proprietary Xilinx/AMD tools? | **Mostly.** The 7-series/Zynq-7000 fabric is supported by **openXC7** (Yosys + nextpnr-xilinx + Project X-Ray). Caveats: one-time PS7/DDR init data, less mature timing analysis, and supported primitives must be confirmed (§4). The Spartan-6 has **no** usable open flow: it requires ISE 14.7, which is proprietary and discontinued. |

### Why raw video can't go straight out over Gigabit Ethernet

| Stream | Data rate |
|---|---|
| 1080p60 RGB 8-bit | ~2.99 Gb/s |
| 1080p60 YCbCr 4:2:2 | ~1.99 Gb/s |
| 1080p30 YCbCr 4:2:2 | ~1.00 Gb/s (just over what GbE can carry) |
| Gigabit Ethernet payload | ~0.94 Gb/s at best. Through the Zynq PS GEM + Linux, expect ~0.6–0.9 Gb/s. |
| 1080p60 MJPEG at ~5–10:1 | ~0.3–0.6 Gb/s ✔ |
| 2-channel 48 kHz 24-bit LPCM | ~2.3 Mb/s (negligible) |

To get full frame rate over GbE, the video must be compressed. Raw video still
works at a reduced frame rate (useful for bring-up).

---

## 2. Board comparison

| | PYNQ (Z1 or Z2), XC7Z020-1 | Atlys, XC6SLX45-3 |
|---|---|---|
| Logic | 53k LUT, 220 DSP, 140 BRAM36 (~4.9 Mb) | 27k LUT, 58 DSP, 116 BRAM18 (~2.1 Mb) |
| CPU | Dual Cortex-A9 @ 650 MHz, runs Linux | none (soft core only) |
| DRAM | 512 MB DDR3, 16-bit | 128 MB DDR2, 16-bit |
| HDMI | 1 in + 1 out, TMDS wired directly to the FPGA | 2 in + 2 out (some go through a TMDS buffer) |
| 1080p60 I/O | out of spec at `-1`, often works | further out of spec. 720p is the realistic limit. |
| Ethernet | GbE PHY on the **PS** pins (RGMII) → must go through the PS GEM | GbE PHY (88E1111) wired to the **fabric** → a hardware UDP stack can run at full line rate |
| Audio codec | Z2: ADAU1761; Z1: PWM out + mic only | AC'97 LM4550 |
| Open toolchain | **openXC7** (Yosys/nextpnr-xilinx/prjxray) | **none**: requires ISE 14.7 |

The Atlys's one real advantage is that its PHY is wired to the fabric. The I/O
speed, logic size and toolchain each rule it out on their own. **Recommendation:
PYNQ.**

> Note: "PYNQ with a 7020" could be a PYNQ-Z1 (Digilent) or a PYNQ-Z2 (TUL).
> Both have direct-to-fabric HDMI in and out and PS-side GbE. The plan works
> for either. Only pin constraints and the analog audio codec differ.

---

## 3. Architecture (PYNQ)

```
             ┌──────────────────────── PL (fabric) ─────────────────────────┐
HDMI IN ──►  │ EDID ROM (I²C slave) + HPD                                    │
 (TMDS)      │ Clock recovery (MMCM, ×5 / ×1)                                │
             │ ISERDESE2 + IDELAYE2 per lane, bit/word align, lane deskew    │
             │        │ 10-bit TMDS symbols (3 lanes)                        │
             │        ├──────────────► OSERDESE2 ─────────────────────────► HDMI OUT
             │        │   (symbol-level repeater: bit-exact passthrough,     │
             │        │    including audio data islands and InfoFrames)      │
             │        ▼                                                      │
             │ TMDS/TERC4 decode → video timing + pixels | data-island pkts  │
             │        │                                       │              │
             │  colour conv. / 4:2:2                 packet parser (BCH ECC) │
             │        │                               ACR / ASP / InfoFrames │
             │  MJPEG encoder (inline, line buffers in BRAM)  │ PCM samples  │
             │        │                                       │              │
             │  common 90 kHz / 48 kHz timestamp counter ─────┤              │
             │        ▼                                       ▼              │
             │  AXI DMA writers ──► AXI HP ports ──► DDR ring buffers        │
             └────────────────────────────────────────────────┬─────────────┘
                                                               │
             ┌──────────────── PS (Cortex-A9, Linux) ──────────▼─────────────┐
             │ Driver: reserved-memory rings + IRQ/poll, mmap to userspace   │
             │ Streamer: RTP/UDP video (RFC 2435 JPEG; RFC 4175 raw mode)    │
             │           RTP L24 audio (RFC 3190), RTCP SR for A/V sync      │
             │           (alt: MPEG-TS over UDP/SRT)                         │
             │ Control: mode, quality, EDID choice, stats (small HTTP/CLI)   │
             └──────────────────────────── GEM ──► GbE ──► network ──────────┘

Receiving PC: GStreamer/ffmpeg → display, record, or transcode to H.264/H.265.
```

Key design decisions:

1. **Pass through at the symbol level, not by re-encoding.** The recovered
   10-bit symbols are re-serialised unchanged. HDMI out is then bit-exact,
   including audio, InfoFrames and any packet types we don't understand. No
   frame buffer is needed and latency stays at a few pixel clocks. Capture taps
   the same symbol stream, so a capture-side bug can't break passthrough.
2. **Compress inline.** The JPEG encoder works on 8 or 16 lines buffered in
   BRAM, so only *compressed* data goes to DDR. This keeps the 16-bit DDR3 and
   the A9's memory bandwidth free.
3. **Keep EDID under our control.** The FPGA presents its own EDID. It
   advertises only modes and formats we handle: up to 1080p60, RGB/YCbCr 4:4:4
   8-bit, no deep colour, LPCM 2ch 32/44.1/48 kHz. Proxying the downstream
   monitor's EDID (filtered) is a later option.
4. **Timestamp in hardware.** Video frames and audio sample blocks get stamps
   from one PL counter, so A/V sync is exact and doesn't depend on Linux
   scheduling.
5. **Encode H.264/H.265 downstream.** The board sends MJPEG plus PCM, and the
   receiver transcodes. This is the only realistic way to get H.26x output from
   this hardware.

### Out of scope: HDCP
Sources that enforce HDCP (most streaming boxes, Blu-ray, some consoles)
will either refuse to output to this device or send encrypted TMDS. This
design does not implement or circumvent HDCP. Use sources without HDCP
(PCs, cameras, consoles with HDCP disabled, test generators).

---

## 4. Open-source toolchain plan

| Function | Tool |
|---|---|
| Synthesis | Yosys |
| Place & route | nextpnr-xilinx (openXC7) with prjxray-db for xc7z020clg400 |
| Bitstream | fasm2frames / xc7frames2bit (openXC7) |
| Simulation | Verilator + cocotb (Icarus as fallback) |
| HDL | Verilog / Yosys-compatible SystemVerilog subset (Amaranth can be used for generators if useful) |
| JTAG load | openFPGALoader (onboard FTDI) |
| Boot / OS | U-Boot (SPL) + mainline Linux (Zynq support, `macb` GEM driver) built with Buildroot. Bitstreams loaded via `fpga_manager`. |
| Host side | GStreamer / ffmpeg |

Known gaps to settle in Phase 0:

- **PS7 / DDR init.** The Zynq PS needs register init (MIO, clocks, DDR
  timing). Normally Vivado generates this as `ps7_init`. Options, in order of
  preference: (a) use an existing GPL `ps7_init_gpl.c` from U-Boot for this or
  a close board, or a community port; (b) write it from the PYNQ schematic and
  the TRM; (c) generate it **once** with free Vivado and commit the output.
  This is a one-time data artifact, not a toolchain dependency.
- **Primitive coverage in openXC7.** Confirm that `PS7`, `MMCME2_ADV`,
  `ISERDESE2`, `OSERDESE2`, `IDELAYE2`/`IDELAYCTRL`, `BUFIO`/`BUFR` and
  `TMDS_33` I/O are supported and route correctly at 742.5 MHz (the 5× bit
  clock at 1080p60).
- **Timing analysis.** openXC7's timing analysis is less mature. Mitigation:
  generous margins, on-hardware checks (eye scans with IDELAY taps, error
  counters), and optionally a run through Vivado's timer as a cross-check only.
- **No vendor IP.** Every block (DVI/HDMI RX/TX, DMA, AXI interconnect) is
  written in RTL or taken from permissively licensed open cores. Candidates to
  evaluate: hdl-util/hdmi (TX with audio data islands), Digilent's dvi2rgb
  (as a reference for alignment), verilog-axi / verilog-ethernet (Forencich),
  and open JPEG encoder cores. Check each licence.

---

## 5. Phased plan

Each phase ends with a demonstrable result. Simulation (cocotb) comes before
hardware for every RTL block.

### Phase 0: Toolchain and platform bring-up
- Build openXC7. Blink an LED on the PYNQ, loaded via openFPGALoader.
- Build U-Boot + Linux + Buildroot rootfs with no Vivado-generated files
  (settle the ps7_init question). Boot from SD. Ethernet up.
- Load a PL bitstream from Linux via `fpga_manager`. Make a minimal AXI-Lite
  register block readable from userspace.
- Spike: an ISERDES/OSERDES/IDELAY/MMCM test design builds and runs at
  742.5 MHz.
- **Exit:** reproducible scripted build (Makefile/Nix/container) from RTL to
  bootable SD image.

### Phase 1: HDMI output
- TMDS encoder, OSERDES 10:1, video timing generator, test pattern.
  720p60 first, then 1080p60.
- Add data-island generation (audio sample packets, ACR, InfoFrames) with a
  test tone. Confirm a TV/monitor plays the audio.
- **Exit:** stable 1080p60 colour bars + 1 kHz tone on a real display.

### Phase 2: HDMI input
- EDID EEPROM emulation on DDC (I²C slave), HPD control.
- MMCM clock recovery. Per-lane IDELAY sweep to find the eye centre
  (auto-calibration with periodic re-centring). Bit slip / word alignment on
  control tokens. Inter-lane deskew FIFO.
- TMDS decode + video timing detection (resolution, refresh rate,
  interlaced/progressive), reported over AXI-Lite.
- Error counters (TMDS disparity / invalid symbols, TERC4/BCH errors).
- **Exit:** clean lock at 720p60 and **1080p60** with zero errors over hours.
  Record the eye margin per lane. ← *Go/no-go for 1080p60 on the `-1` part.*

### Phase 3: Passthrough
- Symbol-level repeater: RX symbols → TX OSERDES, clocked from the recovered
  clock. Handle loss of lock / mode changes cleanly (blank output, re-lock).
- Optionally proxy downstream HPD/EDID.
- **Exit:** a PC source mirrored to a monitor at 1080p60 *with audio*, no
  visible artefacts, survives hot-plug and mode switches.

### Phase 4: Data-island and audio decode
- TERC4 decode, BCH ECC check/correct, packet framing.
- Parse ACR (N/CTS → sample rate), Audio Sample Packets (IEC 60958 subframes
  → PCM), AVI InfoFrame (colour space, quantisation range) and Audio
  InfoFrame.
- Audio FIFO with hardware timestamps.
- **Exit:** PCM samples read from Linux match the source bit-for-bit (test
  with a known signal).

### Phase 5: Capture path, uncompressed
- Colour conversion to YCbCr 4:2:2 (or pass through if the source is already
  YCbCr). Optional frame decimation and 2× downscale.
- AXI DMA writer → HP port → DDR ring buffers for video and audio. Linux
  driver (reserved-memory + UIO or a small kernel module) mmapping the rings.
- Userspace streamer (C or Rust): RTP RFC 4175 raw video + RTP L24 audio with
  RTCP, or MPEG-TS. GStreamer receive pipeline documented.
- **Exit:** end-to-end A/V on a PC at reduced rate (e.g. 1080p at ~10–15 fps,
  or 540p60) with correct lip sync. Measure real GEM throughput.

### Phase 6: Inline MJPEG compression
- JPEG baseline encoder at ≥1 pixel/clock at 148.5 MHz: colour conversion,
  4:2:2 or 4:2:0 subsampling, 2D DCT, quantisation (runtime-loadable tables),
  zig-zag, Huffman with parallel/staged bit packing. Entropy coding is the
  throughput risk. Budget for two slice-parallel encoders if needed.
- Rate control: firmware adjusts the quality / quantisation scale per frame
  from the compressed-size feedback to stay under the target bitrate.
- RTP/JPEG (RFC 2435) packetiser in userspace.
- **Exit:** 1080p60 MJPEG + audio at ~300–600 Mb/s, playable in
  GStreamer/VLC/ffmpeg. A documented host-side `ffmpeg` command transcodes to
  H.265.

### Phase 7: Polish
- Control plane: web/CLI for mode, quality, EDID profile, stats.
- Robustness: source unplug/replug, resolution changes mid-stream, network
  congestion (drop frames, never stall passthrough).
- Latency measurement (glass-to-glass) and documentation.

### Stretch / research
- Intra-only H.264 in fabric (CAVLC I-frames) to evaluate against MJPEG.
  Inter-frame H.264/H.265 is out of reach on the 7020.
- Hardware UDP/RTP offload to cut A9 load (the PHY is PS-side, so this means
  feeding the GEM DMA directly).
- 4:4:4 / higher-quality modes at lower frame rates.

---

## 6. Rough resource budget (7020)

| Block | LUT (est.) | BRAM36 | DSP |
|---|---|---|---|
| HDMI RX + align + EDID | 2–3k | 1–2 | 0 |
| HDMI TX / repeater | 1k | 0 | 0 |
| Data island decode + audio | 2k | 2 | 0 |
| Colour conversion / subsampling | 1k | 0–4 | 6–9 |
| MJPEG encoder (×1–2) | 10–25k | 20–40 | 20–60 |
| AXI DMA + interconnect + regs | 4–6k | 4–8 | 0 |
| **Total** | **~20–38k of 53k** | **~30–55 of 140** | **~30–70 of 220** |

These are estimates only. They suggest everything fits with margin.

---

## 7. Risks

| Risk | Impact | Mitigation |
|---|---|---|
| 1080p60 TMDS over the spec of the `-1` HR I/O | No 1080p60 | Phase 2 go/no-go. Fallbacks: 1080p30 or 720p60. Careful IDELAY eye centring. |
| openXC7 gaps (SERDES/IDELAY/MMCM, PS7, timing) | Toolchain blocker | Phase 0 spike before any real RTL. Keep RTL vendor-neutral so Vivado stays a possible fallback. |
| JPEG entropy coder throughput | <60 fps compressed | Slice-parallel encoders, 4:2:0, cap quality via rate control. |
| A9 + GEM throughput | Lower bitrate ceiling | Zero-copy, large UDP sends, jumbo frames where the network allows. Compress harder. |
| Sources using YCbCr / deep colour / unusual modes | Wrong colours / no lock | Restrict modes via EDID. Handle the colour space from the AVI InfoFrame. |
| HDCP sources | No video | Documented limitation (out of scope). |
| 4K30 / on-board H.265 required after all | Board unsuitable | Needs other hardware (e.g. an FPGA with transceivers, or an SoC with a hardware video encoder). That gives up the open-toolchain goal or the all-FPGA approach. |

---

## 8. Open questions

1. PYNQ-Z1 or PYNQ-Z2? (Pin constraints and analog audio codec differ.)
2. Receiver: a specific player/recorder, or anything GStreamer/ffmpeg can
   read? Should the stream be playable in VLC directly (MPEG-TS) or is RTP+SDP
   fine?
3. Latency target for the network stream (affects buffering and rate control)?
4. Is 1080p60 MJPEG + downstream H.265 transcode acceptable, given that
   4K30 and on-board H.265 aren't possible on this hardware?
