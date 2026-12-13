# Mode A front end, encoder half: results (draft for 07-results.md)

2026-12-12. Simulation and per-block synthesis only: nothing was placed, routed or run on
the board. Interface: [docs/encoder-interface.md](../../../encoder-interface.md) (version 2),
boundary to the video half: [docs/frontend-interface.md](../../../frontend-interface.md).
Numbers marked TBD at the end of this file are filled in from the last runs.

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
TBD-CORE

### Whole PL (`pl`)
TBD-PL

### Broken variants (`sim/enc/broken.py`)
TBD-BUGS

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
