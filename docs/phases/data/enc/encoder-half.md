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
stand-alone core is checked against in `sim/h264`. The model's motion search follows the
core instance's parameters (`ODD_MV`, `ME_RING`, `ME_COARSE`, read from `dut.core` /
`dut.enc.core` with `pseq.odd_of` / `pseq.coarse_of`, as `sim/h264/test_core.py` does;
`test_enc_core.me_of`), with one coarse-search state per `Seq`, i.e. per core reset. A
frame the core drops (e3) resets that state too (the one-cycle pipeline reset `prst` of
h264_core.v resets p_s1 and its p_coarse.v: gmv, vote, probe counters): the model starts a
new state there, and `core_ref` resets the stand-alone core before the frame after a drop
(the dump marks it, `after_drop`).

| Test | Frames | Result |
|---|---|---|
| `e1_ip_64x48` | 4 × 3 MBs, 9 frames, IDR every 6 (IDR, 5 P, IDR, 2 P), pan, QP 20–38 changing every frame through NEXT | every NAL from the ring == the model's, byte for byte (537–1,283 bytes; 143–181 cycles/MB); index fields right; reconstruction in the DDR reference frame == the model's; **ffmpeg decodes SPS/PPS + the 9 NALs (7,337 bytes) silently to the reconstruction read from DDR** |
| `e2_qcif` | 176 × 144 (11 × 9 MBs), IDR + 2 P, moving object, QP 27, PTS above 2^32 | as above: 10,203 / 394 / 483 bytes, 86 and 89 of 99 MBs P_Skip, 123–130 cycles/MB; ffmpeg decode (11,105 bytes) == reconstruction |
| `e3_stall_abort` | 4 × 3 MBs, WD_LIMIT 3000: IDR, P, P, then a P picture whose reference reads are held back | the core's watchdog drops the frame after 3,254 cycles; no entry while reads are outstanding; then an error entry (4 NAL bytes, IDX_INFO[2]), ABORTS = 1, the next frame an IDR, then P; six buffers released in order; ffmpeg decodes the 5 good frames to the reconstruction |
| `e4_reset_queue` | 3 × 2 MBs: IDR, P; soft reset in the middle of the next P picture; Start; three frames queued at once, one more | AXI idle after the reset; after it IDR (idr_pic_id 0), P, P, P exact, back to back; both parts decode to the reconstruction |

`core_ref`: `h264_core` alone (the `sim/h264/test_core.py` harness: pixel beats from the
picture, `refmem.py` on the 4.2 channels; a reset before every sequence) on the same 23 frames
(35 with `pl`'s): **every slice NAL is
byte-identical to the one read from `enc_top`'s NAL ring.**

Runs: `enc_core` 4/4 (two runs: e1 + e2, then e3 + e4 after a bench fix in e3: the bench
held the reference reads for ever, so the entry, which waits for the open reads, never
came; the RTL was not changed), `core_ref` 1/1.

After the motion-search defaults (`ODD_MV = 1`, `ME_RING = 2`, `ME_COARSE = 1`, merge
f73c389) the benches still compared against the model with the even search (`enc_core` 1/4,
`core_ref` 0/1, `pl` p2 failing); with the model following the core's parameters (a8fa4b3,
e104572):
`enc_core` 4/4 (build/enc/fix4_enc_core.log), `pl` 2/2 (fix2_pl.log), `core_ref` 1/1 on
both benches' 35 frames (fix4_core_ref.log), fast 32/32 (fix1_fast.log), broken 19/19
(fix1_broken.log; fast and broken use none of the changed files). `pl` ran at a8fa4b3; e104572
changes only the dropped-frame path, which `pl` does not use. The sizes above are from that run.

**Frame size with the new defaults (e1 f1: 669 → 1,127 bytes at QP 26).** A property of the
search pattern on this content, not a bug. The model encoder on e1's frames (bytes per
frame; ffmpeg decodes each model stream to the model's reconstruction):

| search | f0 (I) | f1 | f2 | f3 | f4–f6 | f7 | f8 | total |
|---|---:|---:|---:|---:|---|---:|---:|---:|
| even (old) | 866 | 669 | 387 | 1,122 | 552, 559, 578 | 1,058 | 537 | 6,328 |
| odd c1c2 | 866 | 1,127 | 754 | 1,283 | 552, 558, 578 | 1,252 | 537 | 7,507 |
| odd c1c2 + coarse (default, = RTL) | 866 | 1,127 | 754 | 1,283 | 552, 558, 578 | 1,058 | 537 | 7,313 |

e1 pans by (2, −2) per frame, a pure diagonal of length 2. The even ring (step 2) contains
(−2, 2); c1c2 (one pass over the four ±1 and four ±2 points on the axes) has no diagonal.
In the first P picture after an IDR every candidate is (0, 0), so the true MV is out of
reach: in f1 all 12 MBs go intra (MB (1, 1): best inter (−2, 0) at cost 181,742,
intra cheaper), and no neighbour MV can carry it on. Coarse search adds nothing in f1 (no
gmv after an IDR, and 12 MBs see only 12 probe positions of 2,145) and repairs f7 (gmv
from f5). The same model with other motion: pan (2, 0) 4 × 3: all three equal (4,454
bytes); pan (1, −1) 4 × 3: even 10,193, odd 6,887, odd + coarse 7,063; pan (2, −2) at
11 × 9 MBs: 29,360 / 29,460 / 29,460 (+0.3 %; the larger picture propagates the MV);
moving object 11 × 9: 14,877 / 14,935 / 14,935. So the +68 % is limited to a tiny picture
with a diagonal step-2 pan, the case that c1c2 cannot reach. The RTL gives the model's bytes
for all of these frames (enc_core e1), and ffmpeg decodes its stream to the reconstruction
in DDR. Scripts: build/enc/bits/bits.py, bits2.py.

### Whole PL (`pl`)
`sim/enc/test_pl.py`, top `sim/enc/tb/pl_tb.v`: the real `fe_video` (rtl/fe from a `git
archive` snapshot of 15ff214, `ENC_FE_ROOT=build/enc/fe_head`) and the real `enc_top` with
`h264_core`, wired as in `mode_a_top`. **Not in it: `hdmi_rx_board` and the PS7**: the bench
drives `vid_tap`, `vid_avi` and the clocks directly (sim/fe's video source) and plays the
PS on GP0 and the HP ports' DDR. 64 × 48 RGB frames (4 × 3 MBs), pixel clock 148.5 MHz,
FCLK0 100 MHz, core clock 71.67 MHz, random AXI stalls. Each entry is checked against the
handed-over frame (PTS, order), the tiles in DDR against sim/fe's conversion model, the NAL
against the model encoder, the reference in DDR against the model's reconstruction, and the
whole stream with ffmpeg; at the end FRAMES, DROP_IN, SIZE, ABORTS = AXI_ERR = 0, one
release per handed-over frame, the AXI ports idle.

| test | source frames | coded (source index, IDR, dropped before) | dropped | ffmpeg |
|---|---:|---|---:|---|
| `p1_rgb_dvi` (slow source) | 6 | 3, IDR; 4, P; 5, P | 0 | 3 frames, 1,826 bytes == reconstruction |
| `p2_fast_source` | 14 | 3 IDR, 4–8 P, 9 IDR (period 6), 10 P, 13 IDR (dropped before = 2) | 2 (11, 12) | 9 frames, 6,879 bytes == reconstruction |

Run `build/enc/pl9.log`: 2/2 pass (341 s wall), with the area changes below. Again 2/2
with the new motion-search defaults (build/enc/fix2_pl.log, model following the core).
- Source frames 0–2 are not handed over in either test (the first frames arrive while the
  bench is still starting the encoder and the video half locks onto the timing); the bench
  requires every frame from the first handed-over one (p1). Not investigated further.
- p2: the encoder alone is faster than this source (≈ 30 µs per frame against 65 µs), so
  the bench makes it wait: RING_SIZE = 4 KiB and the PS reads nothing until the video half
  has dropped two frames. The core's bounded-liveness checkers (rtl/h264/sim) report the
  long NAL stall that a full ring causes (their bounds assume no long output stall); p2
  subtracts their counts from `sim_n_err`, every other checker must stay at 0.
- Bench fixes on the way (no RTL change): the end of a run waited in `tb.get` for an entry
  that never came when the source's front porch outlasted the last encode (pl3.log: timeout);
  p2 as first written produced no drops.
- The `0 ps: ... ERROR: ... is X or Z` lines at the start of every run with the real core
  come from rtl/h264's checkers sampling before `rst` is driven; they are cleared by the
  reset (`n_err` = 0) and do not count.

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
| `enc_nalwr` | 371 (was 426) | 335 | 96 | 8 | 1.0 | 568 / 417 (+ 82), with the index RAM |
| `enc_regs` | 468 (was 659) | 736 | 46 | 0 | 0 | 460 / 670 (+ 130) for both |
| `enc_seq` | 278 (was 316) | 331 | 26 | 0 | 0 | |
| **`enc_top`** (`h264_core` as a black box) | **1,513** (was 1,805) | **1,929** | 230 | 8 | **1.5** | 1,384 / 1,624 (+ 318) = 1,702; brief: ≈ 1,550 LUT, 1.5 RAMB36 |

- BRAM as budgeted (NAL data FIFO 512 × 64 = 1 RAMB36, index 512 × 32 = 1 RAMB18).
- Area pass (2026-12-13): yosys built a LUT per bit for registers with two synchronous
  clears (the hard reset and the soft reset's clearing step, or a frame's open) plus a
  load or an increment. Written with one clear signal each, the clear goes to the
  flip-flops' R pin:

  | step | enc_top LUT |
  |---|---:|
  | before | 1,805 |
  | enc_regs: FRAMES, DROP_IN, ABORTS, AXI_ERR, WR_PTR, RD_PTR; enc_regif read data | 1,608 (−197) |
  | enc_seq: WR_PTR | 1,578 (−30) |
  | enc_nalwr: allocation count, frame start, frame length | 1,513 (−65; blk_syn.sh) |

  Flip-flops, behaviour and the register interface are unchanged (fast benches 32/32,
  broken variants 19/19, `enc_core`, `pl` 2/2 after it). Now 2 % below the ≈ 1,550 budget.
  Tried and dropped: the read multiplexer as MUXF7 / MUXF8 trees (−31 LUT net of the
  feed-through LUTs nextpnr would add, with primitives in the RTL), read-back of the RW
  configuration registers from the index block RAM (removing those 7 sources from the
  multiplexer saves only 49 LUT, less the write path). The read multiplexer is still the
  largest part of `enc_regs` (≈ 340 LUT).
- Whole top: `FE_ROOT=build/enc/fe_head STAGE=synth TOP=mode_a_top rtl/top/area.sh`
  (yosys only, no nextpnr; rtl/h264 dbf8ce8, rtl/fe 15ff214 snapshot, rtl/enc 4e871c9;
  812 s; `build/mode_a_top/synth.stat`, `top.json`). Synthesises without errors.

  | yosys cells | `mode_a_top` (real halves) | A6 draft top `FE_STANDIN=1` (`build/mode_a_fe1`) |
  |---|---:|---:|
  | LUT1–6 | 34,725 | 34,446 |
  | INV (separate cells) | 959 | 910 |
  | flip-flops | 30,489 | 31,709 |
  | CARRY4 | 3,681 | 3,574 |
  | LUT-RAM / SRL, LUT eq. | 2,032 | 1,968 |
  | RAMB36 eq. (RAMB36 + RAMB18 / 2) | 64.0 (61 + 6) | 63.5 (61 + 5) |
  | DSP48E1 | 34 | 34 |
  | MUXF7 / MUXF8 | 48 / 5 | 42 / 1 |

  The two differ in rtl/h264 as well (A6: 74b7bb5), so the difference is not the front
  end's alone. A6's LUT-position bound (40,316 upper with the stand-in) comes from nextpnr's
  pack step, which was not run here (no nextpnr), so there is no position figure for the
  real top. Yosys reports 64 "multiple conflicting drivers" warnings for
  `b.aud.a.dec.ecc.i` (rtl/hdmi audio); the A6 synthesis has the same 64.
- Logic depth (`rtl/enc/syn/depth.py` on the mapped netlist with flip-flops, block RAM and
  the core as end points; LUT levels count LUTs and LUT-RAM reads, not MUXF / CARRY4):
  FCLK0 (`aclk`) 10 LUT levels (index write pointer synchroniser -> Gray to binary ->
  entries waiting -> read multiplexer -> read data), core clock 9 LUT levels (recon
  writer burst counter -> clock enable); counting every cell as `ltp` does, the core clock's
  longest is 20 cells (3 LUT + carry chain, `enc_nalwr`). Nothing above ~12 LUT levels, so
  nothing was pipelined. Paths to `h264_core`'s inputs: at most 5 LUT levels.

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
