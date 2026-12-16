# Mode A front end: block split and the hand-off between its two halves

Written 2026-12-12 to let two tasks build the Phase 7 PL in parallel. It
fixes only the boundary between them. Each side may change its own
internals; a change to this boundary is agreed through the orchestrator
and edited here first. Related: [encoder-interface.md](encoder-interface.md)
(PS registers, NAL ring, index FIFO), [h264-core.md](h264-core.md) §3.7,
§4.1 (pixel input, MB-tiled frame, D8), §4.2 (reference store),
[capture-interface.md](capture-interface.md). Area budget and sketches:
`rtl/top/fe_standin.v`, docs/phases/07-results.md "A5" (sketches only:
not functional, not a starting point).

## The two halves

| | **Video half** (`rtl/fe/`, `sim/fe/`) | **Encoder half** (`rtl/enc/`, `sim/enc/`) |
|---|---|---|
| Blocks | frame-rate selection; colour conversion; 4:2:0; padding to MB multiples; MB-tiled input-frame writer; its AXI write master | MB feeder + AXI read master; reference-store read and write masters; NAL writer + AXI write master; index FIFO; encoder registers (GP0, 0x43C10000); frame sequencer; watchdog / abort; frame-drop accounting |
| Clocks | recovered pixel clock (`vid_clk`), FCLK0 (`ps_clk`) for the AXI master | core clock (`clk_core`), FCLK0 for the registers |
| Top module | `fe_video` | `enc_top` (contains `h264_core`) |
| Also owns | – | `rtl/ps7/` changes (more HP ports, the second GP0 split), the mode A top, the whole-PL simulation |

The passthrough must not depend on either half: the video half only
listens on the tap.

## Video half inputs (from `hdmi_rx_board`)

- `vid_clk`, `vid_rst`, `vid_tap[27:0]` = {de, hsync, vsync, hdmi,
  rgb[23:0]}, `vid_mode[52:0]` = {interlaced, h_pol, v_pol, v_active,
  v_total, h_active, h_total}.
- `vid_avi[20:0]` (pixel domain, new output of `hdmi_rx_board`, from
  `hdmi_audio`'s `avi_valid` and `avi_pb`; 0 with `AUDIO = 0`) =
  {avi_valid, vic[7:0] (PB4), yq[1:0] (PB5[7:6]), q[1:0] (PB3[3:2]),
  ec[2:0] (PB3[6:4]), c[1:0] (PB2[7:6]), y[2:0] (PB1[7:5])}. The video
  half samples it once per frame at the first active pixel.
- `pts_gray[32:0]`: the shared 90 kHz PTS, Gray-coded, FCLK0 side
  (`hdmi_rx_board` with `CAPTURE = 2`). The video half synchronises it
  into `vid_clk` itself.

## Boundary: input frames in DDR

- **Buffers:** `NBUF = 3` input buffers. Buffer i is at
  `IN_BASE + i * IN_STRIDE`, both from the encoder half's registers
  (`in_base[31:0]`, 4 KiB aligned; `IN_STRIDE` = 4 MiB, a constant: a
  1920 × 1088 frame is 8,160 MBs × 384 B = 3,133,440 B).
- **Format:** MB-tiled, 384 B per MB, MBs in raster order, exactly the
  layout of h264-core.md D8 / §4.1 (the feeder reads it straight into the
  core's pixel input). Rows and columns beyond the active picture, up to
  the next multiple of 16, repeat the last active row / column.
- **AXI:** the video half's write master is AXI3, 64-bit data, on its own
  HP port, clocked by FCLK0. AWCACHE / AWPROT come from the encoder
  registers (`CTRL` fields, as for the NAL writer).

## Boundary: signals (all on FCLK0 = `ps_clk`, synchronous, active high)

From the encoder half to the video half:

| signal | meaning |
|---|---|
| `fe_enable` | 0: the video half writes nothing and gives all buffers back |
| `fe_cfg[31:0]` | quasi-static configuration from the registers: [0] output range (1 = full, default), [1] encode every frame (0 = halve 50/60 fps sources, default), [3:2] input range override (0 = auto, default, and 3: from the AVI InfoFrame with the CEA-861 defaults; 1 = full; 2 = limited; replaces the range decision for RGB, DVI and no InfoFrame included, and YCbCr `YQ`), [7:4] reserved; the encoder half adds the register and documents it |
| `in_base[31:0]`, `axi_cache[3:0]`, `axi_prot[2:0]` | as above |
| `rel_valid`, `rel_buf[1:0]` | pulse: the encoder is done with buffer `rel_buf`; it is free again |

From the video half to the encoder half:

| signal | meaning |
|---|---|
| `frm_valid`, `frm_ready` | a complete frame is in DDR; handshake, one frame per transfer, in capture order |
| `frm_buf[1:0]` | which buffer |
| `frm_pts[32:0]` | 90 kHz PTS of the frame's first active line |
| `frm_mbw[7:0]`, `frm_mbh[7:0]` | size in MBs (120 × 68 for 1080p) |
| `frm_flags[7:0]` | [0] first frame after a mode change or a drop (the sequencer makes it an IDR), [1] input was YCbCr, [2] input range limited (as used, after the `fe_cfg[3:2]` override); rest 0 |
| `drop_pulse` | one frame was dropped because no buffer was free |
| `fe_err[3:0]` | sticky until `fe_enable` falls: [0] AXI write error, [1] FIFO overflow, [2] unsupported mode (interlaced, or larger than 1920 × 1088), [3] internal framing error (the FCLK0-side MB / row count disagrees with the frame header; should never fire) |

Rules:
- A buffer belongs to the video half until `frm_valid && frm_ready`, then
  to the encoder half until `rel_valid` names it.
- With no free buffer at the start of a frame the video half drops that
  whole frame (`drop_pulse`) and sets `frm_flags[0]` on the next one.
- After a mode change or loss of video the video half finishes or
  abandons the frame in progress without handing it over.
- `fe_enable = 0` returns all three buffers to free, including ones the
  encoder half holds; `rel_valid` while disabled is ignored. The encoder
  half therefore drops `fe_enable` only when it is idle or resetting.
- The encoder half does the crossing into `clk_core` itself.

## HP port plan (proposal; the encoder half decides and records it)

| port | clock | use |
|---|---|---|
| HP0 | FCLK0 | audio ring (existing), NAL ring writes may share it |
| HP1 | FCLK0 | input-frame writes (video half) |
| HP2 | `clk_core` | feeder reads + reference refill reads |
| HP3 | `clk_core` | reconstruction writes (+ NAL writes if not on HP0) |

DDR map: `sw/pump/README.md`; free from 0x0A100000. The encoder half
proposes addresses for the three input buffers, the two reference frames
and the NAL ring (the draft has the ring at 0x0B000000, 16 MiB) and keeps
`sw/pump/venc_regs.h` in step.
