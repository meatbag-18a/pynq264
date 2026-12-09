# FPGA HDMI Video Mirror: Feasibility & Plan

Goal: HDMI in → HDMI out (bit-exact passthrough with audio, 1080p60). In
parallel, the board captures video and audio and streams them over Gigabit
Ethernet in a form the PC can **record without re-encoding**. Open-source
toolchains wherever possible. Minimal use of the Zynq ARM cores (no Linux).
**No additional hardware purchases.**

Status: **plan only. Nothing implemented yet**, except the vendored PS init
data in `vendor/ps7_init/`.

Revision history:
- **Rev 2:** MJPEG → lossless JPEG-LS; no Linux.
- **Rev 3:** board confirmed as PYNQ-Z1; explored USB 3.0 add-ons.
- **Rev 4:**
  - No purchases or adapter boards, so the USB 3.0 option is dropped.
  - **H.264 via hardh264 is now the main recording path**: 1080p30 now,
    1080p60 in a later phase, configurable bitrate (now capped at 240 Mb/s, see Rev 5).
  - **JPEG-LS (lossless / near-lossless)** is kept as a second capture mode.
- **Rev 5:**
  - H.264 bitrate capped at **240 Mb/s (default 240)**, with no work to go
    beyond it. If the encoder tops out lower, its practical maximum becomes
    the default.
  - Keyframe (IDR) every **10 frames** by default.
  - Fixed board IP address **192.168.1.254**.
- **Rev 6 (current):**
  - **CBR is the default** rate-control mode.
  - **`mirrorctl` becomes the single PC tool:** control, receive, record.
    It can record H.264 as-is (`--video copy`) or re-encode with **x265** at
    any bitrate or quality, and in mode B it can record losslessly with
    FFV1.
  - **Full range** by default.
  - **MPEG-TS only** for mode A (RTP dropped).

---

## 1. Summary

| Item | Decision / answer |
|---|---|
| Board | **PYNQ-Z1** (XC7Z020-1CLG400C). The Atlys and Spartan-3 boards are unused: no open toolchain, too slow, and no usable link (§10). |
| Passthrough | **1080p60**, bit-exact, audio included. Phase 2 is a go/no-go for 1080p60 *input* on the `-1` I/O. |
| Main capture mode | **H.264 Baseline (hardh264)** at **1080p30**, **CBR (default)** or capped VBR, **1–240 Mb/s (default 240)**, IDR every 10 frames, full range, sent as MPEG-TS over UDP from **192.168.1.254**. `mirrorctl` records it as-is (`--video copy`: the only lossy step is on the board) or re-encodes with x265 at any bitrate or quality. |
| Second capture mode | **JPEG-LS**, RGB 4:4:4. Lossless when the frame fits the link, otherwise near-lossless with a hard bound (every sample within ±1 or ±2), flagged per frame. |
| Future | H.264 at **1080p60** using two slice-parallel encoder engines (Phase 11). |
| Audio | Always lossless (24-bit LPCM) in both modes. |
| Not feasible on this hardware | 4K30 (no transceivers); H.265 (CABAC entropy coding and size); full-strength H.264 at 1080p60 in the first pass. |
| PS (ARM) role | Boot (U-Boot SPL + vendored ps7_init), then a bare-metal program: stream muxing, rate control, GEM/UDP, and a control port. No Linux. The ARM never touches pixel data. |
| Toolchain | openXC7 (Yosys + nextpnr-xilinx + Project X-Ray). hardh264 is VHDL, which goes through **ghdl-yosys-plugin**. No Vivado is needed to build. |

---

## 2. Hardware: PYNQ-Z1

- XC7Z020-1: 53k LUT, 220 DSP, 140 BRAM36. Dual Cortex-A9 @ 650 MHz.
- 512 MB DDR3, 16-bit, PS-side (~2.1 GB/s peak, plan on ~1.3 GB/s usable).
- HDMI in + HDMI out, with TMDS wired directly to the PL (HR banks).
- GbE: RTL8211E PHY on PS MIO pins (GEM0). This is the only fast link (§10).
- The vendored `vendor/ps7_init/pynq-z1/ps7_init_gpl.c` is for exactly this
  board.

---

## 3. Capture mode A: H.264 (main recording path)

### Encoder: hardh264
- Source: hardh264 by Zexia, BSD-style licence, VHDL, 2008
  (sourceforge `hardh264`, GitHub mirror `bcattle/hardh264`).
- Per its manual:
  - Baseline profile, progressive only, CAVLC.
  - Intra 4×4 and intra 8×8 chroma, but only a subset of modes, chosen by
    SAD.
  - Simple P-frame inter prediction.
  - About 1 pixel per clock, designed for ≤ 60 MHz (512 double-rate clocks
    per macroblock).
  - About 3,200 slices on a Spartan-3.
- 1080p30 = 62.2 Mpixel/s. On the 7020 that means ~65–100 MHz with
  1 pixel/clock: a plausible target, but **unverified** (Phase 6).
- Unknowns to settle in Phase 6:
  - motion search range and sub-pixel support;
  - whether a deblocking filter is included (if not, signal
    `disable_deblocking_filter_idc = 1`);
  - the highest bitrate CAVLC sustains at low QP (whatever it reaches, up to
    240 Mb/s, is accepted; no extra work to raise it);
  - input format (raster vs macroblock order);
  - how cleanly it synthesises through GHDL + Yosys + openXC7.

### Pipeline (1080p30)
1. **Frame-rate selection:** inputs ≤ 30 fps are encoded every frame. 50 or
   60 fps inputs are encoded every second frame (→ 25 or 30 fps).
   Passthrough is unaffected.
2. **Colour conversion:**
   - RGB (or YCbCr from the source, read from the AVI InfoFrame) → YCbCr
     4:2:0, 8-bit, BT.709. **Full range (0–255) by default**, limited
     (16–235) selectable, signalled in the VUI (`video_full_range_flag`).
   - The input's own range (RGB full/limited, from the AVI InfoFrame) is
     honoured by the conversion matrix, so blacks and whites map correctly
     whatever the source sends.
   - The EDID advertises selectable RGB quantization range (the QS bit), so
     sources that respect it send full-range RGB.
   - Baseline H.264 only supports 4:2:0. This chroma subsampling is part of
     the one lossy step. Mode B (JPEG-LS) stays 4:4:4 for desktop/text
     content where that matters.
3. **Raster → macroblock conversion:** a 16-line buffer in BRAM,
   double-buffered (~92 KB, ~23 BRAM36). No input frame buffer is needed.
4. **hardh264 core** with the reference/reconstructed frame store in DDR via
   `S_AXI_HP`. Configurable search window cache.
5. **Bitstream writer:** NAL units (Annex B) into a DDR ring, plus per-frame
   size/type records into an index FIFO.
6. **PS:**
   - writes the SPS/PPS/VUI headers;
   - runs rate control;
   - muxes video and audio into **MPEG-TS** and sends it over UDP using
     zero-copy GEM scatter-gather.

### Rate control (configurable 1–240 Mb/s, default 240)
- Goal: **the highest quality that fits comfortably inside GbE.** 240 Mb/s
  uses about a quarter of the link and keeps the stream within H.264
  Level 5.1, so hardware decoders accept it too.
- Ceiling: `min(240 Mb/s, encoder's practical maximum)`. Phase 6 measures
  the encoder's maximum. If the CAVLC coder can't sustain 240 Mb/s at low
  QP, its practical maximum becomes both the ceiling and the default. No
  effort goes into raising it.
- Modes:
  - **CBR (default):** the TS stream runs at exactly the target rate.
    - The encoder's QP is steered frame by frame to spend the budget, down
      to a configurable QP floor. Simple or static scenes that hit the floor
      are padded with TS null packets.
    - The padding is discarded on remux, so recordings of static scenes
      stay small.
  - **Capped VBR:** constant-quality target (QP floor) with a maximum
    bitrate. Simple scenes use fewer bits, and complex scenes are held at
    the cap.
- Target bitrate, maximum bitrate, QP min/max and IDR interval are all set
  at runtime over the control port.
- Frame-level QP decisions run on the PS, from the actual bit counts.
- Optional macroblock-level QP adjustment in the PL, using a simple
  activity measure.
- **Keyframes: IDR every 10 frames by default** (1/3 s at 30 fps).
  Configurable: 1 = all-intra, 5, 10, 30, …
  - At these bitrates frequent IDRs cost little quality.
  - They make seeking and cutting precise and limit the spread of errors
    after a lost packet.
  - They also mean a player that joins the stream mid-way locks on almost
    immediately.
  - Every IDR is preceded by SPS/PPS, and the TS random-access indicator is
    set on it, for maximum compatibility with players and recorders.
- **Signalling:** `profile_idc = 66` (Baseline, flagged
  constrained-baseline where the encoder qualifies), **Level 5.1**. Its
  MaxBR is 240 Mb/s per H.264 Table A-1; verify the exact value and the CPB
  size.
- 240 Mb/s at 1080p30 is 8 Mbit per frame, about 980 bits per macroblock on
  average. Phase 6 measures whether CAVLC keeps up.

### Expected quality
hardh264 has a limited mode search and simple motion estimation, so it needs
noticeably more bitrate than x264 for the same quality. The 240 Mb/s ceiling
is roughly 5–12× what x264 needs for good 1080p30, which should give very
high quality even from a basic encoder. Phase 6 measures this:
PSNR/SSIM/VMAF versus bitrate against x264 `-profile baseline`, on desktop,
game and film/VHS clips.

### Recording on the PC
Use `mirrorctl` (§4a). The stream is also playable live with
`vlc udp://@:5004` or mpv, once `mirrorctl start` has asked the board to
send it to this PC.

---

## 4. Capture mode B: JPEG-LS (lossless / slightly degraded)

- RGB 4:4:4, 8-bit. Each line is split into K = 4 vertical tiles, each
  encoded as an independent, standard JPEG-LS image (line-interleaved RGB).
  Four encoders, each handling ~31 Mpixel/s at 1080p60, or half that at
  1080p30.
- **Policy, per frame:**
  - **Lossless** if the frame fits the link budget.
  - Otherwise **near-lossless** with `NEAR = 1`, or `NEAR = 2` if still too
    large. Every sample is guaranteed within ±NEAR of the original.
  - Each frame is flagged, so the receiver knows exactly which frames were
    bit-exact.
  - Whole frames are dropped (and flagged) only if even `NEAR = 2` would
    overflow the DDR buffer.
  - The maximum allowed NEAR and the frame rate (60 or 30) are configurable.
- Link: GbE, ~0.93 Gb/s. Lossless 1080p60 needs ~3.2:1 compression, which
  desktop/UI content usually reaches. Film and games will mostly run at
  NEAR = 1–2 at 60 fps. At 30 fps they will often be lossless (they need
  ~1.6:1).
- Transport: there's no standard container for JPEG-LS over UDP, so this
  mode uses a simple documented UDP protocol (`docs/protocol.md`).
- Reception, decoding (CharLS), tile stitching, display and recording are
  handled by `mirrorctl` (§4a).
- Open RTL to study or reuse (private project, so licences don't restrict
  reuse):
  WangXuan95/FPGA-JPEG-LS-encoder (GPL-3.0; supports NEAR),
  WangXuan95/UH-JLS, and hpcn-uam/LOCO-ANS-HW-coder.

---

## 4a. PC tool: `mirrorctl`

A single command-line tool (Rust) that controls the board and receives,
displays and records both modes. It drives `ffmpeg` for muxing and
encoding.

```
# Control
mirrorctl --board 192.168.1.254 status
mirrorctl set rc cbr --bitrate 240M --idr 10 --range full
mirrorctl set mode h264|jpegls

# Live view
mirrorctl view

# Mode A (H.264 from the board)
mirrorctl record out.mkv                                # = --video copy (default)
mirrorctl record --video copy out.mkv                   # bit-exact copy of the board's H.264
mirrorctl record --video x265 --crf 18 --preset slow out.mkv
mirrorctl record --video x265 --bitrate 20M out.mkv
mirrorctl record --video x265 --crf 16 --x265-params "tune=grain" out.mkv

# Mode B (JPEG-LS from the board)
mirrorctl record --mode jpegls --video ffv1 out.mkv     # lossless archive (huge)
mirrorctl record --mode jpegls --video x265 --crf 16 --pix-fmt yuv444p10 out.mkv
mirrorctl record --mode jpegls --video jpegls out/      # raw tiles as received
```

- **What each command does:**
  - sends `start` with keepalives, and `stop` when finished (§6
    Networking);
  - receives the stream;
  - runs `ffmpeg`, with `-c:v copy`, or `-c:v libx265` and the requested
    `-crf` / `-b:v` / `-preset` / `-x265-params`.
  - Audio always becomes FLAC (lossless) in both modes.
- **Colour metadata:** set correctly in every output (range, BT.709
  matrix/primaries/transfer), including x265 output, so full-range video
  plays back with the right levels.
- **x265 and generation loss:**
  - From **mode A**, x265 re-encodes already-lossy H.264. That's a second
    lossy step. It's small when the source is 240 Mb/s, but not zero. Use
    `--video copy` for maximum fidelity, and x265 when you want much smaller
    files.
  - From **mode B**, x265 is the **only** lossy step. The source is lossless
    or within ±1–2, and RGB 4:4:4. This is the best route to
    high-quality H.265 archives, and supports 4:4:4 and 10-bit x265 output.
- **Real-time limits:**
  - x265 at slower presets may not keep up with 1080p30/60 on every PC.
    `mirrorctl` watches the encoder speed. If it drops below real time,
    `mirrorctl` warns and, with `--later`, falls back to recording the
    source (copy, or FFV1 in mode B) and transcodes after capture ends:
    `mirrorctl transcode in.mkv out.mkv ...`.
  - The temporary space needed is shown up front: ~108 GB/hour at 240 Mb/s
    CBR before padding is removed.
- **Mode B tile reassembly:** `mirrorctl` checks every frame flagged
  lossless against its CRC, and reports per-recording statistics: % of
  frames lossless, NEAR=1, NEAR=2, dropped.

### Switching modes
- Preferred: **both encoders in one bitstream**, with the mode selected at
  runtime over the control port. Passthrough is never interrupted.
- If they don't fit together (§9): **two bitstreams**. The PS reloads the PL
  over PCAP to switch modes, which interrupts passthrough for about a
  second. Acceptable for a mode change that only happens between
  recordings.

---

## 5. Audio (both modes)

- HDMI data islands are passed through bit-exact (symbol-level repeater).
- For capture they are decoded:
  - TERC4 decode, BCH ECC check/correct;
  - ACR packets → sample rate;
  - Audio Sample Packets (IEC 60958) → LPCM;
  - AVI and Audio InfoFrames parsed.
- The EDID advertises LPCM 2-ch 32/44.1/48 kHz. Multichannel and compressed
  bitstream audio (AC-3 and so on) are later options.
- Packaging:
  - **Mode A:** 24-bit LPCM in MPEG-TS as **SMPTE 302M**, a standard format
    for LPCM in TS that ffmpeg can read.
  - **Mode B:** an audio record in the custom protocol.
- Timestamps: one shared 90 kHz PTS counter in the PL stamps video frames
  and audio blocks. MPEG-TS PCR is derived from it. A/V sync is exact.

---

## 6. Use of the Zynq PS

- **Why it can't be avoided:** the GbE PHY, the DDR3 and the SD boot path
  are all wired to the PS, and the PL can't configure itself.
- **Boot:**
  1. BootROM → U-Boot SPL, which runs the vendored ps7_init (MIO, PLLs,
     clocks, DDR3).
  2. SPL loads the bitstream from SD into the PL.
  3. SPL jumps to the bare-metal application.
- **The bare-metal application** (C, `arm-none-eabi-gcc`, no vendor BSP):
  - GEM0 + PHY driver with zero-copy scatter-gather TX descriptors and
    checksum offload;
  - minimal UDP/IP plus ARP/ICMP (hand-written, or lwIP in raw mode);
  - mode A: SPS/PPS/VUI writer, rate control, MPEG-TS mux (PAT/PMT, PES,
    PCR, null padding for CBR);
  - mode B: protocol framing of tiles and audio;
  - UDP control port (mode, bitrate, IDR interval, QP limits, NEAR, frame rate,
    EDID profile, stats);
  - PL reload over PCAP if a mode change needs a second bitstream.
- **Networking defaults:**
  - Fixed IPv4 **192.168.1.254/24**, no gateway, no DHCP. Values are
    compiled in as defaults and can be changed over the control port, saved
    to a config file on the SD card if needed.
  - **MAC address:** a locally administered address derived from the Zynq
    device DNA, so it is stable per board. Check whether the PYNQ-Z1 stores a
    factory MAC in its QSPI flash's OTP area, and use that if it does.
  - **Control port:** UDP 5000.
  - **Destination:** the board doesn't broadcast a 240 Mb/s stream. A PC
    sends `start` to the control port, and the board streams to that PC's
    IP address at the requested port (default 5004). It stops on `stop` or
    when keepalives stop arriving. This avoids flooding the LAN and needs no
    destination to be configured.
  - It answers ARP and ICMP echo, so `ping 192.168.1.254` works.
- The ARM never touches pixel data. It builds headers, and the GEM DMA reads
  payloads straight from the DDR rings the PL wrote.
- Fallback if the A9 can't keep up with mode B's ~900 Mb/s packet rate: move
  the UDP/IP header generation into the PL.
- PL designs must instantiate `PS7` and use or keep `FCLKCLK`.

---

## 7. Architecture

```
             ┌──────────────────────────── PL (fabric) ────────────────────────────┐
HDMI IN ──►  │ EDID ROM + HPD; MMCM clock recovery; ISERDES/IDELAY; align/deskew    │
             │        │ 10-bit symbols ×3                                           │
             │        ├────────────► OSERDES ───────────────────────────────────► HDMI OUT 1080p60
             │        │  symbol-level repeater (bit-exact, incl. audio)             │
             │        ▼                                                             │
             │ TMDS / TERC4 decode → pixels + timing │ data islands → BCH → PCM     │
             │        │                                              │              │
             │   ┌────┴──────────────── mode select ───────┐         │              │
             │   ▼ Mode A                                  ▼ Mode B  │              │
             │ frame-rate select (60→30)            K-tile splitter  │              │
             │ RGB→YCbCr 4:2:0                      4× JPEG-LS       │              │
             │ raster→MB (16-line BRAM)             (NEAR 0/1/2)     │              │
             │ hardh264 (Baseline, CAVLC) ◄─ QP ─┐         │         │              │
             │   ▲ ref/recon frames ◄─► DDR      │         │         │              │
             │   ▼                               │         ▼         ▼              │
             │ NAL writer ────────────► DDR rings + index FIFO (90 kHz PTS) ◄───────┘
             └─────────────────────────────────┼──────────┬──────────────────────────┘
             ┌──── PS: bare-metal, no OS ──────┴──────────▼──────────────────────────┐
             │ rate control · SPS/PPS · MPEG-TS mux (A) / protocol framing (B)      │
             │ GEM0 zero-copy TX · ARP/ICMP · UDP control port                     │
             └──────────────────────────────── GEM0 ─► RTL8211E ─► GbE ───────────┘

PC: mirrorctl  Mode A → copy (bit-exact H.264) or x265 (any bitrate/CRF) → MKV
               Mode B → CharLS decode → FFV1 (lossless) / x265 / raw JPEG-LS
    VLC/mpv for live view of mode A.
```

### Out of scope: HDCP
This design does not implement or circumvent HDCP. Use sources without HDCP.

---

## 8. Toolchain

| Function | Tool |
|---|---|
| Synthesis | Yosys (`synth_xilinx -arch xc7`). VHDL (hardh264) through **ghdl-yosys-plugin**. |
| Place & route / bitstream | nextpnr-xilinx (openXC7), Project X-Ray |
| Simulation | Verilator + cocotb; GHDL for hardh264 (or a mixed-language flow via GHDL → Verilog netlist) |
| Reference models | ffmpeg/libavcodec (H.264 decode, PSNR/SSIM/VMAF), x264 (quality baseline), CharLS (JPEG-LS bit-exact check) |
| JTAG / debug | openFPGALoader, OpenOCD |
| Toolchain pinning | `pynq/`: Debian `package=version` list, submodules at fixed commits (yosys v0.71, openXC7 nextpnr/prjxray/prjxray-db as pinned by openXC7's toolchain-installer, GHDL v6.1.0 built from source, ghdl-yosys-plugin, U-Boot v2026.10), `install.sh`. No containers. |
| Boot | U-Boot SPL + vendored ps7_init |
| PS software | `arm-none-eabi-gcc`, bare metal |
| PC tools | `mirrorctl` (Rust): control + receive + record, using CharLS and ffmpeg (libx265, FFV1, FLAC); VLC/mpv for live view |

Phase 0 must confirm that openXC7 supports and routes `ISERDESE2`,
`OSERDESE2`, `IDELAYE2`, `BUFIO`/`BUFR`, `MMCME2_ADV`, `PS7` (HP/GP/IRQ)
and `TMDS_33` at 742.5 MHz.

---

## 9. Rough resource budget (7020)

| Block | LUT (est.) | BRAM36 | DSP |
|---|---|---|---|
| HDMI RX + align + EDID | 2–3k | 1–2 | 0 |
| HDMI TX / repeater | 1k | 0 | 0 |
| Data islands + audio | 2k | 2 | 0 |
| Mode A: colour conversion + raster→MB | 1–2k | ~23 | 6–9 |
| Mode A: hardh264 + frame-store DMA + search cache | 8–20k (guess: ~3.2k Spartan-3 slices reported) | 10–30 | 0–10 |
| Mode B: 4× JPEG-LS + tiler | 12–25k | 10–20 | 0–8 |
| DDR rings, index FIFOs, AXI, regs | 3–5k | 8–16 | 0 |
| **Both modes together** | **~29–58k of 53k** | **~54–93 of 140** | **≤ 30** |

- Mode A alone and Mode B alone each fit comfortably.
- Both modes together may fit, so the single-bitstream option needs real
  numbers from Phase 6/8.
- DDR bandwidth for mode A at 1080p30 is ~0.5 GB/s (reference read + recon
  write + bitstream), within the ~1.3 GB/s usable.

---

## 10. Alternatives considered and rejected

| Option | Why not |
|---|---|
| USB 3.0 bridge (FT601) adapter | Requires a purchase or a custom PCB. Ruled out. |
| Pmod jumper wires to the Atlys, using its GbE as a second link | Its Pmod has only 8 signals (~0.4–0.7 Gb/s over jumpers). Total stays well below the ~3 Gb/s needed for worst-case lossless. Needs two NICs on the PC. Atlys requires ISE (proprietary). |
| Spartan-3 board | At most 10/100 Ethernet. ISE only. |
| USB 2.0 / SD on the Z1 | Slower than GbE. |
| H.265 | CABAC entropy coding is mandatory and hard to sustain in the 7020 fabric. The open HEVC hardware encoders found are intra-only and target large FPGAs. |
| Full-strength H.264 1080p60 | A commercial 1080p30 core used ~66% of the 7020's LUTs and nearly all BRAM, on a faster speed grade with 32-bit DDR. |
| Software encoding on the A9 | Far too slow for 1080p. |
| MJPEG | Superseded: H.264 gives better quality per bit, and JPEG-LS covers the high-fidelity case. |

---

## 11. Phased plan

Each phase ends with a demonstrable result. Every RTL block is simulated
before it goes on hardware.

### Phase 0: Platform and boot chain
- Build openXC7 and ghdl-yosys-plugin. JTAG blinky, then a blinky with
  `PS7` instantiated.
- U-Boot SPL with the vendored ps7_init. SD boot, DDR memtest,
  cross-check against UG585 and the schematic.
- SPL loads the bitstream and runs a bare-metal "hello" over UART.
- Bare-metal GEM at 192.168.1.254: ping, then ≥ 900 Mb/s UDP with
  zero-copy descriptors.
- SERDES/IDELAY/MMCM spike at 742.5 MHz.
- **Exit:** reproducible build from source to SD image, with no Vivado.

### Phase 1: HDMI output
Test pattern at 720p60, then 1080p60, plus data islands carrying a test tone.

### Phase 2: HDMI input
EDID/HPD, clock recovery, IDELAY eye-centring, alignment, deskew, decode,
error counters. **Go/no-go for 1080p60 input.**

### Phase 3: Passthrough
Symbol-level repeater, robust to unplugging and mode changes. A 1080p60
mirror with audio.

### Phase 4: Data-island and audio decode
TERC4/BCH/packet parsing → LPCM with PTS. Bit-exact against a known source.

### Phase 5: Capture plumbing and MPEG-TS
- DDR rings, index FIFO, PTS counter, PS mux framework.
- MPEG-TS muxer on the PS with audio only (SMPTE 302M).
- Record it with ffmpeg and verify the audio is bit-exact.
- Control port v1, and `mirrorctl` v1 (status/set/start/stop, record audio).
- **Exit:** a lossless audio stream recorded on the PC, in a standard
  container.

### Phase 6: hardh264 evaluation (simulation first) ← key go/no-go
- Run hardh264 in GHDL on test clips (desktop, game, film/VHS).
- Decode its output with ffmpeg and check it conforms (decodes cleanly, no
  errors).
- Measure:
  - quality vs bitrate (PSNR/SSIM/VMAF) against x264 baseline;
  - maximum sustainable bitrate (CAVLC at low QP);
  - motion search capability;
  - deblocking presence.
- Synthesise through GHDL → Yosys → openXC7: resources and Fmax on the -1
  part.
- Decide the improvements needed for 1080p30 at good quality. Candidates:
  larger search range, more intra modes, CAVLC throughput,
  macroblock-level QP input.
- **Exit:** a written evaluation, and the go-ahead for 1080p30, possibly
  with the list of improvements. If hardh264 is unworkable, choose between
  extending it and writing a new Baseline encoder, informed by what it
  taught us.

### Phase 7: H.264 1080p30 on hardware
- Frame-rate selection, colour conversion, raster→MB buffer, frame-store
  DMA, NAL writer.
- PS: SPS/PPS/VUI, rate control (CBR default / capped VBR, 1–240 Mb/s,
  default 240), IDR every 10 frames (configurable), SPS/PPS on every IDR, MPEG-TS mux of video + LPCM audio.
- **Exit:**
  - 1080p30 H.264 + lossless audio, streamed while the 1080p60 passthrough
    runs;
  - recorded with `mirrorctl record` (copy, and x265 at a chosen CRF and
    bitrate), playable in VLC;
  - bitrate holds to the target across content;
  - A/V in sync over a 1-hour recording.

### Phase 8: JPEG-LS mode (lossless / near-lossless)
- Encoder core (regular + run mode, contexts, Golomb, NEAR), bit-exact
  against CharLS on the corpus.
- 4-tile splitter/merger, per-frame NEAR policy, custom UDP protocol.
- `mirrorctl` mode B: reception, CharLS decode, stitching, FFV1/x265/raw
  recording.
- Integrate mode switching: one bitstream if it fits, otherwise two
  bitstreams with a PCAP reload.
- **Exit:**
  - lossless desktop capture at 1080p60;
  - film/games flagged as NEAR ≤ 2 when needed;
  - every frame flagged lossless verified bit-exact.

### Phase 9: H.264 quality improvements
Implement the improvements chosen in Phase 6 (search range, intra modes,
deblocking, adaptive QP). Re-measure against x264.

### Phase 10: Polish
Control CLI, robustness (unplug, mode or resolution changes mid-stream,
network loss), latency measurement, docs.

### Phase 11 (future): H.264 1080p60
- **Two encoder engines**, each encoding one half of the frame (top/bottom)
  as its own slice:
  - motion search restricted to the engine's own region;
  - deblocking across the slice boundary disabled
    (`disable_deblocking_filter_idc = 2`) or handled with a shared edge
    pass.
  - A slice-aware NAL merger in the PL or PS.
- Alternative or addition: 2 pixels/clock per engine, or a higher clock
  where timing allows.
- Check DDR bandwidth (~1.0 GB/s at 1080p60) against the 16-bit DDR3. Raise
  the level signalling.
- **Exit:** 1080p60 H.264 at up to 240 Mb/s alongside the passthrough. At
  60 fps that's about half the bits per frame of 1080p30 at the same rate,
  which is still very high quality.

---

## 12. Risks

| Risk | Impact | Mitigation |
|---|---|---|
| 1080p60 TMDS input beyond the `-1` I/O spec | No 1080p60 passthrough | Phase 2 go/no-go. Fallback to 1080p30 or 720p60. |
| openXC7 gaps (SERDES/IDELAY/MMCM/PS7, timing) | Toolchain blocker | Phase 0 spike. Vendor-neutral RTL. |
| hardh264 VHDL through GHDL/Yosys/openXC7 | Synthesis friction | Try early (Phase 6). Port problem parts to Verilog if needed. |
| hardh264 quality or features weaker than hoped | Lower quality per bit | We have bitrate to spare (≤ 240 Mb/s). Phase 9 improvements. |
| CAVLC throughput at low QP below 240 Mb/s | Lower ceiling | Accepted: use whatever it sustains as the ceiling and the default. No dedicated work. |
| Logic or BRAM too tight for both modes | Mode switch needs a PL reload | Two-bitstream fallback (§4). |
| A9 packet rate for mode B | Lower mode B throughput | Move header generation into the PL. |
| Vendored ps7_init errors | Boot/DDR issues | Memtest. Cross-check against UG585. Regenerate once with Vivado as a last resort. |
| HDCP sources | No video | Documented limitation. |

---

## 13. Decisions log

- Board: PYNQ-Z1. No additional purchases.
- Mode A: hardh264 H.264 at 1080p30 (1080p60 later), CBR default,
  1–240 Mb/s, default 240. No work to exceed 240 Mb/s; if the encoder tops
  out lower, its maximum becomes the default.
- Keyframes: IDR every 10 frames.
- Colour range: full by default.
- Transport: MPEG-TS over UDP (RTP not planned).
- Network: fixed IP 192.168.1.254/24. Streams to the PC that requests it.
- PC tool: `mirrorctl`, with `--video copy` and `--video x265` (arbitrary
  CRF or bitrate), plus FFV1 for mode B.

No open questions at the moment.
