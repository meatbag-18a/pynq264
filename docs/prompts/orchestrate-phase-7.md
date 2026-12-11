# Session prompt: orchestrate Phase 7 (mode A H.264 1080p30 on the board)

You are the orchestrator for the fpga-video-mirror project
(`~/projects/fpga-video-mirror`). The board is a PYNQ-Z1 (XC7Z020-1CLG400C).
It already passes HDMI 1080p60 through bit-exactly with audio, and Phase 5
streams HDMI audio as MPEG-TS over GbE to `mirrorctl` on the recording PC.
Your job is **Phase 7**: put the Phase 6b H.264 core on the board so mode A
records 1080p30 H.264 + lossless audio, recordable with `mirrorctl`.

Run the work **through subagents** (the Agent tool): one subagent per task,
each with a self-contained brief built from this file (copy the sections it
needs; don't make it rediscover them). Run tasks in parallel only where
they touch different files. Review each result (diff, bench output,
numbers) yourself before you tick a checklist item or start dependent
work.

This file was written at the end of the Phase 6b session (2026-12-11). Its
notes save you and your subagents from reading the whole tree: trust them,
and read a source file only when a task needs its details.

## Read first (you; give subagents the parts they need)

- `CLAUDE.md`: hard constraints and conventions. In short:
  - open toolchain only (Yosys → nextpnr-xilinx → Project X-Ray), no
    Vivado, no Xilinx IP; the only Vivado-derived file is
    `vendor/ps7_init/pynq-z1/ps7_init_gpl.c`;
  - no Linux on the board: U-Boot SPL, then the bare-metal app `sw/pump/`.
    **The ARM never touches pixel data**;
  - passthrough must never depend on the capture path;
  - RTL is Verilog; every RTL block gets a cocotb bench before hardware;
  - third-party code under `vendor/`; modified code lives in a fork
    (meatbag-18a) added as a submodule; commit there as meatbag-18a via
    the submodule's local git config;
  - never rename, delete or force-push branches; no containers.
- `PLAN.md`: §3 (mode A, updated 2026-12-11 for the new core), §5–§7, §9
  (resources), **§13 decisions log (authoritative; don't reopen)** and the
  "Later TODOs" sections.
- `docs/phases/07-h264-1080p30.md`: the step checklist and exit criteria.
  Tick items and update the status line as work lands; measurements go in a
  new `docs/phases/07-results.md`.
- `docs/h264-core.md`: the core's spec, §8 decisions, and the **"As built"
  appendix (AB1–AB17)**, which is the truth where it differs from the spec.
- `docs/phases/06b-results.md`: everything measured in Phase 6b (cycles,
  quality, area, every P&R run). `docs/h264-pframes.md`: the P-frame
  design as built.
- `docs/phases/05-results.md`, `docs/capture-interface.md`,
  `docs/protocol.md`, `sw/pump/README.md`: the capture/streaming side you
  build on.

## User preferences (learned the hard way; follow them)

- **Tight iteration loops.** Runs of minutes, never hours. No soak or
  multi-hour stress runs; ask before anything over ~1 hour. Size every run
  to answer one question.
- **No placer-seed sweeps.** If timing fails, fix the critical path in RTL,
  or use a non-seed flow option.
- **P&R only when it answers something.** Not just to measure Fmax; check
  Fmax whenever P&R runs anyway. Board time is the user's: they run board
  tests unless they hand you the board; loading a bitstream replaces the
  user's running passthrough, so say so and reload
  `build/hdmi/hdmi_passthrough_top/hdmi_passthrough_top.bit` afterwards if
  asked.
- **Bring the user plan-level decisions only** (scope, PLAN.md decisions,
  exit criteria, hardware). Settle implementation details yourself and
  record them. Explain jargon in a phrase when you must ask.
- **Timing before area** (D9): spend LUTs/FFs on pipelining to close
  timing. The old "≤ 50 % LUTs" target is relaxed: the goal is that the
  design fits and closes timing.
- **Scratch tools get committed** somewhere sensible (e.g.
  `sim/<area>/tools/`) with a README, and referenced from the results doc.
- Status updates: the user likes short per-agent status tables with ETAs.

## Environment and machine rules

- Dev VM: Debian 13 AppVM, **2 vCPUs, ~5.8 GB RAM**, root FS resets on
  reboot (`pynq/install.sh`, then `source pynq/env.sh` in every shell).
  Other sessions (HDMI/capture work, the user's own) run on the same VM and
  sometimes run nextpnr.
- **Never run two nextpnr at once.** Detect them with
  `pgrep -f 'nextpnr-himbaechel --json'`. (`pgrep -x nextpnr-himbaechel`
  never matches: process names are truncated to 15 characters.) A full
  P&R of the core is ~1.1 GB placing, ~1.8 GB routing, ~45–90 min.
- Everything heavy at `nice -n 19`. The user prefers **no memory kill guard
  on their P&R runs**, but keep other agents' jobs small while one runs
  (yosys per block < ~300 MB, Verilator builds only with ≥ 1.5 GB free).
- cocotb benches: `sim/h264/run.py <bench>` (Icarus). Each agent sets its
  own `H264_BUILD_ROOT=build/h264/cocotb_<tag>` so concurrent runs don't
  clobber each other. `sim/hdmi/run.py`, `sim/capture/run.py` for the HDMI
  and capture sides.
- Verilator model of the core: `OUT=build/h264/vl_core_<tag>
  sim/h264/verilator/build_core.sh` (~3 min, ~370 MB); bench
  `sim/h264/verilator/tb_core.cpp` (same CLI as the old `tb`; env
  `TB_IDR_INTERVAL`, `TB_P`, `TB_GAP_MAX`, `TB_BP`, `TB_SEED`,
  `TB_WD_LIMIT`, plus a C++ reference-store memory model).
- Regression: `sim/hardh264/regress.py --quick --profile new --tb <tb_core>`
  (54 cases, all QPs, I+P, ffmpeg-exact). `--gap-max`, `TB_BP=…`, `--qp`,
  `--clips`, `--frames`. 300-frame runs only at small sizes (user).
- A safety hook blocks `rm -rf $VAR/...`; write `"${VAR:?}"/...`.
- Git: work on `master`; commit each finished task by explicit path
  (never `git add -A`: other sessions leave uncommitted work), message
  what/why, ending with the session's attribution line. **Don't push the
  main repo unless the user asks.**

## Tooling state (Phase 6b)

- **nextpnr fork:** `pynq/src/nextpnr` → https://github.com/meatbag-18a/nextpnr,
  branch `carry-di-bypass` (pinned f29e8ae or later; provenance in
  `vendor/nextpnr.md`, pin check `NEXTPNR_FORK_HASH` in `pynq/install.sh`).
  - T2 there feeds CARRY4 DI from the bypass pins. It cuts packed cells
    (49,968 → 38,446 on the core), which matters because nextpnr's
    `check_part_limits` counts cells, not sites (T1 TODO). But it placed
    *worse* than the old binary.
  - The installed `pynq/opt/bin/nextpnr-himbaechel` is the fork; the
    original openXC7 binary is `nextpnr-himbaechel.orig`.
  - Phase 6b's best run used **`.orig` with `--placer-heap-beta 0.5`**.
  - A `-o carry-di-bypass=fit|always` option may have landed on the
    branch (check `vendor/nextpnr.md`).
  - Hardware-checked on the board (carry test, `rtl/h264/eval/carry_test/`).
- **Core P&R flow:** `TOP=core rtl/h264/eval/pnr.sh`. Options:
  `REV=<rev>` (git-archive snapshot), `STAGE=synth|pack|pnr|all`, `OUT`,
  `FREQ` (writes a matching XDC: the XDC overrides `--freq`),
  `NEXTPNR_HIMBAECHEL_BIN`, `PNR_ARGS` (extra nextpnr args), `MIN_AVAIL_MB`.
  The timing top is `rtl/h264/eval/h264_core_timing_top.v`. Placed-site
  counts come from `rtl/h264/eval/lut_sites.py`.
- **HDMI/capture builds:** `rtl/hdmi/build.sh <top>` (FCLK0/BSCAN timed at
  `FREQ`, default 100). Tops: `hdmi_passthrough_top`, `hdmi_capture_top`
  (passthrough + audio + EDID proxy + PS7 capture engine).
- **Board:**
  - bitstream load: `openFPGALoader -c digilent <bit>` (JTAG, SRAM only);
  - PS bring-up and pump: `jtag/bringup.sh pump` (OpenOCD: ps7_init with
    DDR, load `pump.bin` at 0x04000000, run);
  - capture test: `jtag/bringup.sh capture`;
  - UART: `tools/serialsh.py`;
  - streaming test: `tools/p5_board_test.sh`; PC tools `tools/pumpctl.py`,
    `tools/udprecv.py`, `mirrorctl/` (Rust, std only).
  - Board IP 192.168.1.254/24, control UDP 5000, stream 5004 to the PC that
    sends `start`.

## What exists (all verified in simulation; the core has never run on the board)

### The H.264 core (`rtl/h264/h264_core.v`, Phase 6b)
- Stages:
  - S1 (`rtl/h264/s1/`, plus the P path in `rtl/h264/p/p_s1.v`): intra
    and inter analysis, mode decision;
  - S2 (`rtl/h264/s2/`): 4-wide transform/quantise/recon loop, intra
    predictor with a wavefront scheduler;
  - S3 (`rtl/h264/h264_{mbwriter,coef_feed,cavlc,packer,pack_arb,slicehdr}.v`):
    bitstream, CAVLC K = 2, packer with emulation prevention;
  - `h264_coefbuf.v`: the S2 → S3 join.
- P frames: `p_mvpred` (MV predictor, P_Skip), `p_me` (predictive integer
  ME, own SAD unit, ±2 refinement, even MVs), `p_mc`, `p_pdec`, reference
  store `p_refwin` (3-MB-row window cache) + `p_recwr` (recon writer).
- **Ports** (`h264_core.v` top comment is the reference):
  - `clk`, `rst`;
  - control `start/busy/done`, `mb_width`, `mb_height`, `qp`,
    `slice_type`, `idr`, `frame_num`, `idr_pic_id`, `wd_limit`,
    `ref_base`/`rec_base`;
  - status `st_bits`, `st_mb_count`, `st_skip_count`, `st_intra_count`,
    `st_cycles`, `st_max_mb_cycles`, `st_dropped`, `err_*`;
  - pixel in `pix_valid/ready/data[31:0]/sof/eol` (MB-tiled order,
    `docs/h264-core.md` §4.1);
  - NAL out `nal_valid/ready/data[31:0]/keep/last` (start codes included);
  - two reference-store channels (refill reads ≤ 4 outstanding, recon
    writes of 384-B MB tiles; §4.2), `rec_*` monitor.

  Frames don't overlap; `done` waits for all writes.
- **Stream format:** Baseline, Level 5.1, POC type 2, `num_ref_frames = 1`,
  deblocking disabled (PPS control flag, slices idc = 1), one slice per
  frame, IDR every N (non-IDR I or P in between). The SPS/PPS come from
  outside the core: `sim/hardh264/h264hdr.py W H --num-ref-frames 1
  --deblocking-off` is the reference; the PS must emit the same bytes.
- **Conformance:** every regression stream decodes in ffmpeg with no
  messages and equals the core's reconstruction byte for byte (I and P,
  300-frame small-size runs, 1080p short runs).
- **Throughput** (cycles per MB, 1 clock): P ~123–130; I ~116–145 up to
  ~1,600 bits/MB, ~160–185 at 1,750–2,100. 1080p30 needs ≤ 408 cycles/MB at
  100 MHz: huge margin.
- **Clock target (user, 2026-12-11):** the core must close timing at the
  1080p60 **group-average** clock (cycles/MB averaged over an IDR group,
  via ≥ 2 DDR input buffers) **+ ~10 % margin ≈ 72 MHz**. The floor is
  ~63–66 MHz. Per-frame 1080p60 (~91 MHz) is a later TODO
  ("Later TODOs (timing)" in PLAN.md).
  - For Phase 7's 1080p30 the core only needs ~36 MHz, but plan the clock
    for 60p: run it at ≥ the closed Fmax.
- **Area** (yosys per block, after the A1/A2 pass): ~27k logic LUT +
  ~1.7k LUT-RAM, ~22k FF, 54 RAMB36 + 5 RAMB18, 25 DSP.
  - Run 4: 46,374 packed SLICE_LUTX cells (87 %, `.orig` binary); about
    60 % of the LUT sites were placed in run 2.
  - **Mode A + mode B don't fit together:** two bitstreams; mode B
    (JPEG-LS) is parked.
- **Quality:** BD-rate vs x264 Baseline about +12 % all-intra, about +100 %
  at IDR-10. The gap is the motion search (PLAN.md quality TODOs: coarse
  search, odd MVs).

### Timing closure status at handover: CHECK FIRST
Phase 6b step 8 may not be closed yet when you start. Read the Step 8
section of `docs/phases/06b-results.md`:
- Run 2 (old RTL): 57.65 MHz post-placement; routing didn't converge.
- Run 3 (T2 binary): worse.
- **Run 4** (HEAD RTL with all four critical-path families fixed, `.orig`,
  `--placer-heap-beta 0.5`, constrained at 91 MHz): **69.51 MHz
  post-placement**, 3,453 failing connections (from 23,462).
  - Routing was slow on the VM (iteration 2: overuse 31,878 against run 2's
    24,126).
  - The session ended with it **paused** (SIGSTOP, PID 713947 on the VM),
    and **packaged for a re-run on another machine**:
    `build/handoff/run4.tgz` (not in git). It holds the synthesised
    netlist, the XDC, the chipdb, the binary with its libraries, the exact
    command and a README.
  - Ask the user whether its routed result exists before you start.
  - Its result decides whether ≈ 72 MHz is met.
- The congestion analysis is in the same doc: placement density was the
  driver; next candidates are `-o replicate=on` and RTL fanout trees.

If the core hasn't closed at ≈ 72 MHz, that's a prerequisite: finish it
(it's Phase 6b's last exit item) before or in parallel with the
non-RTL-core Phase 7 work.

### Capture and streaming side (Phase 5, on the board)
- **`hdmi_capture_top`** = `hdmi_rx_board` (passthrough + audio + EDID
  proxy) + `ps7_capture.v`:
  - `ps7_axi`, `gp0_split`: Gate A regs at 0x40000000, the capture
    engine at 0x43C00000;
  - `cap_audio`, `pts_sync`.
  - The only tap → PS link is the audio FIFO (Gray CDC sysclk → FCLK0).
  - FCLK0 = 100 MHz runs GP0, **S_AXI_HP0** (audio ring writes) and the
    FIFO read side.
  - Timing passed: pixel 158.8, sysclk 129.0, FCLK0 112.4 MHz.
  - About 17.5k LUT, 12.9k FF, 4 RAMB36 + 1 RAMB18, 2 MMCM.
  - Register map: `docs/capture-interface.md`.
- **Area warning:** capture top (~17.5k LUT) + core (~27–29k LUT-eq) ≈
  45–47k of 53.2k LUTs, before the colour converter, the raster → MB
  writer, the feeder and the NAL DMA. Expect the stock nextpnr cell-count
  limit to bite (T1) and placement to be hard. Plan an early whole-design
  synth + pack-only to see where you stand.
- **PS side, `sw/pump/`** (bare metal):
  - MPEG-TS mux (`ts.c`, `mux.c`, `s302m.c`): PAT/PMT every 100 ms, PCR,
    SMPTE 302M audio on PID 0x101, **video PID 0x100 reserved for
    Phase 7**;
  - stream engine (`tss.c`, `tsnet.c`): 7 TS packets per datagram in DDR
    slots, zero-copy GEM TX;
  - `ts` and `rtx` (NACK retransmission) formats;
  - control port (`ctrl.c`): `status`, `set k=v`, `start`, `stop`,
    `keepalive`, `nack`; `docs/protocol.md`.
- **DDR map** (`sw/pump/README.md`):

  | Address | Use |
  |---|---|
  | 0x00100000 | GEM rings |
  | 0x04000000 | pump |
  | 0x06000000–0x09EFFFFF | datagram slots / rtx window |
  | 0x0A000000 | 1 MiB audio ring |
  | 0x0A100000–0x0FFFFFFF | **free**, and above to the end of the 512 MB as pump allows (check) |

  Phase 7 needs room for:
  - ≥ 2 MB-tiled input frames, 3.1 MB each;
  - 2 ping-pong reference frames, 3.1 MB each;
  - the NAL ring plus a per-frame index.
- **Open Phase 5 → Phase 7 decision:** zero-copy video payload. GEM has
  `GEM_MAX_SEG` = 6 descriptors per datagram, too few for 7 TS packets of
  184-byte payload pieces plus CPU-built headers. Options: more
  descriptors, or a **PL TS packetizer**. Settle it in Phase 7 (an
  implementation decision unless it changes PLAN.md); PCR may move to the
  video PID.
- `mirrorctl`: records `ts`/`rtx` to MKV/FLAC (`--video copy` passes video
  through when present); x265 re-encode options are a Phase 7 item.

## Phase 7 work, suggested decomposition and order

The steps are in `docs/phases/07-h264-1080p30.md`. A workable order:

1. **Prerequisites.**
   - Confirm the core's timing closure (above).
   - Whole-design area check: synth + pack-only of a draft top with the
     capture top and the core. Choose the core's clock: an MMCM output
     or FCLK1 at ≥ ~72 MHz, a CDC at the core boundary, and the core's
     own reset domain.
   - HP port plan: HP0 is audio. Use HP1/HP2 for the reference store,
     input frames and NAL; check DDR bandwidth (~0.4 GB/s at 1080p30,
     PLAN.md §9).
2. **Video front end (PL):**
   - frame-rate selection;
   - colour conversion (RGB/YCbCr from the AVI InfoFrame → BT.709 4:2:0
     full range by default);
   - raster → MB-tiled writer to DDR (≥ 2 input buffers);
   - MB feeder into `pix_*`.

   Each gets a Python model and a cocotb bench; the tiled format is
   `docs/h264-core.md` §4.1 / D8. It taps the capture path: **passthrough
   must stay untouched.**
3. **Core integration (PL):**
   - AXI masters for the reference-store channels (ping-pong bases per
     frame);
   - the NAL writer → DDR ring + per-frame index (size, type, PTS);
   - control/status registers on GP0;
   - the watchdog/abort and frame-drop path (input buffers full → drop,
     keep the stream valid, count it).

   Whole-PL simulation with a DDR model before hardware.
4. **PS (pump):**
   - SPS/PPS/VUI bytes (match `h264hdr.py`), SPS/PPS before every IDR,
     IDR interval;
   - CBR rate control (frame-level QP from bit counts, QP floor,
     per-frame size cap, TS null padding), capped VBR option;
   - TS mux of video + audio with the random-access indicator on IDRs;
   - the zero-copy decision;
   - control port keys (mode, bitrate, RC mode, QP limits, IDR interval,
     range).

   Host-test in `sw/pump/test/` (pumphost) against a recorded NAL stream
   from the Verilator model.
5. **PC:** `mirrorctl record --video copy|x265`, `mirrorctl view`.
6. **Board bring-up**, with the user:
   - first a test-pattern source in the PL, then real HDMI;
   - exit runs: desktop/game/film content, CBR hold, a 1-hour A/V sync
     recording with no TS continuity errors. That's the exit criterion;
     it's the one long run, so ask before starting it.

Parallelism: 2 (front end), the AXI/NAL parts of 3, 4 (pump, host-tested)
and 5 (mirrorctl) touch different files and can run as separate
subagents. Whole-PL integration and the board waits on them.

## Working rules for subagents

- Each subagent commits its own finished work (explicit paths), with
  numbers in its report (bench counts, cycles, resources, Fmax), and shows
  its bench fails on a deliberately broken variant where that makes sense.
- Fork changes are one commit per topic on the fork branch, then a
  main-repo submodule bump. The fork branch may be pushed (it backs the
  pin); the main repo isn't pushed without the user.
- Keep the user informed with short status lines. Bring them plan-level
  decisions only.
- At the end, summarise per step: done and verified on the board, only
  simulated, or open, against the exit criteria.
