# Encoder half: hand-over note (2026-12-13, paused)

Results draft: [encoder-half.md](encoder-half.md). Interface: docs/encoder-interface.md (v2).

## Done and verified (committed)
- `rtl/enc/` (`enc_top` and its blocks), `rtl/ps7/ps7_mode_a.v`, `rtl/top/mode_a_top.v` (+ XDC,
  `area.sh TOP=mode_a_top`, `blk_syn.sh` reading rtl/enc), `hdmi_rx_board` `CAPTURE = 2` +
  `vid_avi` (fe1159d), encoder-interface.md v2, pump in step (`make pump-test`, `make pump` pass).
- `sim/enc/run.py` (fast benches: feeder, refstore, nalwr, nalwr_bram, cdc, enc_stub): 32/32.
- `enc_core` 4/4 (real core; ffmpeg decode == reconstruction in DDR), `core_ref` 1/1 (23 frames,
  stand-alone core NALs == enc_top's).
- `sim/enc/broken.py`: 19/19 variants caught (the 19th, FE_EN, after a bench fix; nothing open).
- Elaboration (yosys `hierarchy -check`): hdmi_passthrough_top, hdmi_capture_top, hdmi_rx_top,
  mode_a_draft_top, mode_a_top. sim/hdmi 17/17, sim/capture 6/6 after the hdmi_rx_board edit.
- Per-block yosys numbers: in encoder-half.md (`enc_top` 1,805 LUT / 1,932 FF / 1.5 RAMB36).

## Session 3 (2026-12-13): new motion-search defaults (merge f73c389) -- read this first
- h264_core now defaults to ODD_MV = 1, ME_RING = 2 (c1c2), ME_COARSE = 1. The sim/enc
  model encoder used the even search, so enc_core / core_ref / pl failed on the NAL compare.
  Fixed in the benches only (a8fa4b3, e104572): `Seq(mbw, mbh, idr, core)` takes the core instance
  (`dut.core`, `dut.enc.core` in pl) and `test_enc_core.me_of` builds the model's MeParams
  and CoarseState with `pseq.odd_of` / `pseq.coarse_of` from its parameters (ENC_ODD, if
  set, must agree). New Seq = new coarse state = core reset. A dropped frame (e3) resets
  the core's coarse state as well (prst resets p_s1 / p_coarse.v): Seq.encode(aborted) starts
  a new model state, the dump marks the next frame `after_drop`, and core_ref resets the
  core before every sequence and before such a frame.
- Re-runs: enc_core 4/4 (build/enc/fix4_enc_core.log), pl 2/2 (fix2_pl.log,
  ENC_FE_ROOT=build/enc/fe_head_m), core_ref 1/1 on 35 frames of both (fix4_core_ref.log),
  fast 32/32 (fix1_fast.log), broken 19/19 (fix1_broken.log). Not run with all three
  parameters at 0 (the code path is the old one: MeParams(), no coarse state).
- e1 f1 669 -> 1,127 bytes: legitimate (c1c2 has no diagonal; a (2, -2) pan from zero
  candidates is out of reach; numbers in encoder-half.md "Frame size with the new defaults").
- Gotcha: ENC_DUMP must be absolute (the test runs in the bench's build dir; a relative
  path lands in build/enc/cocotb/<bench>/...).

## Session 2 (2026-12-13)
Verified:
- `pl` p1_rgb_dvi PASSES (build/enc/pl4.log: 6 source frames, 3 coded = source 3 IDR, 4 P,
  5 P, 0 dropped; ffmpeg decodes 3 frames 64x48 == reconstruction; 296 s wall). pl3.log had
  timed out on a bench bug: after the last entry the loop waited in tb.get for an entry
  that never came (the source's 260-line front porch outlasts the encode). Fixed in
  sim/enc/test_pl.py (wait for an entry OR source done and all handed frames coded).
- p2_fast_source FAILED in pl4 ("source was not faster": encoder ~30 us/frame < source 65 us,
  0 drops). Bench changed: ring 4 KiB + PS delay 10000 aclk per entry, so the ring fills
  and the video half must drop. Rerun RUNNING (working-tree rtl/enc, fe from snapshot):
  log build/enc/pl5.log, verdict `grep -E 'TESTS=|source frames|Assert|rc=' build/enc/pl5.log`.
- The `0 ps: ... ERROR: ... is X or Z` lines are rtl/h264/sim checkers sampling before
  rst is driven (rst = X at the first edge); they clear n_err/error in reset. Harmless.
- Area (build/enc/exp/syn1.sh TOP [override files], yosys only): counters, WR_PTR, RD_PTR
  in enc_regs and WR_PTR in enc_seq rewritten with ONE synchronous clear each (maps onto
  FDRE R instead of a LUT per bit); enc_regif s_rdata likewise. enc_regs 659 -> 466 LUT,
  enc_top 1,805 -> 1,578 LUT (FF unchanged 1,929). Fast benches 32/32 after this
  (build/enc/fast1.log). enc_core / broken / pl not yet rerun with it.
- Logic depth tool: rtl/enc/syn/depth.py JSON [TOP] (per clock domain, LUT levels).
  Baseline enc_top: aclk 10 LUT levels (sg.q -> wbin -> level -> read mux), clk 9.
- Tried and rejected: MUXF7/F8 read mux (-31 LUT net, primitives), read-back of RW config
  from BRAM (removing 7 sources from the read mux saves only 49 LUT).
- enc_nalwr alloc_w / f_start / f_len likewise (4e871c9): blk_syn enc_top 1,513 LUT / 1,929 FF
  (regs 468, seq 278, nalwr 371, feeder 218, axird 91, axiwr 102). Fast 32/32 after it.
  Depth after: aclk 10, clk 9 LUT levels (no pipelining needed).
Done since: pl 2/2 with the area changes (build/enc/pl9.log; p2 now holds the PS until two
drops, liveness reports subtracted, 05ce617); broken 19/19 (build/enc/broken2.log);
whole-top synth done (build/mode_a_top/synth.stat: 34,725 LUT, 30,489 FF; in
encoder-half.md, 532573b); make pump-test passes; TBD-PL filled.
enc_core 4/4 + core_ref 1/1 with the area changes (build/enc/core2.log, rc=0).
Next: final report only.

## Running when this was written
Whole-PL bench `pl` (real fe_video from a HEAD snapshot + enc_top), started in the background:
- log: `build/enc/pl3.log`; its last line is `rc=<exit status>` when it has finished
  (`rc=0` = both tests passed, `rc=124` = the 2400 s timeout);
- verdict: `grep -E 'TESTS=|AssertionError|ffmpeg|source frames|rc=' build/enc/pl3.log`
  (also `build/enc/cocotb/pl/results.xml`).
- Earlier attempts: the first entry of each test passed completely (tiles == sim/fe's model,
  NAL == model encoder, recon); then a bench assertion on the PTS match (the video half's PTS
  is the bench's sample - 1; fixed to +-1). A later run against the *working tree* rtl/fe
  (mid-edit by the video-half agent) mismatched / hung: use the snapshot.

## Left, in order
1. `pl` must pass. If pl3.log fails, read the assertion (it prints PTS lists and which source
   frame the tiles equal). Rerun:
   `rm -rf build/enc/fe_head && mkdir -p build/enc/fe_head && git archive HEAD rtl/fe sim/fe | tar -x -C build/enc/fe_head`
   `source pynq/env.sh && ENC_FE_ROOT=build/enc/fe_head nice -n 19 flock build/todo_heavy.lock timeout 2400 sim/enc/run.py pl > build/enc/pl3.log 2>&1; echo rc=$? >> build/enc/pl3.log`
   (one test: `COCOTB_TEST_FILTER=p1`). Then run `core_ref` again (pl adds its sequences to the
   dump `build/enc/enc_core_dump.pkl`).
2. Fill `TBD-PL` in encoder-half.md (frames coded, drops, ffmpeg line from the log) and say
   that hdmi_rx_board is not in that bench (the tap is driven directly).
3. Whole-top synthesis (not run; ~1.5 GB, under the flock, no nextpnr):
   `source pynq/env.sh && STAGE=synth TOP=mode_a_top nice -n 19 flock build/todo_heavy.lock rtl/top/area.sh`
   -> `build/mode_a_top/synth.stat`. area.sh takes rtl/h264 from HEAD and rtl/fe, rtl/enc from
   the working tree.
4. Final report to "main" (commit hashes, ports of enc_top, HP / DDR plan, register changes,
   bench counts, broken variants, yosys numbers, what is not verified).

## Gotchas
- Heavy jobs (yosys, real-core Icarus runs) under `flock build/todo_heavy.lock`; other agents
  hold it for a long time. Always redirect to a log and append `rc=$?`.
- cocotb's runner replaces PYTHONPATH by the runner script's `sys.path` (run.py appends the
  model directories to `sys.path`; `extra_env` PYTHONPATH is ignored).
- `ltp` on the mapped netlist is useless (counts through flip-flop cells): logic depth is not
  measured.
- Icarus: registers without reset start at X (the reset counter in enc_seq, the frame fields
  in enc_regs got resets for that); models must not sample DUT outputs before the reset.
- Python evaluates `f(await get(), feed())` left to right: feed first (helper `good()`).
- A bench must not hold AXI read data for ever and wait for the entry: the sequencer pushes
  an entry only when the open reads have drained (e3 releases the hold after the watchdog).
- The index entry's `dropped` count can be 0 on a flagged frame (see encoder-half.md).
- `rtl/enc/syn/h264_core_bb.v` copies the core's port list (for blk_syn.sh enc_top).
- hdmi tops connect the board with `.*`: a new board port must be named in all four.
- Fragile / unverified: LUTs 16 % over the ~1,550 budget (registers + sequencer); nothing on
  the board (HP2/HP3 on a fabric clock, W leading AW, strobe-less beats, fe_video's many small
  bursts on HP1); chroma siting in the SPS (chroma_sample_loc_type = 1) is not done (main
  schedules it); pump's C code was not run against the simulated registers.
