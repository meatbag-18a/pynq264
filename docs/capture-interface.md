# PL → PS capture interface (Phase 5)

The PL writes captured data into a DDR ring through `S_AXI_HP0` and tells the PS (bare-metal
`sw/pump`) about each completed block through an index FIFO read over `M_AXI_GP0`. This
document is the contract between `rtl/ps7/cap_audio.v` (F1) and `sw/pump` (F2/F3). C
definitions: `sw/pump/capture_regs.h`. Version 1 (VERSION[15:0] = 1).

## Clocks and buses
- One clock: FCLK0 (90.91 MHz = IO PLL / 11, set by the pump at boot, `sw/pump/main.c` `fclk0_init`; 100 MHz after ps7_init alone). M_AXI_GP0 registers, the S_AXI_HP0 master and
  the audio FIFO's read side all run on it.
- S_AXI_HP0: AXI3, 64-bit (AFI default: ps7_init writes no AFI register), INCR bursts of
  1-16 beats, AWID/WID 0, AWCACHE from CTRL (default 3), AWPROT secure (bit 1 forced 0:
  `TZ_DDR_RAM` = 0, non-secure writes get DECERR; measured, `docs/phases/05-results.md`).
- IRQF2P[0] → GIC SPI ID 61, level, active high (optional; pump polls first).

## Address map (M_AXI_GP0)
| Base | Block |
|---|---|
| 0x40000000 | Gate A registers (`ps7_regs.v`: ID "VMIR", VERSION, SCRATCH, LEDS, FCLK counter, INPUTS); aliases over the rest of the GP0 window. Not in the mode A build (below) |
| 0x43C00000 | capture engine (this document); aliases every 256 bytes up to 0x43C00FFF |
| 0x43C01000 | probe top only: `hp0_probe` (HP0 pattern writer, HP0 owner, synthetic audio source) |

Single-beat 32-bit accesses only (volatile `uint32_t`; no LDM/STM, no 64-bit). Never touch the
PL bus before ps7_init, the bitstream and ps7_post_config (`docs/board/pynq-z1.md`).

## Registers (offsets from 0x43C00000)
| Off | Name | Access | Content |
|---|---|---|---|
| 0x00 | MAGIC | RO | 0x56434150 "VCAP" |
| 0x04 | VERSION | RO | [15:0] interface version (1), [23:16] log2 index depth (9: 512 entries) |
| 0x08 | CTRL | RW | [0] enable, [1] IRQ enable, [8] soft reset (write 1; reads 1 while busy), [19:16] AWCACHE (3), [22:20] AWPROT (bit 21 always 0). Reset 0x00030000 |
| 0x0C | STATUS | RO | [0] active (enabled, not in reset), [1] reset busy, [2] AXI error (sticky until reset), [3] IRQ line, [31:16] index entries waiting |
| 0x10 | RING_BASE | RW | byte address, 4 KiB aligned ([11:0] read 0). Reset 0x0A000000 |
| 0x14 | RING_SIZE | RW | bytes, power of two, >= 4 KiB. Reset 0x00100000 (1 MiB) |
| 0x18 | RD_PTR | RW | bytes released by the PS (free-running, [2:0] = 0) |
| 0x1C | WR_PTR | RO | end of the last committed block (free-running) |
| 0x20 | IDX_OFFSET | RO | head entry: ring byte offset of the block's header word |
| 0x24 | IDX_INFO | RO | head entry: [15:0] length in 64-bit words incl. the header, [23:16] blocks the PL dropped before this one (saturating 255), [24] discontinuity, [25] write error, [31] entry valid |
| 0x28 | IDX_HDR_LO | RO | head entry: header word [31:0] = PTS[31:0] |
| 0x2C | IDX_HDR_HI | RO | head entry: header word [63:32] (below) |
| 0x30 | IDX_POP | WO | any write: remove the head entry (ignored when empty) |
| 0x34 | DROP_RING | RO | blocks dropped because the ring had no room |
| 0x38 | DROP_IDX | RO | blocks dropped because the index FIFO (or the PL's pending queue) was full: the overflow counter |
| 0x3C | SKIP_WORDS | RO | words skipped outside a block (before the first header, beyond a block's maximum size) |
| 0x40 | BLOCKS | RO | index entries pushed |
| 0x44 | AXI_ERR | RO | HP0 write responses that were not OKAY |
| 0x48 | FILL | RO | bytes allocated in the ring and not released (allocated − RD_PTR) |
| 0x4C | IN_WORDS | RO | stream words taken from the audio FIFO (also while disabled: discarded) |
| 0x50 | PTS_LO | RO | current 90 kHz PTS [31:0] (the PTS that stamps the audio blocks and, later, video frames; sysclk-based, synchronised into FCLK0, 4-5 clocks late). Reading it latches bit 32 |
| 0x54 | PTS_HI | RO | [0] PTS bit 32 as of the last PTS_LO read: read LO then HI for a consistent 33-bit value. Use for PCR: the PL clock, not the ARM timer. 0 in the probe top |
| 0x58 | HDMI_ST | RO (W: clear) | bring-up status of the HDMI side (below); any write clears [17]. 0x58-0x64 read 0 unless the design is built with `STATUS_GP0 = 1` (mode A) |
| 0x5C | HDMI_MODE | RO | [12:0] active width, [27:16] active height (mode detector) |
| 0x60 | HDMI_TOTAL | RO | [12:0] total width, [27:16] total height |
| 0x64 | HDMI_CLK | RO | [17:0] TMDS clock in kHz (RX clock supervisor) |

Counters are 32-bit, wrap, and are cleared by the soft reset (and FCLK reset).

### Header word (aud_fifo format; IDX_HDR_HI = bits 63:32)
`[63]` 1, `[62:56]` block sequence number (wraps at 128), `[55:40]` samples the audio FIFO
dropped since the previous header (saturating), `[38]` discontinuity (audio FIFO drops or RX
reset before this block), `[37]` first sample has the IEC 60958 B flag, `[35:33]` fs code
(CEA-861 SF), `[32:0]` 90 kHz PTS of the block's first sample.

### Sample word
`[63]` 0, `[58:48]` decoder flags (`hdmi_island_dec` aud_flags: [0] B, [1] V L, [2] U L, [3] C L, [4] parity error L, [5] V R, [6] U R, [7] C R, [8] parity error R, [9] flat, [10] uncorrectable ECC), `[47:24]` R,
`[23:0]` L (24-bit). A block has 1-192 samples (192 = one channel-status block, 4 ms at 48 kHz).

## Ring and flow control
- The ring holds the stream words in order (header, samples, next header, ...), each as 8
  little-endian bytes at `RING_BASE + (count & (RING_SIZE − 1))`, wrapping at the end. A
  block may wrap; there is no padding.
- Pointers are free-running byte counts mod 2^32. Entries come in ring order and are
  contiguous: entry n+1's offset = entry n's offset + 8 × length (mod size). Dropped blocks
  take no space.
- The PS releases data in order: `RD_PTR += 8 × length` of each entry it has finished with
  (a later release covering several entries is fine). The PL never writes over unreleased
  data: at each block header it accepts the whole block only if FILL + (193 + 2) × 8 bytes
  fits in RING_SIZE, otherwise it drops the whole block (DROP_RING). Likewise when the index
  has no room (DROP_IDX). The next accepted block's entry has `dropped` = blocks lost and
  `disc` = 1.
- The PL never stalls the audio decoder or the repeater: it takes words from the audio FIFO
  as fast as HP0 accepts them (a 64-word data FIFO absorbs HP0 stalls); if HP0 stalls for
  long, the audio FIFO drops samples itself and says so in the next header.
- Writing RD_PTR beyond WR_PTR makes FILL huge: everything is dropped until it is corrected.
- The data is written behind the CPU caches. Invalidate the block's lines (or map the ring
  non-cacheable) before reading it. GEM DMA reads DDR directly.

## Index FIFO
- One entry per completed block, pushed only after the HP0 write responses for all of the
  block's beats have arrived, so its data is in DDR when the PS sees it.
- A block completes at the next header, after 192 samples, or when capture is disabled (the
  open block is then committed with the samples so far; its length tells).
- Depth 512 entries (2 s of 48 kHz blocks).
- Reading: STATUS[31:16] > 0 (or IDX_INFO[31]) → read IDX_OFFSET, IDX_INFO, IDX_HDR_LO,
  IDX_HDR_HI (no side effects, any order, repeatable) → write IDX_POP. Explicit pop (not
  auto-pop on read) so that debugger reads (AHB-AP) and retries are harmless.
- `disc` (IDX_INFO[24]) is set on the first block after enable/soft reset, after dropped
  blocks and after skipped words. `err` (IDX_INFO[25]) is set on every block that overlaps a
  burst with a non-OKAY response (the data there may be stale).

## Control sequences
- **Start:** CTRL = 0; RING_BASE, RING_SIZE; CTRL = RESET; poll STATUS[1] until 0 (it waits for
  outstanding HP0 writes, normally < 1 µs); CTRL = EN (| IRQ_EN). The PS's own release
  count starts at 0 (RD_PTR and WR_PTR are 0 after the reset).
- **Stop:** CTRL = 0. The open block is committed; entries stay readable.
- **Reset** clears pointers, the index FIFO, the data FIFO and all counters; it does not
  change CTRL's enable/IRQ/AWCACHE/AWPROT or RING_BASE/SIZE. Change RING_BASE/SIZE only while
  disabled, followed by a reset.
- **IRQ:** with CTRL[1], IRQF2P[0] is high while the index is non-empty (level). Pop entries
  until STATUS[31:16] = 0 before acknowledging at the GIC.

### HDMI_ST (bring-up status words, `hdmi_rx_board` `STATUS_GP0 = 1`)
Lock, mode and error flags for a build without the JTAG status chains
(`rtl/hdmi/hdmi_gp0_status.v`; closure plan A5). Independent of the capture engine's state
(readable while it is disabled). `[0]` RX clock class valid, `[1]` RX MMCM locked, `[2]`
IDELAYCTRL ready, `[3]` lanes deskewed (symbols valid, repeater on), `[4]` data islands seen
(HDMI), `[5]` HDMI OUT hot-plug level, `[6]` HPD driven to the source, `[7]` interlaced,
`[10:8]` lane alignment locked (lanes 0-2), `[11]` vsync polarity, `[12]` hsync polarity,
`[14:13]` RX clock class, `[15]` DRP error (bits 15:0 are bits 55:40 of the USER1 JTAG
status), `[16]` invalid TMDS symbols in the last full second (what LED3 blinks on), `[17]`
an invalid symbol since the last clear (BTN1, an RX reset, or a write to HDMI_ST; the eye
scan after a (re)lock sets it, so clear it once the link is up), `[18]` sysclk MMCM locked
(200 MHz and the encoder clock), `[31:24]` layout version 1 (0: no status words).
Each bit is synchronised into FCLK0 on its own, so a field can be read torn while it
changes: read twice. The audio sample rate is not here: every block header carries it.
Reading on the board: pump's `status` reply (`mirrorctl status`) appends `hdmi_st=<hex>
hdmi_mode=WxH hdmi_total=WxH hdmi_khz=N` (also in its periodic console report); without
software, `jtag/bringup.sh hdmist [clear]` reads and decodes the four words over the ARM
DAP (`hdmi_st` in `jtag/regs.tcl`).

## Mode A build (`DEBUG = 0`)
The bring-up tops (`hdmi_capture_top`, …) build `hdmi_rx_board` with `DEBUG = 1`: everything
above. Mode A (`rtl/top/`) builds it with `DEBUG = 0` (`ps7_capture` DEBUG 0, `cap_audio`
STATS 0), which leaves out what only bring-up tools read; `sw/pump` reads none of it:
- **0x34-0x4C read 0:** DROP_RING, DROP_IDX, SKIP_WORDS, BLOCKS, AXI_ERR, FILL, IN_WORDS (the
  counters are not built). Per-block drops and discontinuities still come with each index
  entry (IDX_INFO, header word), STATUS[2] still flags an AXI error.
- **No Gate A registers:** nothing at 0x40000000; the capture engine takes the whole GP0
  window (it aliases every 256 bytes, so 0x40000000 reads its MAGIC). Still only
  0x43C00000 + offset is the contract.
- **No JTAG:** neither BSCANE2 USER1 (`sw/jtag/hdmi_status.py`) nor USER2
  (`sw/jtag/audcap.py`); `jtag/capture.tcl`'s statistics line reads 0.
- **Bring-up status instead:** `STATUS_GP0 = 1` adds HDMI_ST, HDMI_MODE, HDMI_TOTAL and
  HDMI_CLK (0x58-0x64, above): lock, mode and error flags.
All other registers, the ring, the index and the stream format are the same.

## Probe top extras (`ps7_hp0_probe_top`, 0x43C01000)
For running pump's capture path without HDMI: CTRL (0x04) [1] = HP0 owned by the capture
engine, [2] = synthetic source on, [7:4] AWCACHE for the probe (write 3); TS_RATE (0x28)
FCLK0 clocks per word (reset 1894 ≈ 48 kHz at 90.91 MHz); TS_BLK (0x2C) [7:0] samples per block, [31:16] PTS
step. Synthetic stream: header seq from 0, PTS from 0 in steps of TS_BLK[31:16], fs code 2,
B = 1, disc on the first block; samples L = running count from 0, R = ~L, flags 0. The
source restarts from 0 each time it is switched on; it waits (never drops) when the engine
does not take a word. Full register list: `rtl/ps7/hp0_probe.v`.
