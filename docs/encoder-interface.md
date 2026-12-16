# PL → PS H.264 encoder interface (Phase 7)

**Status: implemented on both sides, in simulation only.** PS: `sw/pump/venc.c`,
`venc_pl.c`, `venc_regs.h`, host-tested through a HAL (`struct venc_hal`,
`sw/pump/test/pumphost.c`). PL: `rtl/enc/` (`enc_top`: register block `enc_regs`, sequencer
`enc_seq`, NAL writer `enc_nalwr`, feeder, reference-store masters), benches in `sim/enc/`
(results: docs/phases/data/enc/encoder-half.md). Interface version 2 = the first draft
(version 1, PS side only) with the changes listed at the end. Not run on the board. Style
and conventions follow [capture-interface.md](capture-interface.md); core ports are
[h264-core.md](h264-core.md) §4.3–4.4; the boundary to the video half of the front end is
[frontend-interface.md](frontend-interface.md).

The PL writes each encoded frame's slice NAL into a DDR ring through an `S_AXI_HP` port and
tells the PS about each finished frame through an index FIFO read over `M_AXI_GP0`. The PS
reads the index, runs the rate control, writes the QP for the next frame, and hands the NAL
bytes to the TS multiplexer (with AUD, SPS/PPS added by the PS). The ARM reads only the
index words and the compressed NAL bytes, never pixel data.

## Division of work

| PL | PS |
|---|---|
| frame-rate selection, colour conversion, three input frame buffers, frame drops when all of them are in use (the video half, `rtl/fe`) | — |
| frame sequencer: IDR cadence (`IDR_INTERVAL`), `frame_num`, `idr_pic_id`, slice type, ref/rec buffer ping-pong, latching `NEXT_QP` at each frame start, IDR after an aborted frame or a `FORCE_IDR` | rate control: `NEXT_QP` from the reported bit counts |
| core → NAL writer → ring (slice NAL incl. start code, emulation prevention) | AUD before every access unit, SPS/PPS before every IDR (`h264hdr.c`) |
| per-frame index entry: offset, length, PTS, type, QP, status words | MPEG-TS mux (PES, PTS, RAI), network |

Why the sequencer is in the PL: the encoder runs back to back, so a frame often starts
before the PS has seen the previous one's index entry. With `frame_num`/`idr_pic_id` and
the IDR cadence in the PL, the bitstream stays valid whatever the PS's latency; the PS
only steers the QP (one or two frames late, which the rate control accounts for: frames
in flight) and can ask for an IDR. The index entry reports what was actually used.

## Clocks and buses
- Registers on FCLK0 (90.91 MHz, set by the pump; `sw/pump/clk.h` FCLK0_HZ) like the capture engine; the core, the sequencer and all
  four of the encoder's AXI masters run on the core clock (`clk_core`, 71.67 MHz). Crossings
  (`rtl/enc/enc_cdc.v`, `enc_regs.v`, `enc_seq.v`):
  - RING_BASE, RING_SIZE, IN_BASE, REF_BASE, IDR_INTERVAL, WD_LIMIT are **taken over at the
    soft reset** (the sequencer copies them while STATUS[1] is set): write them before the
    reset, as the Start sequence does; a later write has no effect until the next reset;
  - NEXT and RD_PTR follow into the core clock whole, about 6 clocks after the write;
  - one input frame at a time is handed to the sequencer (toggle handshake, fields held);
  - the index is a dual-clock RAM with Gray-coded pointers; WR_PTR and the counters are
    updated in FCLK0 when the sequencer acknowledges a frame.
- HP ports (all AXI3, 64-bit, 8-byte beats, INCR, ID 0; each stream has its own channel
  set, so nothing is arbitrated):

  | port | clock | write channels | read channels |
  |---|---|---|---|
  | S_AXI_HP0 | FCLK0 | audio ring (capture engine) | – |
  | S_AXI_HP1 | FCLK0 | input frames (video half) | – |
  | S_AXI_HP2 | core | **NAL ring** | reference refill |
  | S_AXI_HP3 | core | reconstruction | input frames (MB feeder) |

  Bursts are at most 16 beats and never cross a 128-byte boundary (hence never 4 KiB).
  AxCACHE / AxPROT of HP1–3 come from CTRL (AxPROT bit 1 = 0: secure, else DECERR, as in the
  capture engine).
- IRQF2P[1] → GIC SPI 62, level, while the index FIFO is non-empty and CTRL[1] is set
  (optional; pump polls).

## DDR address plan
| Range | Use | Register (reset value) |
|---|---|---|
| 0x0A000000–0x0A0FFFFF | audio ring, 1 MiB | capture engine RING_BASE |
| 0x0A800000–0x0ABFFFFF | reference frame 0, 4 MiB | REF_BASE (0x0A800000) |
| 0x0AC00000–0x0AFFFFFF | reference frame 1, 4 MiB | REF_BASE + 4 MiB |
| 0x0B000000–0x0BFFFFFF | NAL ring, 16 MiB | RING_BASE, RING_SIZE |
| 0x0E000000–0x0EBFFFFF | input frames 0–2, 4 MiB each | IN_BASE (0x0E000000), stride 4 MiB |

The frame buffers are MB-tiled (384 bytes per MB; a 1920 × 1088 frame is 3,133,440 bytes)
and are written and read by the PL only: the CPU never maps or touches them. Constants in
`sw/pump/netmem.h`; the whole map in `sw/pump/README.md`.

## Address map
| Base | Block |
|---|---|
| 0x43C00000 | audio capture engine (capture-interface.md) |
| **0x43C10000** | **encoder (this document)**; aliases every 256 bytes up to 0x43C10FFF |

Single-beat 32-bit accesses only. Never touch GP0 before ps7_init, the bitstream and
post_config. pump reads MAGIC only after checking that the PL is configured and the level
shifters are on, as for the capture engine.

## Registers (offsets from 0x43C10000)
| Off | Name | Access | Content |
|---|---|---|---|
| 0x00 | MAGIC | RO | 0x56454E43 "VENC" |
| 0x04 | VERSION | RO | [15:0] interface version (2), [23:16] log2 index depth (5: 32 entries) |
| 0x08 | CTRL | RW | [0] enable, [1] IRQ enable, [8] soft reset (write 1; reads 1 while busy), [19:16] AxCACHE (3), [22:20] AxPROT (bit 21 always 0) of HP1–3. Reset 0x00030000 |
| 0x0C | STATUS | RO | [0] active (enabled and not resetting), [1] reset busy, [2] AXI error on any of the encoder's four channels (sticky until reset), [3] IRQ line, [4] **busy**: a frame is being encoded (its QP is latched), [5] NAL writer waiting for ring space, [21:16] index entries waiting |
| 0x10 | RING_BASE | RW | byte address, 4 KiB aligned ([11:0] read 0). Reset 0x0B000000. Taken at the soft reset |
| 0x14 | RING_SIZE | RW | bytes, power of two, ≥ 4 KiB (≥ two maximum frames, see below). Reset 0x01000000 (16 MiB). Taken at the soft reset |
| 0x18 | RD_PTR | RW | bytes released by the PS (free-running, [2:0] = 0); cleared by the soft reset, writes while it is busy are ignored |
| 0x1C | WR_PTR | RO | end of the last committed frame (free-running, 8-byte aligned) |
| 0x20 | NEXT | RW | [5:0] QP for the next frame to start (latched at its start; reset 26), [8] FORCE_IDR: write 1 to make the next frame to start an IDR; reads 1 until an IDR has started after the request (writing 0 does not withdraw it) |
| 0x24 | IDR_INTERVAL | RW | [15:0] frames per IDR period (1 = all intra, 0 = no periodic IDR). The PL counts frames since the last IDR of any cause. Reset 10. Taken at the soft reset |
| 0x28 | SIZE | RO | [15:0] displayed width, [31:16] height (pixels; coded size = rounded up to 16): the mode detector's active size, synchronised. 0 = no input seen yet (whether the input is locked *now* is HDMI_ST, capture-interface.md) |
| 0x2C | WD_LIMIT | RW | [23:0] core watchdog: max cycles without MB progress (h264-core.md §4.4); 0 = off. Taken at the soft reset |
| 0x30 | IDX_OFFSET | RO | head entry: ring byte offset of the NAL's first byte (8-byte aligned) |
| 0x34 | IDX_LEN | RO | head entry: NAL bytes, start code included |
| 0x38 | IDX_PTS_LO | RO | head entry: PTS[31:0] |
| 0x3C | IDX_INFO | RO | head entry: [0] PTS[32], [1] IDR, [2] error: the core dropped the frame (watchdog, `err_framing`), `err_overflow`, or the NAL did not fit the ring; the NAL is unusable, [3] AXI error response during the frame on any of the four channels (input read, reference read, reconstruction write, NAL write); the NAL is unusable, [13:8] QP used, [19:16] frame_num, [31:24] input frames dropped before this one (saturating 255; non-zero only on a frame the video half flags as the first after a drop) |
| 0x40 | IDX_ID | RO | head entry: [15:0] idr_pic_id, [31] entry valid |
| 0x44 | IDX_BITS | RO | head entry: core status `bits` (slice bits) |
| 0x48 | IDX_CYCLES | RO | head entry: core clock cycles from start to done |
| 0x4C | IDX_MBCYC | RO | head entry: [15:0] `max_mb_cycles` (saturating) |
| 0x50 | IDX_COUNTS | RO | head entry: [15:0] `intra_count`, [31:16] `skip_count` |
| 0x54 | IDX_POP | WO | any write: remove the head entry |
| 0x58 | FRAMES | RO | frames committed (index entries pushed) |
| 0x5C | DROP_IN | RO | input frames dropped by the video half (all three input buffers in use) |
| 0x60 | ABORTS | RO | frames committed with IDX_INFO[2] |
| 0x64 | AXI_ERR | RO | frames committed with IDX_INFO[3] |
| 0x68 | FILL | RO | WR_PTR − RD_PTR: committed bytes not released (the frame in progress is not counted) |
| 0x6C | PTS_LO | RO | current 90 kHz PTS [31:0] (the shared counter that stamps audio blocks and frames); latches bit 32 |
| 0x70 | PTS_HI | RO | [0] PTS bit 32 as of the last PTS_LO read |
| 0x74 | IN_BASE | RW | input frame buffers: buffer i at IN_BASE + i × 4 MiB, i = 0–2; 4 KiB aligned. Reset 0x0E000000. Change only while disabled; taken at the soft reset |
| 0x78 | REF_BASE | RW | reference frames at REF_BASE and REF_BASE + 4 MiB; 8 MiB aligned ([22:0] read 0). Reset 0x0A800000. Taken at the soft reset |
| 0x7C | FE_CFG | RW | video half configuration (frontend-interface.md `fe_cfg`): [0] output range full (1, reset) or limited, [1] encode every frame of 50/60 fps sources (0, reset: every second one), [3:2] input range override (0, reset, or 3: auto from the AVI InfoFrame; 1 full; 2 limited; RGB and YCbCr input). Change only while disabled |
| 0x80 | FE_STATUS | RO | [3:0] video half errors `fe_err` ([0] AXI write error, [1] FIFO overflow, [2] unsupported mode, [3] internal framing error; sticky until disable), [4] the encoder holds no input frame; of the last frame taken: [15:8] MBs wide, [23:16] MBs high, [31:24] its flags (frontend-interface.md `frm_flags`) |

Counters are 32-bit, wrap, and are cleared by the soft reset. Offsets from 0x84 read 0.

The entry's PTS is the shared 90 kHz counter (the audio blocks' clock) at the frame's first
active pixel; with frame-rate selection, consecutive entries differ by one or two source
frame periods, more after dropped input frames (`dropped` says how many).

## Ring and flow control
- One frame's NAL bytes are contiguous in ring order from `RING_BASE + (count & (RING_SIZE
  − 1))`, wrapping at the end; each frame starts 8-byte aligned (the gap after a frame's last
  byte up to the next multiple of 8 is written as zero bytes). Entry n+1's offset = entry
  n's offset + round_up(len, 8) (mod size).
- The PS releases in order: `RD_PTR += round_up(len, 8)` per entry it has finished with,
  including error entries.
- **No drops at the NAL writer:** a NAL word is taken only while the allocated and not yet
  released bytes are at most RING_SIZE − 64; otherwise the writer holds `nal_ready` low
  (STATUS[5]); the core stalls (h264-core.md §4.3: S3, then S2, S1, the input), and if that
  lasts, the video half drops whole input frames (DROP_IN), which the stream already
  tolerates. The ring must hold at least two maximum frames: with the rate control's frame
  cap (4× the per-frame budget, ≤ 4 MB at 240 Mb/s, 30 fps) 16 MiB does.
- A frame larger than the ring could never complete (its entry, which lets the PS release
  it, comes only at its end). The writer detects it (ring full and everything before this
  frame released), takes and drops the rest of the frame, and the entry carries IDX_INFO[2]
  with the bytes that were written (about RING_SIZE − 64).
- The ring is written behind the CPU caches: the PS invalidates a frame's lines before
  reading them.

## Index FIFO
- One entry per frame, pushed after the HP write responses for all of the frame's NAL
  bytes and reconstruction writes have arrived. Depth 32. While it is full the encoder
  waits with the finished frame (and the video half drops input frames).
- Reading: STATUS[21:16] > 0 (or IDX_ID[31]) → read IDX_OFFSET … IDX_COUNTS (no side
  effects, any order, repeatable; they read 0 when the index is empty) → write IDX_POP.
- An entry with IDX_INFO[2] (error) or [3] (AXI error) carries no usable NAL; its bytes (any
  length, possibly 0) are still released in order. After such an entry the PL makes the
  next frame an IDR (the reference is incomplete).
- A frame of 0 MBs in either direction or of more than 120 × 68 MBs (the video half does
  not hand such frames over) is released without being coded and without an entry; the
  next frame is an IDR.

## Frame sequencer (PL)
Per frame taken from the video half, in capture order:
- **IDR** if it is the first frame after a soft reset or after the encoder was disabled, if
  the video half flags it (`frm_flags[0]`: first after a mode change or a dropped frame), if
  FORCE_IDR is pending, if the previous frame had IDX_INFO[2] or [3], or if IDR_INTERVAL
  frames have been coded since the last IDR; otherwise a P picture.
- `frame_num` 0 for an IDR, else the previous frame's + 1 (mod 16); `idr_pic_id` counts the
  IDRs since the soft reset (0, 1, …, mod 65536; it continues over a disable / enable).
- QP = NEXT[5:0] when the frame starts; STATUS[4] is set from then until its entry is in
  the index.
- Reconstruction goes to one of the two reference frames, alternating every coded frame; a
  P picture reads the other one.
- The input buffer goes back to the video half when the frame's entry has been pushed (or
  when the frame is skipped or the reset takes it).

## Errors and recovery
| Event | Entry | Then |
|---|---|---|
| core watchdog (WD_LIMIT cycles without progress), `err_framing` | IDX_INFO[2], the bytes written so far (unterminated NAL) | ABORTS + 1; next frame IDR |
| `err_overflow` (core internal, should be impossible) | IDX_INFO[2], complete NAL | as above |
| NAL larger than the ring | IDX_INFO[2], truncated | as above |
| AXI error response (any encoder channel) | IDX_INFO[3] | AXI_ERR + 1, STATUS[2] until the soft reset; next frame IDR |
| video half errors | none (FE_STATUS[3:0]) | cleared by a disable; the frame after a lost one is flagged, hence an IDR |
| ring or index full | none | the encoder waits; input frames are dropped upstream (DROP_IN) |

The watchdog does not count clocks in which the core waits for the NAL writer or for
pixels, so a full ring is not a watchdog abort.

## Control sequences
- **Start:** CTRL = 0; RING_BASE, RING_SIZE, IN_BASE, REF_BASE, FE_CFG, IDR_INTERVAL,
  WD_LIMIT; NEXT = qp | FORCE_IDR; CTRL = RESET; poll STATUS[1] until 0; CTRL = EN
  (| IRQ_EN). The first frame after enable is an IDR with `idr_pic_id` 0. The PS's release
  count starts at 0.
- **Per frame (PS):** for each index entry: update the rate control with (IDR, QP, bits,
  PTS delta), write NEXT for the next frame to start (the frame after the one in progress
  when STATUS[4] = 1), queue the NAL for the mux, release after packetization.
- **Stop:** CTRL = 0: the frame in progress (and one already handed to the encoder) is
  finished, or aborted after WD_LIMIT, and its entry pushed; then the PL stops taking input
  frames and the video half is disabled (it stays enabled as long as the encoder holds an
  input buffer). Enabling again without a reset continues the pointers and `idr_pic_id`,
  starting with an IDR.
- **Reset** (CTRL[8], with or without the enable bit): aborts a frame in progress. The core
  is held in reset while the AXI masters complete or drain every burst they have issued
  (reads are discarded; an open reconstruction burst is completed with strobe-less beats;
  NAL bursts already issued are completed); STATUS[1] stays set until all of that is done,
  also when the core hangs. It clears the pointers (RD_PTR, WR_PTR), the index FIFO, the
  counters and STATUS[2], returns all input buffers to the video half, and takes over the
  configuration registers; it keeps CTRL's enable/IRQ/cache bits, RING_BASE/SIZE, IN_BASE,
  REF_BASE, FE_CFG, NEXT, IDR_INTERVAL, WD_LIMIT. If the enable bit is set the encoder
  runs again as soon as the reset is done.

## PS side (implemented, host-tested)
- `sw/pump/venc_regs.h`: this register map; `venc_pl.c`: the HAL on these registers
  (target only; compiles, not run).
- `sw/pump/venc.c`: index → rate control (`rc.c`) → NEXT; access units to the mux with
  SPS/PPS before IDRs; error entries skipped and released in order.
- The mux clock in mode A must be the PL's 90 kHz counter: pump requires `source=pl` (the
  audio capture engine locks the ARM timer to it). Without audio the lock follows the
  capture engine's PTS register (`CAP_PTS_LO/HI`, the same counter, read every 20 ms;
  `sw/pump/capture.c`), and the mux sends silence (docs/protocol.md "Silence").

## Changes against the first draft (interface version 1)
- VERSION = 2 (`ENC_IF_VERSION`).
- New registers: IN_BASE 0x74, REF_BASE 0x78, FE_CFG 0x7C, FE_STATUS 0x80.
- The configuration registers take effect at the soft reset (they cross into the core clock
  there).
- STATUS: entries in [21:16]; [2] covers all four encoder AXI channels.
- IDX_INFO[2] also covers a NAL larger than the ring; IDX_INFO[3] is any AXI error response
  during the frame, not only on NAL writes.
- AXI_ERR counts frames with IDX_INFO[3] (was: NAL write responses); ABORTS counts frames
  with IDX_INFO[2]; FILL = WR_PTR − RD_PTR (was: allocated − released, which includes the
  frame in progress).
- NEXT[8] is a request (write 1) with read-back; IDR_INTERVAL 0 = no periodic IDR.
- RING_SIZE may be as small as 4 KiB (for simulation); padding bytes are written as 0.
- Three input buffers (the draft said two).
- Settled open points: the NAL writer is on S_AXI_HP2's write channels (core clock, no
  crossing in the data path, not shared with the audio ring); the frame sequencer is its
  own block in the core clock (`enc_seq`), the frame slot towards the video half in the
  register block; error flags as in "Errors and recovery".

## Not verified
- Nothing here has run on the board. In particular the PS7's S_AXI_HP2 / HP3 on a fabric
  clock (71.67 MHz, not an FCLK), four HP ports active at once, and IRQF2P[1] are untested.
- The PTS clock lock on the capture engine's PTS register (no audio at all; see "PS side")
  is host-built only: not run on the board yet.
