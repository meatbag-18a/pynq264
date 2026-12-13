# Mode A front end, encoder half: results (draft for 07-results.md)

2026-12-12. Simulation and per-block synthesis only: nothing was placed, routed or run on
the board. Interface: [docs/encoder-interface.md](../../../encoder-interface.md) (version 2),
boundary to the video half: [docs/frontend-interface.md](../../../frontend-interface.md).

## What was built
| Module | Clock | What |
|---|---|---|
| `rtl/enc/enc_top.v` | both | the encoder half: everything below around `h264_core` (default parameters, unchanged) |
| `enc_regs.v`, `enc_regif.v` | FCLK0 | GP0 registers at 0x43C10000, frame slot to the video half (`frm_*` / `rel_*` / `fe_enable`), counters, FCLK0 side of the crossings; AXI slave with a two-clock read so the index RAM can sit behind it |
| `enc_seq.v` | core | sequencer: IDR decision, `frame_num`, `idr_pic_id`, QP latch, ping-pong, index entry, errors, soft reset with AXI drain |
| `enc_feeder.v` | core | MB-tiled input frame → `pix_*` (3 bursts of 16 beats per MB, two-beat buffer, abort drain) |
| `enc_axird.v` | core | request/data → AXI3 read bursts (reference refill; also inside the feeder) |
| `enc_axiwr.v` | core | request/data → AXI3 write bursts (reconstruction), strobe-less completion at a soft reset |
| `enc_nalwr.v` | core | NAL words → DDR ring (cap_audio's burst scheme), flow control against RD_PTR, oversize-frame guard |
| `enc_idxram.v` | both | index, 32 entries × 16 words, dual-clock RAMB18 |
| `enc_cdc.v` | both | `enc_sync` (2 flops), `enc_cdc_bus` (hold + toggle handshake) |
| `rtl/ps7/ps7_mode_a.v` | – | PS7 with GP0, HP0–3, IRQF2P[1:0]; GP0 split; audio capture engine as in `ps7_capture` |
| `rtl/top/mode_a_top.v` | – | `hdmi_rx_board` (CAPTURE = 2) + `ps7_mode_a` + `fe_video` + `enc_top` |

Decisions (implementation level):
- **HP ports:** HP0 audio ring (FCLK0, as before); HP1 input-frame writes (FCLK0, video
  half); HP2 on the core clock: NAL ring writes + reference refill reads; HP3 on the core
  clock: reconstruction writes + input-frame reads. Each stream has a channel set of its
  own, so there is no arbitration, no AXI ID routing, and a stalled stream cannot block
  another one (in particular the NAL writer and the reconstruction writer do not share a
  W channel: a core stalled on the ring could otherwise leave a reconstruction burst open
  in front of the NAL data).
- **DDR:** reference frames 0x0A800000 and 0x0AC00000 (4 MiB each), NAL ring 0x0B000000
  (16 MiB), input frames 0x0E000000 + i × 4 MiB (i = 0–2). Registers IN_BASE, REF_BASE;
  `sw/pump/netmem.h`, `sw/pump/README.md`.
- **Crossings:** configuration registers are copied by the sequencer during the soft reset;
  NEXT and RD_PTR through `enc_cdc_bus`; one frame at a time through a toggle handshake with
  the fields held in FCLK0; index pointers in Gray code; WR_PTR and the counters updated in
  FCLK0 at the frame acknowledge. No dual-clock FIFO in the data path (the AXI masters run
  on the core clock).
- **Soft reset:** the core is held in reset while the masters drain: read data discarded
  until every issued burst has returned, an open reconstruction burst completed with
  strobe-less beats, issued NAL bursts completed. A W beat that is already on the channel
  is kept until it is taken (the core's reset waits for it).
- **`fe_enable`** = (enable or a frame held by the encoder) and not resetting.
- **`dropped` in the index entry** counts `drop_pulse` since the previous flagged frame was
  taken, so a drop between a flagged frame's capture and its hand-over is counted on that
  frame instead of the next flagged one; the sum over the entries is exact.
- `hdmi_rx_board` gained `CAPTURE = 2` and `vid_avi` (fe1159d).

## Benches (`sim/enc/run.py`, cocotb + Icarus)
| Bench | Tests | Covers |
|---|---:|---|
| `feeder` | 4 | tile bytes → pix beats, sof / eol, random pix_ready and AXI stalls, ≤ 6 bursts outstanding, aborts with frozen R channel (drain, next frame exact), read error |
| `refstore` | 4 | reads of 1–64 beats with up to 4 requests open (data order, rd_last, burst split), writes, flush with reads outstanding and a half-sent write, error responses |
| `nalwr`, `nalwr_bram` | 6 each | frames of 0–700 bytes through an 8 KiB ring (wraps), flow control with a late PS (nothing overwritten), frame larger than the ring, close without nal_last, AXI error per frame, stop / clr with frozen B |
| `cdc` | 3 | `enc_cdc_bus` at three clock ratios: never a value the source did not have, in order, reaches the last value (RTL simulation: no metastability model) |
| `enc_stub` | 9 | `enc_top` on a behavioural core stand-in with a sequencer model: every register (reset values, RW, RO, aliasing, burst → SLVERR), Start / per-frame / Stop / Reset sequences of the interface document, IDR causes, QP latch, frame_num wrap, watchdog abort → error entry → IDR, index full (32) → input drops and their accounting, ring full (STATUS[5]), 24 soft resets at random points (also with frozen AXI responses and a hung core), AXI error on each of the four channels, bad frame sizes, frame larger than the ring, buffer release in every path |
| `enc_core` | 4 | `enc_top` with the real `h264_core`, see below |
| `core_ref` | 1 | `h264_core` stand-alone on `enc_core`'s frames: the same NALs |
| `pl` | 2 | real `fe_video` + `enc_top`: video on the tap → index, see below |

The PS model in these benches (`sim/enc/enctb.py`) does what `sw/pump/venc_pl.c` does
(start, enable with reset, get / pop / release, NEXT); the pump's C code itself was not run
against the simulated registers.

### End to end with the real core (`enc_core`)
`enc_top` with the real `h264_core` under Icarus; the bench writes source frames MB-tiled
into the DDR model and hands them over as the video half does; the PS model reads the index
and the ring. FCLK0 10 ns, core clock 13.954 ns, random stalls and latency on all four AXI
channels. Reference: the model encoder of the core benches (`sim/h264/models`), which the
stand-alone core is checked against in `sim/h264`.

| Test | Frames | Result |
|---|---|---|
| `e1_ip_64x48` | 4 × 3 MBs, 9 frames, IDR every 6 (IDR, 5 P, IDR, 2 P), pan, QP 20–38 changing every frame through NEXT | every NAL from the ring == the model's, byte for byte (387–1,122 bytes; 143–183 cycles/MB); index fields right; reconstruction in the DDR reference frame == the model's; **ffmpeg decodes SPS/PPS + the 9 NALs (6,352 bytes) silently to the reconstruction read from DDR** |
| `e2_qcif` | 176 × 144 (11 × 9 MBs), IDR + 2 P, moving object, QP 27, PTS above 2^32 | as above: 10,203 / 394 / 483 bytes, 86 and 89 of 99 MBs P_Skip, 123–130 cycles/MB; ffmpeg decode (11,105 bytes) == reconstruction |
| `e3_stall_abort` | 4 × 3 MBs, WD_LIMIT 3000: IDR, P, P, then a P picture whose reference reads are held back | the core's watchdog drops the frame after 3,242 cycles; no entry while reads are outstanding; then an error entry (4 NAL bytes, IDX_INFO[2]), ABORTS = 1, the next frame an IDR, then P; six buffers released in order; ffmpeg decodes the 5 good frames to the reconstruction |
| `e4_reset_queue` | 3 × 2 MBs: IDR, P; soft reset in the middle of the next P picture; Start; three frames queued at once, one more | AXI idle after the reset; after it IDR (idr_pic_id 0), P, P, P exact, back to back; both parts decode to the reconstruction |

`core_ref`: `h264_core` alone (the `sim/h264/test_core.py` harness: pixel beats from the
picture, `refmem.py` on the 4.2 channels) on the same 23 frames: **every slice NAL is
byte-identical to the one read from `enc_top`'s NAL ring.**

Runs: `enc_core` 4/4 (two runs: e1 + e2, then e3 + e4 after a bench fix in e3: the bench
held the reference reads for ever, so the entry, which waits for the open reads, never
came; the RTL was not changed), `core_ref` 1/1.

### Whole PL (`pl`)
TBD-PL

### Broken variants (`sim/enc/broken.py`)
19 deliberately broken variants (`ifdef ENC_BUG_*` in rtl/enc), each must fail its bench;
**all 19 are caught**:

| Variant | Bench | Broken |
|---|---|---|
| FEED_EOL, FEED_SWAP, FEED_FLUSH | feeder | pix_eol on every MB; halves of a beat swapped; abort without draining the read bursts |
| RD_LAST | refstore | rd_last on every burst |
| WR_FLUSH, WR_STRB | refstore | flush leaves the open burst unfinished; flush beats written with full strobes |
| NAL_SPACE, NAL_FDONE, NAL_128 | nalwr | no flow control against RD_PTR; f_done before the B responses; bursts crossing 128 bytes |
| CDC_LOSE | cdc | a change during a transfer is lost |
| SEQ_NOIDR, SEQ_FN, SEQ_PP, SEQ_QP | enc_stub | no IDR after a dropped frame; frame_num not 0 at an IDR; no ping-pong; QP taken at the previous frame's end |
| RST_NODRAIN, IDX_FULL | enc_stub | soft reset not waiting for the AXI masters; index pushed when full |
| REGS_POP, REL, FE_EN | enc_stub | IDX_POP on an empty index; no release of a frame that is not coded; fe_enable falling while the encoder holds a buffer |

(FE_EN was missed in the first run: the bench looked at fe_enable one clock too early; the
bench was fixed and the variant is caught.) Found by the benches in the real RTL while
writing it: a W beat on the reconstruction channel changed its strobes when the flush
began (now held until taken); `enc_cdc_bus` was cleared at the soft reset and then kept
the reset QP (the clear was removed); the reset counter in `enc_seq` started from X.

## Synthesis (yosys `synth_xilinx -flatten -abc9`, `rtl/top/blk_syn.sh`, no P&R)
| Block | LUT | FF | CARRY4 | LUT-RAM eq. | RAMB36 eq. | A5 sketch LUT / FF (+ allowance) |
|---|---:|---:|---:|---:|---:|---|
| `enc_feeder` (with its `enc_axird`) | 218 | 278 | 32 | 0 | 0 | 192 / 291 (+ 50) |
| `enc_axird` (reference reads) | 91 | 89 | 16 | 0 | 0 | 164 / 246 (+ 56) for both |
| `enc_axiwr` (reconstruction writes) | 102 | 88 | 19 | 0 | 0 | |
| `enc_nalwr` | 426 | 335 | 96 | 8 | 1.0 | 568 / 417 (+ 82), with the index RAM |
| `enc_regs` | 659 | 736 | 46 | 0 | 0 | 460 / 670 (+ 130) for both |
| `enc_seq` | 316 | 331 | 26 | 0 | 0 | |
| **`enc_top`** (`h264_core` as a black box) | **1,805** | **1,932** | 230 | 8 | **1.5** | 1,384 / 1,624 (+ 318) = 1,702; brief: ≈ 1,550 LUT, 1.5 RAMB36 |

- BRAM as budgeted (NAL data FIFO 512 × 64 = 1 RAMB36, index 512 × 32 = 1 RAMB18).
- LUTs are 6 % above the sketch sum with its allowance and 16 % above the ≈ 1,550 figure;
  the excess is in the registers and the sequencer (975 against 590): four 32-bit counters,
  the 33-entry read multiplexer, the 9-word index-entry multiplexer and the held frame
  fields. Not reduced yet (candidates: narrower FRAMES / ABORTS / AXI_ERR counters, the
  index words written from fewer sources).
- `mode_a_top` elaborates (`hierarchy -check`); it was **not** synthesised as a whole and
  `rtl/top/area.sh TOP=mode_a_top` (synth + nextpnr pack) was not run.
- Logic depth: not measured (`ltp` on the mapped netlist counts through the flip-flop
  cells and gave no usable figure). By construction the longest paths are 32-bit
  subtract-and-compare (ring space, `enc_nalwr`), registered on both sides; the AXI
  handshakes use registered valids, and READY / data paths to the PS7 pass at most one
  LUT level after a register, except RREADY of the reference reads (= the core's constant
  `rd_ready`) and the R data of both read channels, which go straight from the PS7 into the
  core's window cache write and the feeder's buffer.

## Not verified / open
- Nothing on the board: S_AXI_HP2 / HP3 on a fabric clock, four HP ports at once,
  IRQF2P[1], the AFI's behaviour with W beats leading AW and with strobe-less beats.
- No timing: neither synthesis of the whole top nor P&R; no clock constraints written
  (`rtl/top/pynq_z1_mode_a.xdc` lists the domains and crossings).
- Metastability: the crossings are checked by construction and in RTL simulation only.
- The hard reset (`rst`, from the MMCM lock) does not drain AXI; it is for configuration
  time only. If only one of the two domains is hard-reset, a soft reset is needed.
- 1080p-size frames were not simulated in `enc_top` (largest: 176 × 144); the feeder was
  run at 120 MBs wide and 68 MBs high separately.
- `hdmi_rx_board` in front of the tap is not in the whole-PL bench.
- `rtl/enc/syn/h264_core_bb.v` is a copy of the core's port list and must follow it.
