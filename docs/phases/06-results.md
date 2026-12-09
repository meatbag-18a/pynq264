# Phase 6 results: hardh264 evaluation (interim, 2026-12-09)

**Status: interim.** Follow-up: the user chose to extend hardh264 —
[Phase 6b](06b-hardh264-extensions.md). Bug details and reproducers:
[../vendor-bugs.md](../vendor-bugs.md). Toolchain, conformance, throughput, synthesis and
resource numbers are measured. Quality and robustness are measured on a
real corpus (film, game, VHS-style) plus synthetic clips (§6); desktop/text
content is still missing. Decision: extend hardh264 (Phase 6b).

How to reproduce (after `source pynq/env.sh`):
```bash
sim/hardh264/build.sh                       # patch, import, netlist, Verilator + GHDL models
sim/hardh264/run.py lavfi:testsrc2=size=1920x1080:rate=30 --frames 4 --qp 16,20,24,28 --x264
rtl/h264/eval/pnr.sh                        # resources + Fmax (nextpnr-xilinx, xc7z020-1)
```

## 1. Headline findings

1. **hardh264 is intra-only.** The released code (GitHub mirror
   `ce5e6c47` = SourceForge CVS head) has **no inter prediction or motion
   estimation at all**. The manual mentions a "simple inter prediction
   (p-frames) component", and `h264components.vhd` declares an
   `h264interz` component (2-bit motion vectors), but its source was never
   released. `h264header` can write P-slice syntax, but nothing produces
   inter macroblocks. PLAN.md §3 assumed simple P frames; that assumption
   is wrong.
2. **Intra prediction is a small subset:** luma Intra 4×4 with only
   **Vertical, Horizontal and DC** (3 of 9 modes), chosen by SAD; **no
   Intra 16×16**; chroma **DC only**. No deblocking filter (fine for
   intra-only: see §4).
3. **Conformance: the format is right, but one upstream bug corrupts
   blocks.** ffmpeg decodes every stream with no errors or warnings.
   On the 36 corpus points that did not hang, 30 are **bit-exact**
   (decoder output with the loop filter skipped equals the encoder
   reconstruction). The other 6 have a few 4×4 blocks per frame that
   reconstruct differently in the encoder and the decoder. Cause: CAVLC's
   run_before buffer is overwritten by a later block (HH-1 in
   [vendor-bugs.md](../vendor-bugs.md)). The unmodified RTL in GHDL shows
   the same. Reproducer: 64×64 crop at (1568,720) of testsrc2 at QP 20.
4. **Throughput is ~1.7× below the plan's assumption, and lower again at
   high bitrates.** ~825 CLK2 cycles per macroblock plus ~40 for the
   row-end pipeline drain (manual: 512), rising to ~1,400 when CAVLC
   back-pressure stalls the front end (noisy content, QP 20). 1080p30 on a
   single core needs **CLK2 ≈ 210 MHz** up to the 240 Mb/s cap
   (~1,000 bits/MB), and more above it (≈ 325 MHz at 482 Mb/s). The core closes at **~116 MHz** on the
   XC7Z020-1 (all paths timed at CLK2).
5. **Upstream deadlock at high bitrates.** The encoder hangs on busy
   content at low QP: real footage (crowd_run QP 12, **Minecraft QP 12 and
   16**), synthetic noise, and small reproducers (64×32 crop at QP 18):
   the chroma DC transform (`TOGETHER=1`) and `coretransform` drive the
   shared quantiser input in the same cycle ("two strobes clash"
   assertion), the pipeline loses sync and stops. It is timing-dependent
   (appears once CAVLC back-pressure shifts the schedule) and is present in
   the unmodified RTL under GHDL simulation, not only after synthesis.
6. **The core is small:** ~4.4k logic LUTs + ~0.8k LUT-RAM, 3.1k FF, 2
   RAMB18, 2 DSP48E1 (nextpnr: 8,453 LUT sites = 16 % of the 7020).
   Several cores fit.

## 2. Toolchain findings (GHDL / ghdl-yosys-plugin / openXC7)

| Item | Result |
|---|---|
| GHDL 6.1.0 analysis | All 14 RTL files analyse with `--std=08 -frelaxed -fsynopsys` (std_logic_arith/unsigned/signed). |
| Upstream sim top `tests/h264topsim.vhd` | Does not analyse: ambiguous `write(line, "literal")` calls (string vs bit_vector). Replaced by `sim/hardh264/h264enc_tb.vhd` (same wiring, typed literals, generics, multi-frame, Annex B out, cycle counts). |
| Upstream synth top `src/h264topskeleton.vhd` | Unusable as is: its `align_VALID` is never driven, so the end-of-slice stop bit/alignment is never emitted and `tobytes_DONE` never fires; it also hides the reconstruction. Replaced by the Verilog glue `rtl/h264/h264_intra_core.v` (VHDL is allowed only for vendored code). |
| `ghdl -read` (mixed-language import) | Crashes libghdl (`STORAGE_ERROR`). Per-entity `ghdl ... -e <entity>` works. |
| `-g` generic overrides in the plugin | Persist across `ghdl` commands in one yosys session (`no generic "together" for -g`). Worked around by importing each entity in its own yosys process to RTLIL (`rtl/h264/import_hardh264.sh`). |
| **GHDL synthesis vs simulation mismatch** | In `h264quantise`/`h264dequantise` (`std_logic_signed`), `zig=15` on a 4-bit `zig="1111"` is **true in GHDL simulation** (the Synopsys behaviour the author relied on) but **false in GHDL synthesis**, which sign-extends and compares with +15. The synthesised (de)quantiser uses wrong scale factors for 4 of 16 positions and the reconstruction no longer matches a decoder. Found by swapping GHDL-synthesised netlists (`ghdl --synth --out=vhdl`) into the behavioural testbench one entity at a time. **Fixed** by `rtl/h264/patches/0001-zig-bitstring-literals.patch` (compare with `x"F"` etc.; simulation output unchanged, bit-identical). Worth reporting upstream to GHDL. |
| After the patch | The Verilator model of the yosys netlist is **bit-identical** to the GHDL behavioural simulation (bitstream, reconstruction and cycle counts), at CIF and on noisy content. |
| Simulation speed | GHDL mcode: ~4.4k CLK2/s (a 1080p frame ≈ 27 min). Verilator on the netlist: ~620k CLK2/s (≈ 11 s per 1080p frame). |
| synth_xilinx → nextpnr-xilinx (himbaechel) | Clean: no logic loops, places and routes. xc7z020 chipdb generated locally (77 s). |

## 3. What the core is (interface and behaviour)

- **Input:** macroblock order, not raster. Luma 4 pixels per CLK2 beat,
  8 bursts of 8 beats per MB (two rows of 16 per burst); chroma 8×8 Cb
  then Cr, 4 rows × 2 beats per burst. Flow control by `READYI` per burst.
  `NEWLINE` at the start of each MB row (only after `XBUFFER_DONE`, i.e.
  the pipeline drains at every row end); `NEWSLICE` per frame.
- **Clocks:** CLK2 (prediction/transform loop) and CLK = CLK2/2 (CAVLC,
  header, byte packer), rising edges aligned.
- **Output:** one NAL (slice) per frame, emulation prevention included,
  no start code; `TOBYTES_DONE` after an external `ALIGN_VALID` pulse.
- **Slice header:** IDR on every frame (`SINTRA='1'`), alternating
  `idr_pic_id`, `frame_num` u(4), POC type 2, `slice_qp_delta = QP − 26`,
  one slice per frame (`first_mb_in_slice = 0`).
- **Macroblock layer:** always `I_4x4`; `coded_block_pattern` always 47
  (all blocks coded); `mb_qp_delta` always 0 (no MB-level QP).
- **QP:** one QP for luma and chroma: correct only for QP < 30 (the chroma
  QP table is identity below 30), and only with `chroma_qp_index_offset = 0`.
  Lower bitrates (QP ≥ 30) would need the chroma QP mapping.
- **SPS/PPS** must match those choices (`sim/hardh264/h264hdr.py`):
  `log2_max_frame_num_minus4 = 0`, POC type 2, PPS
  `deblocking_filter_control_present_flag = 0`, `pic_init_qp = 26`.

## 4. Conformance

Every stream is assembled as SPS + PPS + slice for every frame and checked
by `run.py`:
- `ffmpeg -xerror` decodes with no errors or warnings;
- the decode with `-skip_loop_filter all` equals the encoder reconstruction
  byte for byte.

The decoder's loop filter stays enabled (the slice header cannot disable
it). That is correct for intra-only streams: H.264 intra prediction uses
unfiltered neighbours, so the filter is a pure post-filter here and there is
no drift. P frames would need an in-loop deblocking filter in the encoder
(or a header change to disable it).

Results: 30 of 36 completed corpus points conformant; the other 6 are
HH-1 (§1.3, table in §6).

## 5. Throughput and timing

CLK2 cycles per macroblock (Verilator, cycle-exact with GHDL):

| Content | QP | CLK2/MB | Notes |
|---|---|---|---|
| CIF test pattern | 8–36 | 864–890 | ~4.5 % of it is row-end drain |
| CIF heavy noise | 24 | 1,204 | CAVLC back-pressure |
| CIF heavy noise | 20 | 1,393 | |
| CIF heavy noise | ≤ 16 | — | **hang** (§1.5) |
| 1080p graphics / fine detail | 12–28 | 847–871 | |
| 1080p noise 40, 1,049 bits/MB (257 Mb/s) | 24 | 862 | |
| 1080p noise 40, 1,971 bits/MB (482 Mb/s) | 12 | 1,326 | |

- The input feed is not the limit (removing the testbench's idle cycle
  changes < 0.1 %).
- **Required clock for 1080p30** (8,160 MB × 30 fps): 864 CLK2/MB →
  **211 MHz CLK2 / 106 MHz CLK**; 1,393 CLK2/MB → **341 MHz**.
- **Achieved:** Fmax 116 MHz (nextpnr-xilinx, XC7Z020-1, seed 1, all paths
  at the CLK2 period; the critical path is `h264buffer` BRAM → adder carry
  chain). One core therefore reaches roughly **1080p at 11–16 fps**
  depending on content.
- Since every frame is an independent IDR, **slice-parallel cores** are
  straightforward: N cores, each encoding a horizontal band of MB rows as
  its own slice (needs `first_mb_in_slice` in the header). At ~100 MHz
  CLK2, 1080p30 needs about 3 cores for easy content and 4 for the
  noisiest (≈ 21k LUT for four, 40 % of the device).

## 6. Quality and robustness on the corpus (1080p, 10 frames per clip)

Clips:
- **Film/camera:** Xiph `crowd_run_1080p50` (hard), `old_town_cross_1080p50`
  (easy).
- **Game:** Xiph Twitch `MINECRAFT` and `CSGO` (1080p60, full range). The
  first CSGO frames turn out to be a near-static scene, so that clip says
  little.
- **VHS-style:** `old_town_cross` degraded with ffmpeg (720×576 round
  trip, blur, chroma shift, temporal noise, desaturation).
- **Synthetic:** `testsrc2`, `mandelbrot`, `testsrc2` + noise.
- **Desktop/text:** none yet (needs a screen capture).

Every 2nd source frame is taken (50/60 → 25/30 fps, as the board will
do). Bitrates are computed at 30 fps. x264 is `-profile baseline -preset fast`
over a QP sweep, all-intra (`keyint=1`) and IDR every 10 (`keyint=10`). Its
PSNR-Y is interpolated in log bitrate at hardh264's bitrate. VMAF is not
measured: Debian's ffmpeg has no libvmaf.

(An earlier version of this table was produced while `run.py` repeated
the first source frame; that is fixed, and these numbers replace it.)

| Clip | QP | hardh264 Mb/s | bits/MB | PSNR-Y | SSIM | CLK2/MB (max) | conformant | x264 all-intra PSNR-Y @ same rate | x264 IDR-10 PSNR-Y @ same rate |
|---|---|---|---|---|---|---|---|---|---|
| film_crowd_run | 12 | **hung** | | | | | | | |
| film_crowd_run | 16 | 236.1 | 964 | 44.69 | 0.9852 | 918 | yes | 45.4 | 47.2 |
| film_crowd_run | 20 | 167.0 | 682 | 41.00 | 0.9690 | 866 | yes | 41.7 | 43.5 |
| film_crowd_run | 24 | 113.5 | 463 | 37.75 | 0.9459 | 850 | yes | 38.5 | 40.7 |
| film_crowd_run | 28 | 78.5 | 321 | 34.97 | 0.9163 | 847 | yes | 35.9 | 38.5 |
| film_old_town | 12 | 283.5 | 1158 | 48.17 | 0.9910 | 932 | yes | 48.9 | 49.8 |
| film_old_town | 16 | 209.3 | 855 | 44.64 | 0.9798 | 857 | yes | 45.1 | 46.0 |
| film_old_town | 20 | 132.6 | 542 | 40.77 | 0.9538 | 847 | yes | 41.2 | 42.2 |
| film_old_town | 24 | 72.2 | 295 | 37.52 | 0.9144 | 847 | **no** | 38.0 | 38.9 |
| film_old_town | 28 | 42.7 | 174 | 35.45 | 0.8835 | 847 | yes | 36.2 | 37.8 |
| game_minecraft | 12 | **hung** | | | | | | | |
| game_minecraft | 16 | **hung** | | | | | | | |
| game_minecraft | 20 | 100.1 | 409 | 43.79 | 0.9857 | 853 | yes | 44.9 | 47.8 |
| game_minecraft | 24 | 72.6 | 297 | 40.34 | 0.9729 | 848 | yes | 41.6 | 44.4 |
| game_minecraft | 28 | 50.9 | 208 | 37.15 | 0.9508 | 847 | yes | 38.5 | 41.3 |
| game_csgo | 12 | 29.3 | 120 | 54.00 | 0.9974 | 849 | yes | 54.8 | > 54.1 |
| game_csgo | 16 | 25.2 | 103 | 52.03 | 0.9972 | 848 | yes | 54.4 | > 54.1 |
| game_csgo | 20 | 22.3 | 91 | 49.95 | 0.9967 | 847 | yes | 54.1 | > 54.1 |
| game_csgo | 24 | 20.1 | 82 | 47.35 | 0.9961 | 847 | yes | 53.9 | > 54.1 |
| game_csgo | 28 | 18.2 | 74 | 44.23 | 0.9950 | 847 | yes | 53.7 | > 54.1 |
| vhs_old_town | 12 | 420.4 | 1718 | 48.14 | 0.9954 | 1187 | yes | 49.5 | 49.4 |
| vhs_old_town | 16 | 349.0 | 1426 | 44.56 | 0.9893 | 1031 | yes | 45.8 | 45.7 |
| vhs_old_town | 20 | 272.1 | 1111 | 40.62 | 0.9730 | 884 | yes | 41.5 | 41.2 |
| vhs_old_town | 24 | 189.3 | 773 | 36.60 | 0.9295 | 847 | **no** | 36.8 | 36.7 |
| vhs_old_town | 28 | 110.5 | 451 | 32.96 | 0.8260 | 847 | **no** | 33.3 | 33.4 |
| syn_graphics | 12 | 40.3 | 164 | 61.63 | 0.9998 | 863 | yes | > 68.7 | > 65.2 |
| syn_graphics | 16 | 35.9 | 147 | 55.97 | 0.9996 | 859 | yes | > 68.7 | > 65.2 |
| syn_graphics | 20 | 31.6 | 129 | 51.66 | 0.9988 | 854 | **no** | 65.3 | > 65.2 |
| syn_graphics | 24 | 27.4 | 112 | 49.46 | 0.9975 | 850 | yes | 61.4 | > 65.2 |
| syn_graphics | 28 | 23.4 | 96 | 46.24 | 0.9959 | 847 | yes | 55.8 | 63.7 |
| syn_fractal | 12 | 59.8 | 244 | 54.94 | 0.9975 | 874 | yes | 57.1 | > 57.8 |
| syn_fractal | 16 | 49.7 | 203 | 53.21 | 0.9970 | 865 | yes | 55.8 | > 57.8 |
| syn_fractal | 20 | 40.1 | 164 | 50.15 | 0.9961 | 857 | yes | 54.2 | > 57.8 |
| syn_fractal | 24 | 33.8 | 138 | 47.33 | 0.9949 | 851 | yes | 52.7 | > 57.8 |
| syn_fractal | 28 | 28.0 | 115 | 43.90 | 0.9924 | 848 | yes | 50.8 | > 57.8 |
| syn_noisy | 12 | **hung** | | | | | | | |
| syn_noisy | 16 | 409.3 | 1672 | 44.53 | 0.9930 | 1151 | yes | 46.1 | 46.0 |
| syn_noisy | 20 | 333.8 | 1364 | 40.59 | 0.9821 | 1007 | yes | 42.0 | 42.0 |
| syn_noisy | 24 | 257.1 | 1050 | 36.54 | 0.9531 | 863 | **no** | 37.5 | 37.4 |
| syn_noisy | 28 | 173.6 | 709 | 32.70 | 0.8824 | 848 | **no** | 33.0 | 32.9 |

Findings:
- **Robustness: 4 of 40 points hang and 6 are non-conformant.**
  - Hangs (HH-2): crowd_run QP 12 (~300 Mb/s); **Minecraft QP 12 and 16**,
    i.e. at or below 240 Mb/s on real game footage; synthetic noise QP 12.
  - Non-conformant points are all HH-1 (CAVLC run_before overwrite) on
    film, VHS and synthetic content.
  - These bugs are not corner cases: they would show up in normal use.
- **Intra quality is close to x264 all-intra on real content:** 0.4–1.3 dB
  behind at equal bitrate (film, game, VHS). The missing intra modes cost
  far more on synthetic graphics (5–15 dB), which matters for
  desktop/text content.
- **P frames are the big lever:** x264 with an IDR every 10 frames is
  1–4 dB better than hardh264 at equal bitrate on film and game content
  (Minecraft ≈ 3–4 dB, crowd_run ≈ 2.5–3.5 dB). On noisy VHS-style
  material P frames gain nothing.
- **At the 240 Mb/s cap**, intra-only hardh264 gives ~44.7 dB PSNR-Y on
  crowd_run (the hardest clip) and ~46 dB on old_town_cross. That is high
  quality even without P frames.
- **Cycles:** ≤ 932 CLK2/MB up to ~300 Mb/s on real clips; 1,187 at
  420 Mb/s (VHS QP 12). CAVLC throughput only matters above ~1,100
  bits/MB.

## 7. Improvements needed and effort (preliminary)

| # | Item | Why | Effort (rough) |
|---|---|---|---|
| 1 | Fix the DC-transform/coretransform clash deadlock | Hangs on very noisy content at high bitrates | S–M (1–2 weeks incl. stress tests) |
| 1b | Fix the CAVLC run_before buffer overwrite (HH-1; graphics QP 20 mismatch) | Non-conformant blocks | S |
| 2 | Slice support (`first_mb_in_slice`, per-slice NEWSLICE) + N parallel cores + MB-row distributor | Throughput: 1 core ≈ 11–16 fps at 1080p | M (2–4 weeks) |
| 3 | Timing: pipeline the `h264buffer` → carry-chain path, retime for ≥ 125 MHz | Fewer cores, margin | S–M |
| 4 | Chroma QP mapping (QP ≥ 30), separate QPc | Needed for CBR at low bitrates | S |
| 5 | MB-level QP (`mb_qp_delta`) | Adaptive quantisation, finer rate control | S–M |
| 6 | All 9 Intra 4×4 modes + Intra 16×16 + chroma H/V/plane, better decision (SATD/RD-lite) | Largest intra quality gain | L (6–10 weeks) |
| 7 | `coded_block_pattern` other than 47, skip empty blocks | Bits at moderate QP (small at 240 Mb/s) | S–M |
| 8 | **Inter prediction** (P_16x16 + P_Skip at minimum, integer then ½/¼-pel ME, reference store in DDR, in-loop deblocking) | Without it, every frame is an IDR: ~5–10× more bits for the same quality on static/slow content | **XL (3–6 months)**: effectively a new encoder front end |

## 8. Assessment (the user chose to extend hardh264: Phase 6b)

- **As is, hardh264 is a no-go** for the planned mode A: no P frames, one
  core cannot reach 1080p30 on this device, it can deadlock on noisy
  content at high bitrates, and it has at least one value-dependent
  reconstruction bug.
- **Intra-only H.264 with 3–4 slice-parallel hardh264 cores** (items 1–4)
  looks feasible in resources and effort, and 240 Mb/s intra-only is in the
  same class as ProRes 422 / AVC-Intra bitrates. Whether its quality is
  "very high" with only 3 intra modes is what the real corpus must show.
  It changes PLAN.md (IDR interval becomes 1, no reference frame store in
  DDR, simpler DDR bandwidth).
- **P frames** require either writing the inter front end (and deblocking)
  ourselves or a new Baseline encoder informed by hardh264: a major work
  item either way.
