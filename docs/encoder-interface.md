# PL → PS H.264 encoder interface (Phase 7) — DRAFT

**Status: DRAFT, PS side only.** This is the proposal the PS code (`sw/pump/venc.c`,
`venc_pl.c`, `venc_regs.h`) is written against and host-tested through a HAL
(`struct venc_hal`, `sw/pump/test/pumphost.c`). The PL side (NAL writer, index FIFO,
register block, frame sequencer around `rtl/h264/h264_core.v`) is implemented later by
another task, which may change details here; keep `venc_regs.h` and this file in step.
Not run on the board. Style and conventions follow
[capture-interface.md](capture-interface.md); core ports are
[h264-core.md](h264-core.md) §4.3–4.4.

The PL writes each encoded frame's slice NAL into a DDR ring through an `S_AXI_HP` port and
tells the PS about each finished frame through an index FIFO read over `M_AXI_GP0`. The PS
reads the index, runs the rate control, writes the QP for the next frame, and hands the NAL
bytes to the TS multiplexer (with AUD, SPS/PPS added by the PS). The ARM reads only the
index words and the compressed NAL bytes, never pixel data.

## Division of work

| PL | PS |
|---|---|
| frame-rate selection, colour conversion, input frame buffers, frame drops when both input buffers are full | — |
| frame sequencer: IDR cadence (`IDR_INTERVAL`), `frame_num`, `idr_pic_id`, slice type, ref/rec buffer ping-pong, latching `NEXT_QP` at each frame start, IDR after an aborted frame or a `FORCE_IDR` | rate control: `NEXT_QP` from the reported bit counts |
| core → NAL writer → ring (slice NAL incl. start code, emulation prevention) | AUD before every access unit, SPS/PPS before every IDR (`h264hdr.c`) |
| per-frame index entry: offset, length, PTS, type, QP, status words | MPEG-TS mux (PES, PTS, RAI), network |

Why the sequencer is in the PL: the encoder runs back to back, so a frame often starts
before the PS has seen the previous one's index entry. With `frame_num`/`idr_pic_id` and
the IDR cadence in the PL, the bitstream stays valid whatever the PS's latency; the PS
only steers the QP (one or two frames late, which the rate control accounts for: frames
in flight) and can ask for an IDR. The index entry reports what was actually used.

## Clocks and buses
- Registers on FCLK0 (100 MHz) like the capture engine; the core runs on its own clock
  (Phase 6b group-average target ≈ 72 MHz); the register block synchronises the latched
  fields and the index FIFO across.
- NAL writes: AXI3 64-bit on an HP port (HP0 shared with the audio capture engine, or HP1:
  the PL's choice; the reference store uses its own HP ports). AWCACHE/AWPROT as in the
  capture engine (AWPROT bit 1 = 0: secure, else DECERR).
- IRQF2P[1] → GIC SPI 62, level, while the index FIFO is non-empty (optional; pump polls).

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
| 0x04 | VERSION | RO | [15:0] interface version (1 = this draft), [23:16] log2 index depth (5: 32 entries) |
| 0x08 | CTRL | RW | [0] enable, [1] IRQ enable, [8] soft reset (write 1; reads 1 while busy), [19:16] AWCACHE (3), [22:20] AWPROT (bit 21 always 0). Reset 0x00030000 |
| 0x0C | STATUS | RO | [0] active, [1] reset busy, [2] AXI error (sticky until reset), [3] IRQ line, [4] **busy**: a frame is being encoded (its QP is latched), [5] NAL writer waiting for ring space, [31:16] index entries waiting |
| 0x10 | RING_BASE | RW | byte address, 4 KiB aligned. Reset 0x0B000000 |
| 0x14 | RING_SIZE | RW | bytes, power of two, ≥ 1 MiB. Reset 0x01000000 (16 MiB) |
| 0x18 | RD_PTR | RW | bytes released by the PS (free-running, [2:0] = 0) |
| 0x1C | WR_PTR | RO | end of the last committed frame (free-running, 8-byte aligned) |
| 0x20 | NEXT | RW | [5:0] QP for the next frame to start (latched at its start), [8] FORCE_IDR: the next frame is an IDR (cleared by the PL when an IDR starts) |
| 0x24 | IDR_INTERVAL | RW | [15:0] frames per IDR period (1 = all intra). The PL counts frames since the last IDR of any cause |
| 0x28 | SIZE | RO | [15:0] displayed width, [31:16] height (pixels; coded size = rounded up to 16). 0 = no input |
| 0x2C | WD_LIMIT | RW | core watchdog: max cycles without MB progress (h264-core.md §4.4); 0 = off |
| 0x30 | IDX_OFFSET | RO | head entry: ring byte offset of the NAL's first byte (8-byte aligned) |
| 0x34 | IDX_LEN | RO | head entry: NAL bytes, start code included |
| 0x38 | IDX_PTS_LO | RO | head entry: PTS[31:0] |
| 0x3C | IDX_INFO | RO | head entry: [0] PTS[32], [1] IDR, [2] error: aborted by the watchdog or an internal error (`err_framing`/`err_overflow`), the NAL is unusable, [3] AXI write error in its bytes, [13:8] QP used, [19:16] frame_num, [31:24] input frames dropped before this one (saturating 255) |
| 0x40 | IDX_ID | RO | head entry: [15:0] idr_pic_id, [31] entry valid |
| 0x44 | IDX_BITS | RO | head entry: core status `bits` (slice bits) |
| 0x48 | IDX_CYCLES | RO | head entry: core clock cycles from start to done |
| 0x4C | IDX_MBCYC | RO | head entry: [15:0] `max_mb_cycles` (saturating) |
| 0x50 | IDX_COUNTS | RO | head entry: [15:0] `intra_count`, [31:16] `skip_count` |
| 0x54 | IDX_POP | WO | any write: remove the head entry |
| 0x58 | FRAMES | RO | frames committed (index entries pushed) |
| 0x5C | DROP_IN | RO | input frames dropped (both input buffers full) |
| 0x60 | ABORTS | RO | frames aborted by the watchdog |
| 0x64 | AXI_ERR | RO | NAL write responses that were not OKAY |
| 0x68 | FILL | RO | bytes allocated in the ring and not released |
| 0x6C | PTS_LO | RO | current 90 kHz PTS [31:0] (the shared counter that stamps audio blocks and frames); latches bit 32 |
| 0x70 | PTS_HI | RO | [0] PTS bit 32 as of the last PTS_LO read |

Counters are 32-bit, wrap, and are cleared by the soft reset.

The entry's PTS is the shared 90 kHz counter (the audio blocks' clock) at the frame's first
active pixel; with frame-rate selection, consecutive entries differ by one or two source
frame periods, more after dropped input frames (`dropped` says how many).

## Ring and flow control
- One frame's NAL bytes are contiguous in ring order from `RING_BASE + (count & (RING_SIZE
  − 1))`, wrapping at the end; each frame starts 8-byte aligned (the gap after a frame's last
  byte up to the next multiple of 8 is not written). Entry n+1's offset = entry n's offset +
  round_up(len, 8) (mod size).
- The PS releases in order: `RD_PTR += round_up(len, 8)` per entry it has finished with,
  including error entries.
- **No drops at the NAL writer:** when the ring has no room for the next 64-bit beat, the
  writer holds `nal_ready` low; the core stalls (h264-core.md §4.3: S3, then S2, S1, the
  input), and if that lasts, the input stage drops whole input frames (DROP_IN), which the
  stream already tolerates. The ring must hold at least two maximum frames: with the rate
  control's frame cap (4× the per-frame budget, ≤ 4 MB at 240 Mb/s, 30 fps) 16 MiB does.
- The ring is written behind the CPU caches: the PS invalidates a frame's lines before
  reading them.

## Index FIFO
- One entry per frame, pushed after the HP write responses for all of the frame's bytes
  have arrived. Depth 32.
- Reading: STATUS[31:16] > 0 (or IDX_ID[31]) → read IDX_OFFSET … IDX_COUNTS (no side
  effects, any order, repeatable) → write IDX_POP.
- An entry with IDX_INFO[2] (error) or [3] (AXI error) carries no usable NAL; its bytes (any
  length, possibly 0) are still released in order. After an error entry the PL makes the
  next frame an IDR (the reference is incomplete).

## Control sequences
- **Start:** CTRL = 0; RING_BASE, RING_SIZE, IDR_INTERVAL, WD_LIMIT; NEXT = qp | FORCE_IDR;
  CTRL = RESET; poll STATUS[1] until 0; CTRL = EN (| IRQ_EN). The first frame after enable
  is an IDR with `idr_pic_id` 0. The PS's release count starts at 0.
- **Per frame (PS):** for each index entry: update the rate control with (IDR, QP, bits,
  PTS delta), write NEXT for the next frame to start (the frame after the one in progress
  when STATUS[4] = 1), queue the NAL for the mux, release after packetization.
- **Stop:** CTRL = 0: the frame in progress is finished (or aborted after WD_LIMIT) and its
  entry pushed; then the PL stops taking input frames.
- **Reset:** clears pointers, the index FIFO and the counters; not CTRL's enable/IRQ/cache
  bits, RING_BASE/SIZE, NEXT, IDR_INTERVAL, WD_LIMIT.

## PS side (implemented, host-tested)
- `sw/pump/venc_regs.h`: this register map; `venc_pl.c`: the HAL on these registers
  (target only; compiles, not run).
- `sw/pump/venc.c`: index → rate control (`rc.c`) → NEXT; access units to the mux with
  SPS/PPS before IDRs; error entries skipped and released in order.
- The mux clock in mode A must be the PL's 90 kHz counter: pump requires `source=pl` (the
  audio capture engine locks the ARM timer to it). Open for the PL task: with no audio at
  all the lock has nothing to follow; pump should then lock to PTS_LO/HI here (or the
  capture engine's PTS registers) instead.

## Open points for the PL task
- HP port for the NAL writer (HP0 shared or HP1).
- Whether the frame sequencer sits in the register block or the input feeder.
- The exact error flags (`err_framing`, `err_overflow`, watchdog) and their recovery.
