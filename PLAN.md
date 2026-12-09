# FPGA HDMI Video Mirror: Feasibility & Plan

Goal: HDMI in → HDMI out (passthrough with audio). In parallel, capture the
video and audio **losslessly** and stream them over Ethernet. Use open-source
toolchains wherever possible, and use the Zynq's ARM cores as little as
possible.

Status: **plan only. Nothing implemented yet**, except the vendored PS init
data in `vendor/ps7_init/`.

Revision 2 changes: MJPEG replaced by lossless JPEG-LS. No Linux: the ARM is
used only as a boot loader plus a small bare-metal packet pump. Board
identification added.

---

## 1. Short answers

| Question | Answer |
|---|---|
| Which board? | **The PYNQ board (Zynq XC7Z020).** The Atlys is not a realistic option (§2). |
| 1080p60 passthrough? | **Probably.** 1.485 Gb/s per TMDS lane is above the datasheet limit for the 7020's HR I/O at the `-1` speed grade, but many 7020 boards run it in practice. Phase 2 is a go/no-go test for this. |
| 4K30? | **No, on either board.** It needs 2.97 Gb/s per lane, and neither chip has multi-gigabit transceivers. |
| Audio capture and passthrough? | **Yes.** Passthrough is bit-exact. Captured audio is decoded to PCM and sent losslessly. |
| H.264/H.265 on the board? | **No.** Not feasible on the 7020 (no encoder hardware, too little logic). The plan is now lossless anyway (§3). |
| Lossless capture? | **Yes, with limits set by Gigabit Ethernet.** Use **JPEG-LS** in the fabric. Lossless 1080p60 fits GbE for desktop and screen content. Camera, film and game content usually doesn't fit at 60 fps losslessly: that needs a policy choice (drop frames, near-lossless with a hard error bound, or 30 fps). See §3. |
| Avoid the Zynq processor? | **Not completely.** On the PYNQ, the Ethernet PHY, the DDR3 and the SD-card boot path are all wired to the PS (§4). We can still avoid Linux and keep the ARM out of the data path. The ARM runs a vendored PS init blob and a few hundred lines of bare-metal C. |
| Without proprietary Xilinx/AMD tools? | **Yes, for the fabric:** openXC7 (Yosys + nextpnr-xilinx + Project X-Ray). The PS init data is a one-time Vivado-generated blob, now vendored (`vendor/ps7_init/`), so Vivado is not needed to build. The Spartan-6 only works with ISE, which rules out the Atlys. |

---

## 2. Board comparison

| | PYNQ (Z1 or Z2), XC7Z020-1 | Atlys, XC6SLX45-3 |
|---|---|---|
| Logic | 53k LUT, 220 DSP, 140 BRAM36 (~4.9 Mb) | 27k LUT, 58 DSP, 116 BRAM18 (~2.1 Mb) |
| CPU | Dual Cortex-A9 @ 650 MHz | none |
| DRAM | 512 MB DDR3, 16-bit (PS only) | 128 MB DDR2, 16-bit |
| HDMI | 1 in + 1 out, TMDS direct to fabric | 2 in + 2 out |
| 1080p60 I/O | out of spec at `-1`, often works | further out of spec. 720p is the realistic limit. |
| Ethernet | GbE PHY on PS MIO pins → PS GEM only | GbE PHY wired to fabric |
| Open toolchain | openXC7 | none (ISE 14.7 only) |

The Atlys is the one board that could run with no processor at all, because
its PHY is wired to the fabric. But it fails on I/O speed, logic size and
toolchain. **Recommendation: PYNQ.**

### Which PYNQ do you have?

Both PYNQ boards use the same FPGA: **XC7Z020-1CLG400C**. "XC7Z7020" is
presumably this part; no such part number exists. To tell them apart:

| | PYNQ-Z1 (Digilent) | PYNQ-Z2 (TUL) |
|---|---|---|
| Raspberry Pi 40-pin header | no | **yes** |
| Audio | one 3.5 mm jack (mono PWM out) + onboard mic | **two 3.5 mm jacks** (ADAU1761 codec: HP out + line/mic in) |
| Silkscreen / logo | "PYNQ-Z1", Digilent | "PYNQ-Z2", TUL |

For this project the differences are small: HDMI pin constraints, the analog
audio codec (not needed, since HDMI audio is digital), and possibly minor
PS/DDR init differences.

---

## 3. Lossless compression

### Why compress at all

| Stream | Data rate |
|---|---|
| 1080p60 RGB 8-bit (4:4:4) | 2.99 Gb/s |
| 1080p30 RGB 8-bit | 1.49 Gb/s |
| GbE payload (bare-metal GEM, large frames) | ~0.9–0.95 Gb/s |
| 2-ch 48 kHz 24-bit PCM | 2.3 Mb/s |

To fit, lossless 1080p60 needs a sustained ratio of about **3.2:1**, and
lossless 1080p30 needs about **1.6:1**. Chroma subsampling (4:2:2/4:2:0) is
itself lossy, so this plan keeps full RGB 4:4:4.

### Typical lossless ratios, and what fits

| Content | Typical JPEG-LS ratio | 1080p60 lossless | 1080p30 lossless |
|---|---|---|---|
| Desktop, UI, slides, text, terminals | 4:1 to 20:1+ | ✔ usually | ✔ |
| Games / rendered graphics | ~2.5:1 to 4:1 | borderline | ✔ |
| Camera, film, noisy content | ~2:1 to 2.5:1 | ✘ | ✔ usually |

No lossless codec can guarantee a fixed ratio. Noise can't be compressed. So
the design must decide what happens when a frame is over budget. All three
policies below will be implemented, selectable at runtime:

1. **Strict lossless, variable frame rate (default).** Every frame sent is
   bit-exact. A frame that would exceed the budget is dropped entirely.
   Timestamps still let the receiver keep A/V sync. 512 MB of DDR (about 4 s
   at line rate) absorbs short bursts, so only *sustained* overload drops
   frames.
2. **Near-lossless with a hard error bound.** JPEG-LS `NEAR=n` guarantees
   that every sample is within ±n of the original (n = 1–3). This is much
   stronger than MJPEG, whose errors have no bound. The encoder switches to
   it per frame only when lossless would exceed the budget, and each frame is
   flagged so the receiver knows which frames were exact.
3. **Lossless at a fixed lower rate** (e.g. 1080p30: send every other frame).

### Why JPEG-LS

| Codec | Lossless | Hardware fit at ~370 Msample/s | Ratio | Open / unencumbered | Verdict |
|---|---|---|---|---|---|
| **JPEG-LS (LOCO-I)** | ✔ (+ bounded near-lossless) | **Good**: small context model, no multipliers, column tiles parallelise it | good | ISO standard; patents expired; CharLS (BSD) and ffmpeg decode it | **Chosen** |
| PNG / "MPNG" | ✔ | Poor: DEFLATE's LZ77 match search at this rate is expensive | worse than JPEG-LS on photographic content | ✔ | Not chosen (sorry!) |
| QOI | ✔ | Easy | noticeably worse | ✔ | Fallback / bring-up codec |
| Lossless JPEG (T.81 predictive) | ✔ | Easy | ~10–20% worse than JPEG-LS | ✔ | Fallback |
| FFV1 | ✔ | Hard: range coder is serial | best of the open codecs | ✔ | Use on the **host** for archival |
| JPEG XS, VESA DSC | ✘ ("visually lossless") | Good | n/a | patent/licence encumbered | Rejected |

Existing open RTL to study (check licences before reusing any code):
WangXuan95/FPGA-JPEG-LS-encoder (GPL-3.0; lossless + NEAR), WangXuan95/UH-JLS
(high-throughput lossless, ~4.5 px/clk at 75 MHz on Zynq-7020 for natural
images), and hpcn-uam/LOCO-ANS-HW-coder (a related design that targets
PYNQ).

### Getting the throughput: column tiles

JPEG-LS is serial within a single image. To parallelise without a frame
buffer, each line is split into **K vertical tiles** (e.g. K = 4, each 480 px
wide). Each tile is encoded as an independent, standard JPEG-LS image (RGB,
line-interleaved). One encoder per tile receives 1/K of the pixels, so with
K = 4 each encoder needs about 31 Mpixel/s (93 Msample/s for RGB). This is
comfortable at 100–150 MHz. The receiver decodes the tiles and stitches them
back into a frame. Cost: a small ratio loss at tile edges (< ~1%).

A reversible colour transform (e.g. the JPEG-LS/HP "mrgb" transforms) can
improve the ratio by roughly 5–15% if the decoder supports it. Evaluate this
in Phase 6.

### Host side: no second lossy step

The receiver tool decodes with CharLS and stitches the tiles. It then either:
- displays the frames (raw frames piped to mpv/ffplay),
- records **losslessly**: raw JPEG-LS tiles as captured, or remuxed to
  FFV1 + FLAC/PCM in MKV (lossless to lossless, so no generation loss), or
- transcodes to H.265 only if you explicitly ask for small lossy files. That
  is then the *only* lossy step.

---

## 4. Use of the Zynq PS

### Why the PS can't be removed entirely
- **Ethernet:** the GbE PHY (RGMII) is wired to PS MIO pins 16–27. The
  fabric cannot drive MIO pins, so the only way to Ethernet is through the
  PS GEM.
- **DDR3:** wired only to the PS DDR controller. The fabric reaches it
  through the AXI HP ports, which only work after the PS has initialised
  DDR.
- **Boot:** a Zynq's fabric cannot configure itself from flash or SD. The PS
  BootROM loads a first-stage loader, which loads the bitstream. (JTAG works
  without the PS, but only with a host attached.)
- A PS-free design would need an external GbE PHY on the Pmod/Arduino
  headers, no DDR, and JTAG loading at every power-up. That isn't practical,
  so it's rejected.

### What the PS does instead (minimal, no OS)

```
power-on → BootROM → U-Boot SPL (boot.bin)
             runs vendored ps7_init: MIO, PLLs, clocks, DDR3
           → loads bitstream from SD into the PL (PCAP)
           → loads and jumps to the bare-metal "pump" (a few hundred lines of C)
```

- **The pump:** initialises GEM0 and the PHY (MDIO), owns the GEM descriptor
  rings, and converts "block ready" events from the fabric into Ethernet
  frames. The fabric writes payloads *with headers already formed* (Ethernet
  + IPv4 + UDP + our header) straight into DDR ring buffers. The pump only
  posts pointers to the GEM, using zero-copy and checksum offload. It also
  answers ARP/ICMP and handles a small UDP control port.
- **Research option: CPU fully parked.** The fabric would drive GEM
  registers and descriptors directly through `S_AXI_GP0`, and the ARM would
  sleep (WFE) after boot. This needs confirmation in UG585 that PL masters
  can reach the IOP register space and that GEM DMA works with descriptors
  written by the PL. If both hold, the pump shrinks to "init and sleep".
- **Bring-up blob:** `vendor/ps7_init/pynq-z1/ps7_init_gpl.c`, a
  Vivado-generated PYNQ-Z1 PS init file taken from flokli/pynq, MIT-style
  licence. Provenance and caveats are in `vendor/ps7_init/README.md`. It is
  unverified on hardware, and the upstream README warns that a few lines may
  come from another board.
- **PL designs must instantiate `PS7`** and use or keep `FCLKCLK`, or the PS
  can lock up during PL configuration (reported by both openXC7-on-Zynq
  write-ups).

---

## 5. Architecture

```
             ┌──────────────────────── PL (fabric) ─────────────────────────┐
HDMI IN ──►  │ EDID ROM (I²C slave) + HPD                                    │
             │ MMCM clock recovery; ISERDESE2 + IDELAYE2 per lane;           │
             │ bit/word align; lane deskew                                   │
             │        │ 10-bit symbols ×3                                    │
             │        ├──────────► OSERDESE2 ─────────────────────────────► HDMI OUT
             │        │   symbol-level repeater (bit-exact, incl. audio)     │
             │        ▼                                                      │
             │ TMDS / TERC4 decode → pixels + timing | data-island packets   │
             │        │                                       │              │
             │ tile splitter (K cols)              BCH ECC, packet parser    │
             │        │                            ACR/ASP/InfoFrames → PCM  │
             │ K × JPEG-LS encoders (lossless / NEAR n)       │              │
             │        │  ◄── rate controller (frame budget,   │              │
             │        │       drop / near-lossless policy)    │              │
             │ shared 90 kHz PTS counter ─────────────────────┤              │
             │        ▼                                       ▼              │
             │ packetiser: Eth/IP/UDP + stream hdr formed in hardware        │
             │        ▼                                                      │
             │ AXI writer → S_AXI_HP0 → DDR ring (≈ seconds of buffering)    │
             │ "block ready" FIFO / IRQ ──────────────┐                      │
             └────────────────────────────────────────┼──────────────────────┘
             ┌──────── PS: bare-metal pump, no OS ─────▼─────────────────────┐
             │ GEM0 descriptor rings ← pointers into DDR ring (zero-copy)    │
             │ ARP/ICMP, UDP control port (mode, policy, NEAR, EDID, stats)  │
             └─────────────────────────────── GEM0 ─► RGMII PHY ─► GbE ──────┘

Host: receiver tool (Rust or C + CharLS) → reassemble tiles → display / lossless
record (JPEG-LS raw, or FFV1 + FLAC in MKV) / optional H.265.
```

Key design decisions:
1. **Pass through at the symbol level.** HDMI out is bit-exact and has a few
   clocks of latency. Capture can never break passthrough.
2. **Compress inline, column-tiled.** No frame buffer before the encoders.
   DDR is used only as the network smoothing buffer.
3. **Form packets in hardware.** The CPU never touches payload bytes.
4. **Keep EDID under our control.** Advertise ≤1080p60, RGB 8-bit only (no
   YCbCr, no deep colour), LPCM 2-ch 32/44.1/48 kHz. Proxying the downstream
   monitor's EDID (filtered) is a later option.
5. **Timestamp in hardware.** One PTS counter for video and audio.

### Transport
There is no standard RTP payload format for JPEG-LS, so we use a simple
documented UDP protocol (`docs/protocol.md`, to be written). Each packet
carries: stream type (video tile / audio / control), frame number, tile
index, fragment offset/length, PTS, flags (lossless / NEAR n /
end-of-tile), and CRC. Jumbo frames are used if the network allows. A lost
packet invalidates that tile for that frame. Optional extension: NACK-based
retransmission served from the DDR ring.

### Out of scope: HDCP
HDCP-protected sources will refuse to output or will send encrypted TMDS.
This design does not implement or circumvent HDCP. Use sources without HDCP.

---

## 6. Toolchain

| Function | Tool |
|---|---|
| Synthesis | Yosys (`synth_xilinx -arch xc7`) |
| Place & route | nextpnr-xilinx (openXC7), prjxray-db for xc7z020clg400-1 |
| Bitstream | Project X-Ray `fasm2frames` / `xc7frames2bit` |
| Simulation | Verilator + cocotb (Icarus as fallback); Python reference model using CharLS for bit-exact comparison |
| HDL | Verilog / Yosys-compatible SystemVerilog subset |
| JTAG | openFPGALoader (onboard FTDI); OpenOCD for bare-metal debugging |
| Boot | U-Boot SPL (`xilinx_zynq_virt` + PYNQ device tree, as in flokli/pynq) with the vendored ps7_init |
| Bare-metal pump | `arm-none-eabi-gcc`, no vendor BSP (registers per UG585) |
| Host | Rust or C receiver + CharLS; ffmpeg/mpv for display and remux |

Gaps to settle in Phase 0: openXC7 support and routing at 742.5 MHz for
`ISERDESE2`, `OSERDESE2`, `IDELAYE2`/`IDELAYCTRL`, `BUFIO`/`BUFR`,
`MMCME2_ADV`, `PS7` (HP and GP ports, IRQ_F2P) and `TMDS_33` I/O. Timing
analysis is less mature, so keep generous margins and check on hardware
(IDELAY eye scans, error counters). Use no vendor IP: every block is RTL.

---

## 7. Phased plan

Each phase ends with a demonstrable result. Every RTL block is simulated with
cocotb before it goes on hardware.

### Phase 0: Platform and boot chain
- Identify the board (Z1 or Z2, see §2).
- Build openXC7. Load a blinky over JTAG with openFPGALoader. Then build a
  blinky with `PS7` instantiated.
- Build U-Boot SPL with the vendored ps7_init. Boot from SD. Run a DDR memory
  test. Cross-check the init tables against the schematic and UG585.
- SPL loads the bitstream from SD and jumps to a bare-metal "hello" over UART.
- Bare-metal GEM bring-up: send UDP test packets from DDR at line rate, and
  measure throughput on the host.
- SERDES/IDELAY/MMCM spike at 742.5 MHz.
- **Exit:** scripted, reproducible build from source to SD image, with no
  Vivado. ≥ 900 Mb/s UDP from the board.

### Phase 1: HDMI output
- TMDS encoder, OSERDES, timing generator, test pattern: 720p60, then 1080p60.
- Data-island generator (ASP, ACR, InfoFrames) with a test tone.
- **Exit:** 1080p60 colour bars + 1 kHz tone on a real display.

### Phase 2: HDMI input
- EDID emulation on DDC, HPD control.
- MMCM clock recovery, IDELAY eye-centring (auto-calibration and periodic
  re-centring), bit slip, lane deskew.
- TMDS decode, mode detection, error counters.
- **Exit:** zero-error lock at 720p60 and **1080p60** over hours. Record the
  eye margins. ← *Go/no-go for 1080p60.*

### Phase 3: Passthrough
- Symbol-level repeater. Clean handling of loss of lock and mode changes.
- **Exit:** PC → monitor mirrored at 1080p60 with audio. Survives hot-plug.

### Phase 4: Data-island and audio decode
- TERC4, BCH ECC, packet parsing (ACR → sample rate, ASP → PCM, AVI/Audio
  InfoFrames). Audio FIFO with PTS.
- **Exit:** captured PCM is bit-identical to a known source signal.

### Phase 5: Capture path, uncompressed
- Hardware packetiser → DDR ring → pump → GEM, for video and audio streams.
- Write `docs/protocol.md`. Host receiver v1 (raw frames + PCM, A/V sync via
  PTS).
- Raw at reduced rate: e.g. 1080p at ~15 fps, or a 2× downscale at 60 fps.
- **Exit:** end-to-end, bit-exact A/V on the host (checked against a test
  pattern with a known CRC).

### Phase 6: Lossless JPEG-LS
- JPEG-LS encoder core: regular + run mode, context modelling, Golomb
  coding, NEAR parameter. Verify bit-exact against CharLS on a corpus of
  frames (screen captures, games, camera footage, noise).
- K-tile splitter, K parallel encoders, output merger.
- Rate controller implementing the three policies in §3.
- Host receiver v2: CharLS decode, tile stitching, lossless recording
  (raw / FFV1 MKV), display.
- Evaluate a reversible colour transform. Measure real ratios on your
  content.
- **Exit:** lossless 1080p60 for desktop content. Documented behaviour for
  natural content under each policy. Every received "lossless" frame verified
  bit-exact.

### Phase 7: Polish
- Control CLI (mode, policy, NEAR, EDID profile, stats). Robustness to
  unplug and mode changes, and network loss. Latency measurement. Docs.

### Stretch / research
- Fabric-driven GEM with the CPU parked (§4).
- NACK retransmission from the DDR ring.
- Proxying the downstream EDID.

---

## 8. Rough resource budget (7020)

| Block | LUT (est.) | BRAM36 | DSP |
|---|---|---|---|
| HDMI RX + align + EDID | 2–3k | 1–2 | 0 |
| HDMI TX / repeater | 1k | 0 | 0 |
| Data island decode + audio | 2k | 2 | 0 |
| K = 4 JPEG-LS encoders (RGB) + tiler/merger | 12–25k | 10–20 | 0–8 |
| Rate control, packetiser, AXI writer, regs | 3–5k | 8–16 | 0 |
| **Total** | **~20–36k of 53k** | **~21–40 of 140** | **few** |

These are estimates, but everything should fit with margin.

---

## 9. Risks

| Risk | Impact | Mitigation |
|---|---|---|
| 1080p60 TMDS beyond the `-1` I/O spec | No 1080p60 | Phase 2 go/no-go. Fallback to 1080p30 or 720p60. |
| openXC7 gaps (SERDES/IDELAY/MMCM/PS7, timing) | Toolchain blocker | Phase 0 spike first. Keep RTL vendor-neutral. |
| Vendored ps7_init has wrong lines / is Z1-only | Boot or DDR instability | Memtest. Cross-check against UG585 and the schematic. Last resort: regenerate once with free Vivado and vendor the output. |
| Natural content doesn't fit losslessly at 60 fps | Dropped frames or near-lossless frames | Inherent to GbE. Policies in §3. Measure on real content. |
| JPEG-LS encoder throughput / timing | Fewer fps | Increase K (more tiles). Simplify the run-mode logic. |
| Bare-metal GEM driver effort | Schedule | Small and well documented (UG585). U-Boot's `zynq_gem` driver is a reference. |
| HDCP sources | No video | Documented limitation. |

---

## 10. Open questions

1. Z1 or Z2? (§2 has the visual check.)
2. Which frame-drop policy should be the default: strict lossless VFR, bounded
   near-lossless, or lossless 30 fps?
3. What content do you mostly expect: desktop/screen, games, or camera/film?
   This determines whether lossless 1080p60 is the normal case.
4. Is a custom UDP protocol + our own receiver tool acceptable? (There is no
   standard RTP payload format for JPEG-LS.)
