# FPGA HDMI Video Mirror: Feasibility & Plan

Goal: HDMI in → HDMI out (passthrough with audio). In parallel, capture the
video and audio **losslessly, for any content** (desktop sessions, games, old
home movies) and get it to a PC. Use open-source toolchains wherever possible,
and use the Zynq's ARM cores as little as possible.

Status: **plan only. Nothing implemented yet**, except the vendored PS init
data in `vendor/ps7_init/`.

Revision history:
- **Rev 2:** MJPEG replaced by lossless JPEG-LS. No Linux.
- **Rev 3:** Board confirmed as **PYNQ-Z1**. "Lossless for any content" is a
  hard requirement, so Gigabit Ethernet alone is no longer enough. Added a
  USB 3.0 capture link (§4).

---

## 1. Short answers

| Question | Answer |
|---|---|
| Which board? | **PYNQ-Z1** (Zynq XC7Z020-1CLG400C). The Atlys is not viable (§2). |
| 1080p60 passthrough? | **Probably.** 1.485 Gb/s per TMDS lane is above the datasheet limit for the `-1` HR I/O, but it often works. Phase 2 is a go/no-go test. |
| 4K30? | **No.** It needs 2.97 Gb/s per lane, and the 7020 has no transceivers. |
| Audio? | **Yes.** Passthrough is bit-exact. Captured audio is decoded to PCM and sent losslessly. |
| H.264/H.265 on the board? | **No**, and not needed: the plan is lossless. |
| Lossless for any content over GbE? | **No.** Lossless 1080p60 needs about 3.2:1 compression to fit GbE, and film or game content gives about 2–2.5:1. |
| A faster interface? | **None on the stock Z1:** GbE is the fastest built-in link (§4). The fix is **a USB 3.0 bridge (FTDI FT601) on a small adapter board** on the Z1's PL headers. It gives about 2–2.8 Gb/s, and with JPEG-LS that is lossless 1080p60 for any real content. The alternative is a different board with an FMC connector, where an off-the-shelf FT601 module just plugs in (§4). |
| Avoid the Zynq processor? | **Mostly.** It is needed for boot, DDR and Ethernet. No Linux; a small bare-metal loop only (§5). On the USB 3.0 path the CPU isn't involved at all after boot. |
| Without proprietary tools? | **Yes, for the fabric:** openXC7. The PS init data is a vendored one-time blob. |

---

## 2. Board comparison

| | **PYNQ-Z1**, XC7Z020-1 | Atlys, XC6SLX45-3 |
|---|---|---|
| Logic | 53k LUT, 220 DSP, 140 BRAM36 | 27k LUT, 58 DSP, 116 BRAM18 |
| CPU | Dual Cortex-A9 @ 650 MHz | none |
| DRAM | 512 MB DDR3, 16-bit (PS only) | 128 MB DDR2, 16-bit |
| HDMI | 1 in + 1 out, TMDS direct to fabric | 2 in + 2 out |
| 1080p60 I/O | out of spec at `-1`, often works | 720p realistic |
| Ethernet | GbE PHY on PS MIO → PS GEM only | GbE PHY wired to fabric |
| Spare PL I/O | 2 Pmods (16) + chipKIT/Arduino shield (~49), LVCMOS33 | 1 Pmod + VHDC |
| Open toolchain | openXC7 | none (ISE only) |

**Board: PYNQ-Z1** (the built-in microphone identifies it). The vendored
`vendor/ps7_init/pynq-z1/` init file is for exactly this board.

---

## 3. Lossless compression (JPEG-LS)

### Data rates

| Stream | Rate |
|---|---|
| 1080p60 RGB 8-bit 4:4:4 (active pixels) | 2.99 Gb/s (373 MB/s) |
| 1080p30 RGB 8-bit | 1.49 Gb/s |
| 2-ch 48 kHz 24-bit PCM | 2.3 Mb/s |

Chroma subsampling is lossy, so the design keeps full RGB 4:4:4 throughout.

### Typical JPEG-LS ratios and what each link can carry losslessly at 1080p60

| Content | Typical ratio | GbE (~0.93 Gb/s, needs ≥3.2:1) | FT601 @ 66 MHz (~2.0 Gb/s, needs ≥1.5:1) | FT601 @ 100 MHz (~2.8 Gb/s, needs ≥1.1:1) |
|---|---|---|---|---|
| Desktop / UI / text | 4:1 to 20:1+ | ✔ | ✔ | ✔ |
| Games / rendered | ~2.5:1 to 4:1 | borderline | ✔ | ✔ |
| Film, camera, home movies (grain, tape noise) | ~2:1 to 2.5:1 | ✘ | ✔ usually | ✔ |
| Pathological (white noise, broken signal) | ~1:1 | ✘ | ✘ | borderline |

Old home movies played back at 1080p are usually SD video scaled up. Scaling
makes the picture smoother, which helps compression. Heavy tape noise or film
grain works against it.

### Policy when a frame doesn't fit
With the USB 3.0 link, a frame should practically never exceed the budget.
512 MB of DDR (more than 1.5 s at full raw rate) also absorbs bursts. As a
safety net, these policies stay selectable:
1. **Strict lossless (default):** if the DDR buffer would overflow, drop
   whole frames, flag the gap, and keep timestamps intact.
2. **Bounded near-lossless:** JPEG-LS `NEAR=n`, every sample within ±n,
   flagged per frame.

The GbE stream (for previewing on the network) will use these policies
routinely. The USB 3.0 recording should never need them.

### Why JPEG-LS
- Lossless, with an optional bounded near-lossless mode.
- No multipliers, and it fits in hardware.
- ISO standard with expired patents. CharLS (BSD) and ffmpeg can decode it.
- Alternatives considered: PNG/"MPNG" (DEFLATE is expensive at this rate and
  compresses photos worse), QOI and lossless JPEG (worse ratios), FFV1 (best
  ratio but hard in hardware: use it on the host for archiving), JPEG XS and
  DSC (not lossless, and encumbered by patents/licensing).

Open RTL to study (check licences before reusing any code):
WangXuan95/FPGA-JPEG-LS-encoder (GPL-3.0), WangXuan95/UH-JLS, and
hpcn-uam/LOCO-ANS-HW-coder.

### Throughput: column tiles
Each line is split into **K vertical tiles** (K = 4 → 480 px wide). Each tile
is encoded as an independent, standard JPEG-LS image (RGB, line-interleaved).
With K = 4, each encoder handles about 31 Mpixel/s. No frame buffer is needed.
The receiver stitches the tiles back together. Cost: less than ~1% ratio loss
at tile edges.

### Host side: no second lossy step
The receiver tool decodes with CharLS and stitches the tiles. It then
displays, or records losslessly: raw JPEG-LS as captured, or remuxed to
FFV1 + FLAC/PCM in MKV. A lossy H.265 copy is made only if you ask for one.

---

## 4. Capture link: getting beyond Gigabit Ethernet

### What the stock PYNQ-Z1 offers

| Interface | Usable rate | Notes |
|---|---|---|
| **GbE (PS GEM)** | ~0.93 Gb/s | Fastest built-in link. Not enough for "any content". |
| USB 2.0 host (PS USB0, ULPI) | < 0.48 Gb/s | Slower, and it's a host port. |
| microSD (PS SDIO) | ~0.2 Gb/s | Zynq-7000 SD tops out at High Speed (25 MB/s). |
| FTDI USB-UART/JTAG | negligible | |
| HDMI out | 4.5 Gb/s | Already the bit-exact passthrough. See the last option below. |

There are no multi-gigabit transceivers, so PCIe, 10GbE, 2.5GbE (SGMII),
native USB 3.0 and Thunderbolt are all impossible directly from the 7020. Any
link faster than GbE has to be a **parallel bus** from the PL headers to an
external bridge chip.

### Options

| Option | Rate | Effort | Lossless for any content? | Open-source fit |
|---|---|---|---|---|
| **A. FT601 USB 3.0 bridge on a custom Z1 adapter board** *(recommended)* | ~2.0 Gb/s at 66 MHz, ~2.8 Gb/s at 100 MHz | Design a small 2-layer PCB: FT601Q + crystal + USB 3.0 Micro-B/Type-C connector, plugged into the shield and Pmod headers | ✔ at 100 MHz; ✔ for almost everything at 66 MHz | FT601 needs no firmware. Host side: open Linux driver (lambdaconcept/ft60x_driver) or ft60x-rs via libusb. FTDI's own D3XX library is closed: avoid it. |
| B. FT600 (16-bit) on an adapter | ~1.1–1.4 Gb/s | Same, fewer pins | ✘ for film/grain | same |
| C. Second GbE PHY on a Pmod/shield adapter (RGMII from the PL), bonded with the onboard GbE | ~1.9 Gb/s | Adapter PCB + a PL Ethernet MAC + 2 NICs or a switch on the host | ✘ for the worst case | ✔ (e.g. verilog-ethernet) |
| D. Different board: Artix-7 board with an FMC connector (e.g. Nexys Video, XC7A200T) + FTDI's UMFT601X-B FMC module | ~2.8 Gb/s | No PCB design. It's a purchase plus a port to a pure-PL design (LiteDRAM for DDR3; that board's GbE PHY is wired to the PL) | ✔ | ✔ openXC7 supports Artix-7. **No processor at all.** |
| E. Off-the-shelf PC capture card fed from the mirror's HDMI out | full rate | None for the capture path | ✔ only if the card captures **RGB 4:4:4** (most capture cards are 4:2:2 or compressed) | Depends on the card's drivers |

**Recommendation: Option A on the PYNQ-Z1, keeping GbE for previewing on the
network.**
- The FT601 provides a 32-bit synchronous FIFO bus: 32 data + 4 byte-enable
  + ~8 control pins + clock, about 45 single-ended pins. The Z1 has about 65
  spare PL I/O at 3.3 V across the shield and Pmods. *To verify from the
  PYNQ-Z1 schematic:* whether the shield and Pmod pins have 200 Ω series
  protection resistors (common on Digilent boards). If they do, 100 MHz is
  unlikely. Start at 66 MHz, or remove or bypass the resistors (they're
  footprints on the board).
- Measured FT601 throughput in published projects ranges from ~230 MB/s
  (with a generic AXI bridge) to ~350–364 MB/s with streaming-optimised
  designs. Budget conservatively, and let DDR absorb bursts.
- The cable runs straight to the recording PC (≤ 3 m), not a network. The
  PC can re-share the stream if needed.
- Option D is the clean alternative if you'd rather buy than build a PCB. It
  also fully satisfies "no processor". The HDMI, JPEG-LS and audio RTL carry
  over almost unchanged, since it's the same 7-series fabric.

---

## 5. Use of the Zynq PS (unchanged in principle)

- **Why it can't be removed:** the GbE PHY (MIO 16–27), the DDR3 and the
  SD/flash boot path are all wired to the PS. The PL can't configure itself
  from flash.
- **Boot:** BootROM → U-Boot SPL with the vendored
  `vendor/ps7_init/pynq-z1/ps7_init_gpl.c` (MIO, PLLs, clocks, DDR3) → load
  the bitstream from SD into the PL → jump to the bare-metal pump.
- **Bare-metal pump (GbE preview only):** owns the GEM0 descriptor rings and
  posts pointers to Eth/IP/UDP packets that the fabric has already built in
  DDR. It also handles ARP/ICMP and a UDP control port. It never touches
  payload bytes.
- **USB 3.0 path:** the fabric reads from the DDR ring through an HP port
  and drives the FT601 bus directly. **The CPU plays no part.**
- **Research option:** the fabric drives the GEM through `S_AXI_GP0` and the
  CPU is parked after boot. (Check UG585 to confirm PL masters can reach the
  IOP registers.)
- PL designs must instantiate `PS7` and use or keep `FCLKCLK`.

---

## 6. Architecture

```
             ┌──────────────────────── PL (fabric) ─────────────────────────┐
HDMI IN ──►  │ EDID ROM + HPD; MMCM clock recovery; ISERDES/IDELAY; align    │
             │        │ 10-bit symbols ×3                                    │
             │        ├──────────► OSERDES ──────────────────────────────► HDMI OUT
             │        │  symbol-level repeater (bit-exact, incl. audio)      │
             │        ▼                                                      │
             │ TMDS / TERC4 decode → pixels + timing | data-island packets   │
             │        │                                       │              │
             │ K-tile splitter                     BCH, parser → PCM         │
             │ K × JPEG-LS encoders (lossless / NEAR n)       │              │
             │        │  ◄── rate control (buffer level, policy)              │
             │ shared 90 kHz PTS counter ─────────────────────┤              │
             │        ▼                                       ▼              │
             │ stream framer (video tiles + audio + PTS, per docs/protocol)  │
             │        ▼                                                      │
             │ AXI writer → S_AXI_HP0 → DDR ring (512 MB)                    │
             │        │                                                      │
             │        ├─► AXI reader → FT601 FIFO controller ─────► USB 3.0 ──► recording PC
             │        │       (primary: lossless, any content)              │
             │        └─► UDP packet builder → DDR → GEM (via pump) ───► GbE ──► network preview
             └───────────────────────────────────────────────────────────────┘
```

Both outputs carry the same container format. Only the transport framing
differs (a USB bulk stream vs. UDP datagrams).

Key decisions:
1. Bit-exact symbol-level passthrough, independent of capture.
2. Inline, column-tiled JPEG-LS. DDR is used only for buffering.
3. USB 3.0 is the lossless recording path; GbE is the network preview.
4. EDID advertises ≤1080p60, RGB 8-bit, LPCM 2-ch.
5. One hardware PTS counter drives A/V sync.

### Transport / container (`docs/protocol.md`, to be written)
Packets/records carry: stream type (video tile / audio / control), frame
number, tile index, length, PTS, flags (lossless / NEAR n / dropped-frame
marker), and CRC.
- **Over USB:** a continuous byte stream of these records, with sync words
  for resynchronisation.
- **Over UDP:** the same records, fragmented to the MTU.
- **On the host:** the receiver tool writes them as-is or remuxes them.

### Out of scope: HDCP
This design does not implement or circumvent HDCP. Use sources without HDCP.

---

## 7. Toolchain

| Function | Tool |
|---|---|
| Synthesis / P&R / bitstream | Yosys, nextpnr-xilinx (openXC7), Project X-Ray |
| Simulation | Verilator + cocotb; CharLS-based reference model |
| HDL | Verilog / Yosys-compatible SystemVerilog |
| JTAG / debug | openFPGALoader, OpenOCD |
| Boot | U-Boot SPL + vendored ps7_init |
| Bare-metal pump | `arm-none-eabi-gcc`, no vendor BSP |
| Adapter PCB | KiCad |
| Host | Rust (or C) receiver: FT60x via the open driver or libusb, UDP, CharLS, ffmpeg/mpv |

Phase 0 must settle openXC7 support for `ISERDESE2`, `OSERDESE2`,
`IDELAYE2`, `BUFIO`/`BUFR`, `MMCME2_ADV`, `PS7` (HP/GP/IRQ) and `TMDS_33`
at 742.5 MHz.

---

## 8. Phased plan

### Phase 0: Platform and boot chain
- Build openXC7. JTAG blinky, then a blinky with `PS7` instantiated.
- U-Boot SPL with the vendored ps7_init. SD boot, DDR memtest, cross-check
  against UG585 and the schematic.
- SPL loads the bitstream and runs a bare-metal "hello" over UART.
- Bare-metal GEM: ≥ 900 Mb/s of UDP test packets.
- SERDES/IDELAY/MMCM spike at 742.5 MHz.
- Read the PYNQ-Z1 schematic: shield/Pmod series resistors and pin and bank
  mapping, to inform the adapter design.
- **Exit:** reproducible build from source to SD image, with no Vivado.

### Phase 1: HDMI output
Test pattern at 720p60, then 1080p60, plus data islands carrying a test tone.

### Phase 2: HDMI input
EDID/HPD, clock recovery, IDELAY eye-centring, alignment, deskew, decode,
error counters. **Go/no-go for 1080p60.**

### Phase 3: Passthrough
Symbol-level repeater, robust to unplugging and mode changes. Mirrored with
audio.

### Phase 4: Data-island and audio decode
TERC4/BCH/packet parsing, PCM with PTS. Bit-exact against a known source.

### Phase 5: Capture over GbE, uncompressed, reduced rate
Stream framer → DDR ring → pump → GEM. `docs/protocol.md`. Host receiver v1.
**Exit:** bit-exact A/V on the host at reduced rate.

### Phase 6: USB 3.0 link (can start in parallel from Phase 0)
- Design the KiCad adapter: FT601Q, 30 MHz crystal, USB connector, power,
  header pinout matched to the Z1 (66/100 MHz layout, length-matched data).
- Before the custom PCB arrives, prototype with an FT601 dev module wired
  by hand at low clock, to validate the protocol.
- FT601 245-FIFO controller in RTL, DDR ring reader, flow control.
- Host: open driver or libusb receiver integrated into the receiver tool.
- **Exit:** sustained throughput measured. Raw (uncompressed) reduced-rate
  capture bit-exact over USB.

### Phase 7: Lossless JPEG-LS
- Encoder core (regular + run mode, contexts, Golomb, NEAR), bit-exact
  against CharLS on a corpus: desktop, games, camera, film grain, VHS
  captures, noise.
- K-tile splitter/merger, rate control and policies.
- Receiver v2: decode, stitch, lossless record (raw / FFV1 MKV), display.
- **Exit:** 1080p60 lossless over USB 3.0 for the whole corpus (except
  pathological noise). The GbE preview works with bounded near-lossless
  fallback.

### Phase 8: Polish
Control CLI, robustness, latency measurement, docs.

### Stretch
CPU fully parked (fabric-driven GEM); port to an FMC board (Option D);
NACK retransmission on GbE; EDID proxying.

---

## 9. Rough resource budget (7020)

| Block | LUT (est.) | BRAM36 | DSP |
|---|---|---|---|
| HDMI RX + align + EDID | 2–3k | 1–2 | 0 |
| HDMI TX / repeater | 1k | 0 | 0 |
| Data island + audio | 2k | 2 | 0 |
| K = 4 JPEG-LS encoders + tiler/merger | 12–25k | 10–20 | 0–8 |
| Framer, rate control, AXI writer/readers | 3–5k | 8–16 | 0 |
| FT601 controller + FIFOs | 1k | 4–8 | 0 |
| UDP packet builder | 1–2k | 2–4 | 0 |
| **Total** | **~22–39k of 53k** | **~27–52 of 140** | **few** |

---

## 10. Risks

| Risk | Impact | Mitigation |
|---|---|---|
| 1080p60 TMDS beyond the `-1` I/O spec | No 1080p60 | Phase 2 go/no-go. Fallback to 1080p30 or 720p60. |
| openXC7 gaps | Toolchain blocker | Phase 0 spike. Vendor-neutral RTL. |
| Vendored ps7_init errors | Boot/DDR issues | Memtest. Cross-check against UG585. Regenerate once with Vivado as a last resort. |
| Series resistors / header signal integrity limit the FT601 clock | ~2.0 Gb/s instead of ~2.8 | 66 MHz mode still covers nearly all content. Bypass the resistors. Fall back to Option D. |
| FT601 host throughput with the open driver | Lower ceiling | Measure early (Phase 6). Large bulk transfers. The DDR buffer helps. |
| Custom PCB effort | Schedule | Simple 2-layer board. Prototype with a dev module first. |
| Pathological content (pure noise) | Dropped frames | Inherent to any link slower than raw 3 Gb/s. Flagged, never silent. |
| HDCP sources | No video | Documented limitation. |

---

## 11. Open questions

1. **Link choice:** design the FT601 adapter for the PYNQ-Z1 (Option A,
   recommended), or buy an FMC-equipped Artix-7 board plus an FT601 module
   (Option D: no PCB, no processor at all)?
2. Recording PC OS? (The open FT60x driver is Linux. Other OSes would use
   libusb.)
3. Is the custom UDP/USB record protocol plus our own receiver tool
   acceptable? (There's no standard transport for JPEG-LS.)
