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
