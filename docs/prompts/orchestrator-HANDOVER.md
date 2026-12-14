# Orchestrator hand-over, 2026-12-13 morning

Written by the session that orchestrated 2026-12-12/13 (the TODO list, then
the takeover of mode A closure from the Phase 7 session, then the real
front end). It is for the orchestrator that replaces it. Read it with
`CLAUDE.md`, PLAN.md §13 and the documents it points to; it does not repeat
them. Facts here were true at 09:15 on 2026-12-13: check `git log`,
`git status`, `git worktree list` and the hand-over notes of the
sub-agents before relying on a state.

## 0. Update, 2026-12-13 09:50: the encoder half is finished

The Opus encoder-half agent reported and stopped (commits `f5e9465` …
`63de382` on master; its figures, not re-run by the orchestrator):
- **The whole-PL bench `pl` passes 2/2** (`build/enc/pl9.log`, 3–6 min per
  test): video on the tap → DDR → core → NAL ring → index, ffmpeg decode
  identical to the reconstruction; the second test covers a periodic IDR,
  two dropped frames and the IDR after them. The earlier failures were
  bench bugs. `hdmi_rx_board` and the PS7 are not in the bench. Open
  detail: neither test ever hands over source frames 0–2 (not
  investigated: look at it).
- The `core.progress: ERROR` lines at 0 ps are the core's checkers
  sampling before reset: harmless. With a full NAL ring the core's
  bounded-liveness checkers report the stall; the bench discounts only
  those.
- **`enc_top` is 1,513 LUT** (was 1,805; budget ~1,550), register
  interface unchanged; depth 10 LUT levels on FCLK0, 9 on the core clock.
- **`mode_a_top` synthesises as a whole** in yosys (812 s): 34,725 LUT,
  30,489 FF, 3,681 CARRY4, 2,032 LUT-RAM eq., 64.0 RAMB36 eq., 34 DSP,
  against the draft top with the stand-in: 34,446 / 31,709 / 3,574 / 1,968
  / 63.5 / 34. That was with master's core (no row-bank saving yet) and
  the video half at `15ff214`. No pack step: no LUT-position figure.
  `area.sh` has a new `FE_ROOT=` option.
- All its benches pass after the changes: fast 32/32, broken variants
  19/19, `enc_core` 4/4, `core_ref` 1/1, `pl` 2/2, `make pump-test`.
- Its results draft (`docs/phases/data/enc/encoder-half.md`) is complete
  and waits to be merged into 07-results.md. **No encoder-half agent needs
  relaunching.** Also: the old video-half agent's last run showed all 44
  `sim/fe` tests passing on the area-passed RTL (`b7c4327`).
- The user has been reminded about the chroma-siting item (below); they
  have not answered yet.

## 0j. Update, 2026-12-13 17:20: video-half timing; cp18 on the host

- Video half on `clk_px` fixed (c04eb81, 6db156f; 07-results.md "video half on the
  pixel clock"): small capture + `fe` top 152.56 MHz with `fe` in the region; full
  `sim/fe` 46/46, broken 24/24.
- **cp18** (`build/handoff/cp18.tgz`, netlist `build/mode_a_top_m4` from 6db156f,
  same rules as cp16) is running on the user's host; cp16 and cp17 were stopped before a
  placement finished (their results tarballs hold nothing useful).
- VM tooling: nextpnr is the Skylake + TCMalloc build (generic kept as
  `nextpnr-himbaechel.4af8fe5-generic`); yosys rebuilding through `install.sh`
  (`build/vm_tool_rebuild.log`), flags in `install.sh` (6f17b25).
- Next (user-approved): a sub-agent restructures the `edid_proxy` main state machine
  for `clk_sys` (120–131 MHz against 125), to start after the yosys rebuild.

## 0i. Update, 2026-12-13 15:50: capture timing fix; cp16 rebuilt and handed over

- HDMI receive timing fix on master (0b166b8, a66e016; 07-results.md "Capture
  clocks"): capture alone `clk_px` 160 MHz, `clk_sys` ~128.5–130.5 (passes 125;
  the `edid_proxy` main FSM is the next limiter). `fe_frame` can miss `clk_px`
  when `fe` is placed away from the capture region.
- **New `build/handoff/cp16.tgz`** (netlist `build/mode_a_top_m2` from a66e016;
  host binary `build/nextpnr-skl/obj/nextpnr-himbaechel`, sha256 `19c02a68…`,
  `-march=skylake` + TCMalloc via `rtl/h264/eval/handoff/build_host_nextpnr.sh`;
  4 jobs at once, PN/EN last; `--timing-allow-fail`). Handed to the user.
- Pending at the user's request: rebuild the VM's tooling (yosys, nextpnr)
  with `-O3 -march=skylake -mtune=skylake` and TCMalloc, now that cp16 is
  ready. TCMalloc is installed and pinned (`libgoogle-perftools-dev`).
- No sub-agents running.

## 0h. Update, 2026-12-13 14:35: cp16 built; encoder benches follow the new core

- **`build/handoff/cp16.tgz`** is built and handed to the user (host
  binary `build/nextpnr-skl/obj/nextpnr-himbaechel`, sha256 `61e8acbc…`,
  `-O3 -march=skylake`; every job has `--timing-allow-fail` so a placement
  that misses timing does not stop its router jobs). Results come back as
  `results-cp16.tgz`.
- Smoke test of that binary (capture alone, region, patience 8, routed,
  correct targets): `clk_px` 145.48 / 148.5, `clk_sys` 112.69 / 125. **The
  capture logic misses its clocks even alone**, not only from distance in
  the combined design; fixing it means pipelining in the capture RTL.
- **Encoder-half benches after the motion merge:** fast 32/32, broken
  19/19, `enc_core` 4/4, `core_ref` 1/1, `pl` 2/2 (commits `a8fa4b3`,
  `e104572`, `762b920`). The bench model now reads `ODD_MV` / `ME_RING` /
  `ME_COARSE` from the core instance; a dropped frame resets the coarse
  state (the core's `prst` does). A 64×48 P frame grew 669 → 1,127 bytes:
  legitimate. The c1c2 ring has no diagonal ±2 points, so a pure diagonal
  step-2 pan right after an IDR goes intra in the first P frame (the
  coarse search only helps from the next one). Small effect on larger
  pictures (11×9 MBs: +0.3 %). Known limitation; no action planned.
- Chroma siting agent: phase 1 committed (`fa97e29`); running the pump
  tests, ffprobe check and a `mirrorctl` change.

## 0g. Update, 2026-12-13 14:00: all fork fixes released; cp16 in preparation

- Fork `carry-di-bypass` at **`4af8fe5`** (pushed; pinned in `1160ef4`):
  `dd7d580` heap patience, `46c629ab` region legalisation, `4af8fe5`
  reload keeps the derived clocks (needs `-o xdc` on the reload command,
  as `run.sh` passes it). Checks passed on the final binary (carry test
  frames identical; capture alone full flow unchanged; reload derives the
  same 15 constraints; capture alone with the region places, 14,537
  cells inside). Region carry capacity: 1,700 chain sites in the
  rectangle, the capture `b.` cells need 657 CARRY4 (39 %): no need to
  grow it. Not run: anything on the core or the combined design.
- **Host binary:** `build/nextpnr-skl/build.sh` builds 4af8fe5 with
  `-march=skylake -mtune=skylake` (the host is a Hades Canyon NUC, Kaby
  Lake; see the auto-memory) into `build/nextpnr-skl/obj/`.
- **cp16** = `rtl/h264/eval/handoff/make_cp16.sh`: netlist
  `build/mode_a_top_m` (real top from master 9f550b6), patience 15,
  placements PR (region `b.` + `fe.`), PR65 (same + density 0.65), PN (no
  region); routers ER / ER65 / EN (box budget), AR (default on PR).
  Post-placement gates: clk_core 86, clk_px 155, clk_sys 130, clk_rd 100.
- 07-results.md still needs the fork agent's A2 region numbers and the
  "chains use half the CARRY4 sites" and "the 0.8 rule never ended a run"
  findings (in vendor/nextpnr.md and the fork hand-over).

## 0f. Update, 2026-12-13 13:45: cp15a routed; fork releases

- **Patience option released**: fork `dd7d580` (`-o heap-patience=N`,
  1–1000, default 5), installed, pinned in `9f550b6`. The fork agent
  (Opus) is now on the region-fix checks and then a new item: **a reloaded
  placement loses the derived clock constraints** (every clock timed at
  `--freq`), found in cp15a.
- **cp15a results** (draft design, `build/handoff/results-cp15a.tgz`,
  recorded in 07-results.md "cp15a"): **E50 routed the combined design**;
  `clk_core` 81.72 MHz routed (target 71.67: passes, 14 % margin), capture
  clocks fail (`clk_px` 114.55 / 148.5, `clk_sys` 109.53 / 125) on
  distance, and the router was timing them at 100 MHz (the reload bug).
  E65 was still converging on the host (2,010 at iteration 12); A65
  diverged. cp15b: no results.
- **In work for cp16**: `build/enc/synth_m.sh` synthesises and packs the
  real `mode_a_top` from merged master into `build/mode_a_top_m/` (logs
  `build/mode_a_top_m.*.log`). cp16 = that netlist, `-o heap-patience`
  ~15, beta 0.5 with and without `lut-density=0.65`, box-budget router;
  full flow for the routing jobs until the reload clock fix is installed;
  the capture region once the region fix is released.

## 0e. Update, 2026-12-13 13:25: motion work merged into master

`todo/me-combined` (tip `12b2768`) is merged into master as `f73c389`
(PLAN.md conflict resolved: both quality TODOs marked done). Master's core
now defaults to `ODD_MV=1`, `ME_RING=2`, `ME_COARSE=1` and has the −778 LUT
row-bank order. The motion agent's final figures (not re-run by the
orchestrator): all off 54/54 identical to the previous master; default
54/54 conformant, mean 134.99 cycles/MB (master 136.11, worst case +1.84);
1080p P frames crowd_run 128.30 / 128.75 (master 125.40 / 125.90), so the
1080p60 group-average requirement is 62.9 MHz against the 71.67 MHz target;
`p_refwin` + `p_s1` +37 LUT against the old master, `ltp` 13. Open: the
non-default even + coarse build reads `p_s1` depth 15 (idea in
`docs/todo-me-combined.md`); the cycle attribution is partial.
**No motion agent needs relaunching.** Running at hand-over: the post-merge
encoder-half benches (`build/enc/postmerge.sh`, output
`build/enc/postmerge.out`, per-bench logs `build/enc/postmerge_*.log`):
`enc_core`, `core_ref`, `pl` with the merged core. If `enc_core` fails
there, check whether its reference model still assumes the even search.

## 0d. Update, 2026-12-13 13:00: user accepts the odd-MV cycles

The user accepts the extra cycles of the new motion default as long as
the margins hold: the 1080p60 clock target stays 71.67 MHz, and the worst
measured case (crowd_run P frames, +~2.9 cycles/MB, ~+2 % on an IDR-10
group average) shrinks its 10 % margin to roughly 8 %; 1080p30 has about
twice the clock it needs. The motion agent was told to make the default
change (`ODD_MV=1`, `ME_RING=2`, `ME_COARSE=1`), record the cycles and
the margin, leave the cycle attribution as an optional note, and report.
So §0b's "don't merge until the user answers" is superseded: merge
`todo/me-combined` once its report checks out. The cycle rule from now
on: extra cycles are fine within the margin of the clock target;
recompute the margin whenever cycles change.

## 0c. Update, 2026-12-13 12:45: the video half is finished

The Opus video-half agent reported and stopped (final RTL `506c105`, docs
`ffd800d`; its figures): 46/46 tests and 24/24 broken-variant runs on the
final RTL; `fe_err[3]` restored as a 2-bit frame-tag check between the
two FIFOs (bench `inwr.fifo_desync`, BUG 19); drain after the last row fits
every mode's vertical blanking (1080p60 84 % margin, 1080p50 87 %; 720p,
576p, 480p need no padding rows); FCLK0 depth 10 flat; `fe_video` flat
1,116 LUT, 1,438 FF, 3.0 RAMB36 eq., 9 DSP (+67 LUT-RAM/SRL not in the LUT
column). **No video-half agent needs relaunching.**
- **Board risk it found:** with B responses 30–60 clocks late, 1080p60 is
  limited by `MAXO = 8` outstanding bursts already on ordinary rows (FIFO
  fill would reach 951 of 511). If the real HP port's write-response
  latency is that long, `MAXO` must go up, if the port accepts more
  outstanding writes. Put it on the board test list with the HP port's
  acceptance rate.
- Area ideas left (medium risk): sharing the address adder, the
  `fe_pack` header mux, `fe_csc` DSP register absorption / pre-adder.
- Both front-end results drafts now wait to be merged into
  07-results.md (§5.1).

## 0b. Update, 2026-12-13 10:00: the motion default failed its cycle gate

The motion agent (branch tip `083ae4b`) did **not** make the default
change: the chosen default (odd MVs + c1c2 + coarse) is slower than
master on 1080p P frames. Its figures, cycles/MB for P frames 1 / 2:

| build | minecraft | crowd_run |
|---|---|---|
| master | 125.45 / 126.24 | 125.40 / 125.90 |
| odd c1c2 + coarse | 125.68 / 126.78 | 128.30 / 128.75 |
| odd c1c2, coarse off | (worse) | 128.77 / 129.05 |
| even + coarse | – | 125.24 / 125.79 |

The 54-case regression mean is lower than master's (134.99 against
136.11; one case +1.84). All benches pass, all-off is identical to
master, every build is conformant. So the coarse search is neutral and
the cost is in the odd-MV path. The agent was asked to attribute the
extra cycles (probably the vertical half-sample chroma fetch and the
extra distinct candidate), remove them bit-exactly if it can, and
otherwise report the residual and the recomputed clock target. **The
user has been asked how to proceed and has not answered**: don't merge
`todo/me-combined` with the new default until they do. Merging it with
all parameters off (the −778 LUT row-bank saving, bit-exact) is
uncontroversial.

## 1. What the user wants now, in their order

1. **A fully implemented, properly working mode A design** (HDMI
   passthrough + capture front end + H.264 core + PS side), verified in
   simulation, "even if it doesn't meet timing or place and route yet".
2. **Then** placement, routing and timing closure of that design, with the
   user running long P&R jobs on their faster host from hand-off packages.
3. Every LUT counts. Cycles per macroblock must not rise (the core clock
   target is derived from them).

Decisions the user made in this session (also in PLAN.md / the docs where
noted; don't reopen them):
- **Motion search defaults: `ODD_MV = 1`, `ME_RING = 2` (the "two crosses"
  ring c1c2), `ME_COARSE = 1` (coarse search by slot sharing).** All off
  must stay identical to master's RTL; odd + c1c2 with the coarse search
  off stays a tested option. Half/quarter-pel stays a stretch item.
- Cold-start HPD: closed as not reproducible (fix kept in the RTL, off).
- The Q1/Q2 model disagreement on a (−5, 3) pan went on PLAN.md's TODO
  list; it has since been explained (ring reach), see §6.
- `collect.sh` produces **one** results tarball per hand-off package.
- **The user cleans `build/handoff/` themself. Don't delete anything
  there.** Writing new packages there is fine.
- Sub-agents: **Opus 5.5, medium effort** by default; **at most three at
  once**; **checkpoint commits** (whenever a piece passes, or every ~30
  minutes). If the plan's **"Weekly · all models"** figure passes 15 %,
  have running agents wrap up with a hand-over note, end them and
  continue with fresh ones. (It was 9 % at 08:50.)
- The user asked to be **reminded about the chroma-siting checklist
  item** (Phase 7 checklist: SPS VUI `chroma_sample_loc_type` 1) when the
  front-end integration reports in. Not done yet; nobody is working on it.

## 2. State of the work

### 2.1 Running sub-agents (Opus 5.5 medium, started ~08:50–09:00)

Stopping the orchestrating session stops them. Each was told to
checkpoint-commit and keep its hand-over note current, so a successor can
relaunch from the note alone. To relaunch one: start a fresh agent whose
prompt says "read `<its HANDOVER>` first and follow it", plus the rules in
§4. Their original briefs are summarised here; the full texts are not in
the repo.

| Agent | Works in | Hand-over note | Job |
|---|---|---|---|
| Motion search | worktree `build/wt_todo_me`, branch `todo/me-combined` | `docs/todo-me-HANDOVER.md` on that branch | Finish the checks at the tip (p_s1 / core benches for all combinations, four Verilator regressions, cycles/MB against master incl. the 1080p P-frame cases, per-block yosys, last model numbers), settle `p_s1` `ltp` 14 vs 13, then make the default change (`ODD_MV=1`, `ME_RING=2`, `ME_COARSE=1`) as its own last commit. **Must prove the new default is not slower than master; if slower, stop and report.** Does not merge. |
| Front end, encoder half | `master`: `rtl/enc/`, `sim/enc/`, `rtl/ps7/ps7_mode_a.v`, `rtl/top/mode_a_top.v` + XDC, `docs/encoder-interface.md`, `sw/pump/venc_*` | `docs/phases/data/enc/HANDOVER.md` | (1) verdict of the whole-PL bench `pl` (`build/enc/pl3.log`; explain the `core.progress: ERROR` line near time 0), get it to pass; (2) fill TBD-PL in `encoder-half.md`; (3) whole-top yosys synthesis of `mode_a_top` (`STAGE=synth TOP=mode_a_top rtl/top/area.sh`, never nextpnr); (4) cut `enc_top` area (1,805 LUT vs ~1,550 budget; excess in `enc_regs` 659 and `enc_seq` 316) without changing the register interface; measure logic depth per clock. |
| Front end, video half | `master`: `rtl/fe/`, `sim/fe/`, `docs/phases/data/fe/` | `docs/phases/data/fe/HANDOVER.md` | (1) verify the area-passed RTL completely (only 2 of 11 end-to-end tests and no broken variants had run on the final RTL at `9e5d020`); (2) drain time of the last row's 1-beat bursts against the vertical blanking of 1080p60/50, 720p60, 576p50, 480p60 with a stalling AXI port, fix if any mode is at risk; (3) FCLK0 logic depth 12 → ≤ 10; (4) check that `fe_err[3]` still does what the contract says (a header-mismatch check was removed) and that the now unregistered `frm_*` outputs are acceptable; (5) further low-risk area (~100–200 LUT). |

### 2.2 Finished or stopped agents (Fable 5.2; don't resume them, their
contexts are 450–530k tokens and very expensive to wake)

- **Q2** (odd MVs; row-bank order; merged the branches): done. Branch
  `todo/odd-mv` (tip `c2b01e1`), doc `docs/todo-q2-odd-mv.md` there.
- **Q1** (coarse search): done up to the hand-over. Branch
  `todo/coarse-me` (`e596ed2`), doc `docs/todo-q1-coarse-me.md` there.
- **Old encoder-half and video-half agents**: replaced by the Opus agents
  above.
- **Fork agent** (nextpnr: HeAP patience option, region legalisation fix):
  handed over at 09:20. Its work is on a **local** fork branch
  `wip/patience-region` in `pynq/src/nextpnr` (tip `a8b6258b`;
  `22b08df7` = `-o heap-patience=N`, `a8b6258b` = region legalisation),
  the same diff in `build/tmp_fork/wip.patch`; the submodule is clean on
  `carry-di-bypass` at the pin `95024cd`; nothing pushed, pinned or
  installed. Hand-over note:
  **`docs/prompts/fork-patience-region-HANDOVER.md`** (on master). Its
  status, as it reported:
  - **Patience commit: complete, ready to release.** Carry test frames
    identical to `95024cd` with and without carry-trim; capture alone
    with no option = patience 5 = `95024cd` (checksum `0xb339144c`);
    patience 12 ran 24 iterations against 17 with the same best
    wirelength on that small design.
  - **Region fix: works on a small reproduction** (fails on `95024cd`
    with the cp14d error after 161 s; places with the fix, 82/82
    constrained cells inside; a real failure now takes 7 s and prints a
    site report; a no-region run is bit-identical). **Not run:** the
    carry tests and the A2 capture-alone region run. The combined design
    can only be checked on the host.
  - Finding: carry chains can use only the first slice of a tile, so half
    the CARRY4 bels count (6,650 on the device, ~1,700 in the capture
    rectangle). Check the region's carry capacity against the capture
    logic's chains before the next region run.
  **No replacement fork agent has been started**: it is the next agent to
  launch when one of the three slots frees (release the patience commit
  first: cherry-pick, push the fork branch, install, pin).

### 2.3 Branches and worktrees

| Branch | Worktree | What |
|---|---|---|
| `master` | main checkout | everything else; front-end agents commit here by explicit path |
| `todo/me-combined` | `build/wt_todo_me` | the motion-search work to merge into master once the motion agent reports and you have checked it |
| `todo/odd-mv`, `todo/coarse-me` | `build/wt_todo_q2`, `build/wt_todo_q1` | superseded by `todo/me-combined`; keep (never delete branches); the worktrees can stay |
| (detached) | `build/wt_X`, `build/wt_Y` | the old Phase 7 session's; leave alone |

Nothing has been pushed from the main repo in this session. Never rename,
delete or force-push branches.

### 2.4 On the user's host / hand-off packages

- **`cp15a.tgz`, `cp15b.tgz`** in `build/handoff/` (built 2026-12-12
  23:30, `rtl/h264/eval/handoff/make_cp15.sh`): the combined **draft**
  design after the A4 fanout fixes, without (`a`, `build/mode_a_fe0`) and
  with (`b`, `build/mode_a_fe1`) the front-end stand-in. Each: two
  placements (beta 0.5 with `-o lut-density=0.65`; beta 0.5 alone), then
  three router jobs on them (box-budget and default router) in the reload
  flow. Binary: fork `95024cd` (no patience option, no region). **The
  user has been told they are ready; no results are back.** Expect one
  file per package: `results-cp15a.tgz`, `results-cp15b.tgz`, somewhere
  under `build/handoff/` (the user's naming varies: look with `ls -t`).
  They have never run with the real tool, only with a stub binary.
- Results already analysed and recorded (07-results.md): `cp12d`,
  `cp14d`, `cp12dr`, `cp14r`, earlier ones.

### 2.5 Latest word from the running agents (09:20)

- **Motion agent**: branch tip `68b5d15`; `p_s1` benches pass for all
  combinations, broken variants caught, model numbers for the default
  done. Running in the background: Verilator builds, the 54-case
  regressions, the 1080p cases and yosys (`build/h264/coarse/heavy.sh`,
  log `log/heavy.log` in its worktree) and the core benches (`b5.sh`,
  `log/b5.log`); then the default-change commit.
- **Video-half agent**: commit `d6bb073` (hand-over log only; `rtl/fe`
  unchanged). Block benches pass on the final RTL; the full end-to-end
  run was still going. **12 of 13 block-level broken variants are caught;
  BUG 7 (`fe_pack`: a lost entry does not abort the frame) is NOT caught
  by `video_ovf`**: it is investigating. It is also restoring an
  `fe_err[3]` header-tag check and fixing FCLK0 depth in a scratch copy
  (`build/fe/wip2`), and running the drain-vs-blanking bench.
- **Encoder-half agent**: commit `f5e9465` (09:13). **The whole-PL bench's
  first test (`p1`) passes** after a fix to the bench's end-of-run
  handling. `enc_top` is down from 1,805 to 1,578 LUT (counters with one
  synchronised clear); fast benches 32/32. Running in the background: the
  second whole-PL test (`p2`, log `build/enc/pl5.log`). Next: rerun
  `enc_core`, the broken variants and `pl` with the area change, the last
  ~28 LUT, whole-top synthesis.

**In-flight background jobs at hand-over** (they may or may not survive
the end of the session; check `ps` and the logs before starting them
again): the motion agent's `heavy.sh` batch and `b5.sh` core benches
(in `build/wt_todo_me/build/h264/coarse/`), the encoder half's `pl` test
`p2`, the video half's end-to-end run and drain-vs-blanking bench.

## 3. What was learned (the short version; details in the docs)

### 3.1 Place and route (docs/phases/07-results.md from "CP14" on;
docs/prompts/closure-plan-mode-a.md, status sections at the top)

- **The core alone routes.** `cp12dr`: the K65 placement of Run 4's core
  netlist routed to 0 overused wires with both routers: 70.01 MHz
  (box budget, 29 min) and 69.16 MHz (default, 12 min), against 83.27 MHz
  after placement. **Routing costs ~16 %**, so `clk_core` needs ≥ ~86 MHz
  after placement to make 71.67 MHz routed. That netlist has none of the
  later fixes (run-5 timing fixes, carry cuts, A4 fanout copies,
  row-bank order).
- **Placement quality is mostly HeAP's stop rule.** It stops after 5
  iterations without a better legal placement (`placer_heap.cc:317`).
  Same netlist: 28–29 iterations → 1.36–1.47M wirelength → 79.6–83.3 MHz;
  10 iterations → 1.77–1.91M → 63–67 MHz. Late iterations take seconds.
  Hence the fork's **patience option** (not finished).
- **`-o lut-density`** does not lower per-bin density (as many bins above
  90 % with it as without). Kept as a variant (0.65 did no harm), no more
  work planned.
- **`-o region`** (capture logic in a rectangle at x 128–183, y 0–103,
  beside the HDMI I/O) works on the capture design alone and **fails on
  the combined design**: a region-constrained capture carry chain finds no
  legal place in HeAP iteration 1 (`cp14d`). Cause, per the fork agent
  (reproduced on a small design, not observed on the combined one): the
  legaliser places the largest chains first whatever their region, a
  constrained cell searches only its rectangle, and a chain never rips up
  another chain (`chainRipup` is false for xilinx). The WIP fix legalises
  region-constrained cells first and keeps unconstrained cells off their
  sites. Without a region the capture clocks (`clk_px` 148.5, `clk_sys`
  125 MHz) fail on distance.
- **Carry capacity is half of what the log suggests.** Chains can sit only
  in the first slice of a CLB tile: 6,650 chain sites on the device, about
  1,700 in the capture rectangle. The combined design's 3,436 CARRY4 are
  52 % of the chain sites, not 25 %. Carry chains are a placement
  resource to watch, next to LUT positions.
- Router: the box-budget router (`--router2-cong-mult 0.5
  --router2-bb-budget`) got the old combined placement to a floor of
  ~3.3k overused wires; the default router diverges from ~13.5k on bad
  placements but is faster on good ones. The clock target makes no
  difference while timing fails.
- Targets after routing: `clk_core` ≥ 71.67, `clk_px` ≥ 148.5, `clk_sys`
  ≥ 125, `clk_rd`/FCLK0 ≥ 100, `tclk_g` ≥ 148.5 MHz. Post-placement gates
  used so far: 82 / 155 / 130 / 100 (82 is too low by the 16 % rule).
- The VM cannot place the core or the combined design in useful time.
  Whole-design yosys synthesis fits (~1.5 GB, ~5 min).

### 3.2 Motion search (docs/todo-results.md Q1, Q2; the branch docs)

- **Row-bank order in `p_refwin`** (`ROWBANK`, default 1): −778 LUT,
  bit-exact with master (streams, recon, cycles). It is on
  `todo/me-combined` only: **master does not have it yet**, so every
  netlist built from master is ~778 LUT larger than it will be.
- **Odd MVs** cost +642 LUT on top of that (512 of it the x mod 2
  select). With the built 8-point one-pass rings they are only good
  together with the coarse search: odd + ±1 ring alone is +24 % BD-rate
  on a real pan; odd + c1c2 alone is −6 % there but 45 % intra on a
  (−4, 2) pan against today's 12 %.
- **Coarse search by slot sharing** adds no evaluations: measured
  cycle-neutral (−0.12 cycles/MB mean) at an earlier commit, `p_coarse`
  42 LUT, `p_me` +~60. Model for the chosen default against today: real
  pan clip −26 % BD-rate, corpus crops −21 % (crowd_run) / −4 %
  (minecraft), (−4, 2) pan 12.9 % intra (today 11.8 %).
- **S1 has no spare cycles** (PLAN.md used to say room for ~5 more
  candidates): the P floor is S1-bound for inter MBs; each extra ME
  evaluation shows up in whole-MB cycles almost 1:1. Only zero-extra-
  evaluation schemes are acceptable.
- A "−34 % for odd MVs alone" figure reported mid-session was a 16-point
  two-pass search in the model, not what the RTL builds. It was corrected;
  don't reuse it.

### 3.3 Front end (docs/frontend-interface.md; the two results drafts)

- Split in two halves with a written contract. Video half `fe_video`
  (pixel clock + FCLK0): frame selection, colour conversion, 4:2:0,
  padding, MB-tiled writer with 3 input buffers. Encoder half `enc_top`
  (core clock + FCLK0 registers): feeder, reference store, NAL writer +
  index, registers (interface version 2), sequencer, soft reset.
- `hdmi_rx_board` has `CAPTURE = 2` (capture engine and PS7 outside) and
  a `vid_avi[20:0]` output; `rtl/ps7/ps7_mode_a.v` holds the one PS7 with
  HP0–3. `rtl/top/mode_a_top.v` is the real top; it elaborates, **has not
  been synthesised as a whole, never placed**.
- HP ports: HP0 audio (FCLK0), HP1 input frames (FCLK0), HP2 NAL ring
  writes + reference reads (core clock), HP3 recon writes + feeder reads
  (core clock). DDR: reference frames 0x0A800000 / 0x0AC00000, NAL ring
  0x0B000000 (16 MiB), input frames from 0x0E000000 in 4 MiB steps.
- Verified in simulation: encoder half with the real core up to 176×144
  (stream identical to the model, ffmpeg decode == reconstruction), video
  half byte-exact against its model. **Open: the whole-PL bench has not
  passed yet** (earlier runs failed on bench issues; the last was cut off
  by a rate limit; one was running at hand-over).
- Area as last reported: `fe_video` 1,106 LUT (budget ~860), `enc_top`
  without the core 1,805 (budget ~1,550).
- Risks to keep in view: the video half writes many small DDR bursts
  (16-byte luma, 8-byte chroma, up to one per ~4 FCLK0 clocks): the real
  S_AXI_HP port's acceptance rate is unverified, a **board test item**;
  HP2/HP3 on a fabric clock, four HP ports at once and IRQF2P[1] are
  untested on the board; 1080p-size frames have not been simulated end to
  end; the pump's C code was not run against the simulated registers.

## 4. How to run sub-agents here (what worked, what bit)

- **Brief each agent as if it knew nothing**: goal, the few documents to
  read (with line ranges; the big docs are 500–2,500 lines: "don't cat
  whole docs, use `grep -n '^#'` and `sed -n a,bp`"), its directories,
  what it must not touch, the gates with numbers, the rules below, and
  what the final report must contain. End with "don't claim anything you
  didn't run".
- **Fresh agents from hand-over notes beat resuming old ones.** A resumed
  agent pays for its whole history on every wake-up; three long-lived
  agents used 3 % of the weekly allowance in 25 minutes. Have agents keep
  a `HANDOVER.md` current from the start, then replace them freely.
- **Limits stop agents without warning** (5-hour and per-model). Work
  that is not committed is at risk, and a foreground simulation dies with
  the agent. So: checkpoint commits; long jobs in the background with
  output to a log file; at most three agents. Check
  `mcp__ccd_session_mgmt__get_usage` whenever an agent reports.
- **Agents report "waiting on its own background work"** many times; that
  is not a result. A real report arrives once as a hand-back message;
  after that an agent must use SendMessage to "main" to tell you more.
- **Verify before repeating a number.** Reports are model output. Twice a
  figure turned out to be something else than its label (the "−34 %",
  and "odd MVs cost −136 LUT" that was really +642 against the new
  default). Ask what exactly was measured, on which commit, with which
  parameters; check the branch tip and the commits exist; say "the
  agent's figure" when you have not re-run it.
- **Shared VM rules for every agent** (2 vCPUs, 5.8 GB, swap full):
  - `source pynq/env.sh` in every shell; everything at `nice -n 19`;
  - heavy jobs (Verilator builds, regressions, yosys, anything over
    ~300 MB) under `flock build/todo_heavy.lock <cmd>` and only with
    ≥ 1.2 GB available. The lock is for memory: tell agents not to hold
    it for a simulation that is only slow (one held it for 50 minutes and
    starved the others);
  - **never run nextpnr** except the fork agent, on small designs, one at
    a time (`pgrep -x nextpnr-himbaec`; test binaries must be named
    `nextpnr-himbaechel`), no run over ~20 min;
  - `/tmp` is a 1 GB tmpfs and fills up: scratch goes under `build/`;
  - shell `sleep` returns early here: `timeout N tail -f /dev/null`;
  - a hook blocks `rm -rf $VAR/...`: write `"${VAR:?}"/...`;
  - Icarus pitfall seen: a function in a continuous assign went stale;
  - building the fork: set `TMPDIR` under `build/` (the LTO link fills
    `/tmp`, and a failed link deletes the binary);
  - the lock queue gets long with three agents: a 3-minute build waited
    15–20 minutes. Tell agents to do lock-free work while they wait.
- **Git rules for every agent**: commit by explicit path, never
  `git add -A` (several agents share the main checkout); check
  `git status --short <file>` before editing a file someone else may
  have touched; never push the main repo; never rename/delete branches;
  commit messages end with the attribution line for the agent's model
  (`Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`). Core RTL
  changes that alter results go on a branch in a worktree until verified.
- **One editor per shared file.** When two agents needed
  `hdmi_rx_board.v`, one was made the only editor and the other sent its
  port list through the orchestrator. Do the same for `rtl/ps7/`,
  `rtl/top/`, `docs/frontend-interface.md` (the orchestrator edits the
  contract).
- **Parameter-gate everything** that changes the bitstream, with the
  default identical to master until the user decides; the gate is
  `sim/hardh264/regress.py --quick --profile new --ab` 54/54 identical in
  streams, reconstruction and per-frame cycle counts.
- Every block gets a cocotb bench, a bit-exact model where one exists,
  and a deliberately broken variant that the bench catches.

### How the user likes to be told things

- Plan-level decisions only, each with a recommendation; settle small
  things yourself and say what you chose.
- Short status tables per agent with an ETA when asked ("quick status and
  ETA"); mark ETAs as estimates. A helper that prints the state without
  reading agent transcripts: commits on master and the `todo/*` branches,
  dirty files per worktree, the fork's status, running processes, free
  memory (the previous session kept one in its scratchpad; rewrite it).
- Lead with the result, say plainly what is not verified, and admit a
  wrong earlier number at once.
- Runs of minutes on the VM; ask before anything over ~1 hour; no P&R
  just to measure Fmax; no seed sweeps; board time is the user's.
- They run host packages themself: give the tarball name, the one-line
  run command, what comes back and where to put it.

## 5. What to do next, in order

### 5.1 When each running agent reports

- **Motion agent**: check its numbers (regression identical for all-off;
  conformant for the others; cycles/MB not above master; `ltp` ≤ 13),
  then **merge `todo/me-combined` into `master`** (the user wants the
  design complete, and master needs the −778 LUT). After the merge:
  rerun the quick regression on master with the new default, update
  `docs/todo-results.md` (Q1/Q2 sections describe the state before the
  final defaults), PLAN.md §3 (motion search as built; the quality TODOs),
  `docs/h264-core.md` "as built" and `docs/h264-pframes.md`. Check that
  `rtl/h264/eval/pnr.sh`, `rtl/top/area.sh`, `formal/handoff/` file lists
  and `rtl/enc/syn/h264_core_bb.v` (a copy of the core's port list) still
  match the core. The encoder half instantiates `h264_core` with default
  parameters, so the new default reaches the design by the merge: rerun
  the encoder half's real-core benches after it (their reference is the
  model with the same parameters).
- **Encoder-half and video-half agents**: merge their results drafts
  (`docs/phases/data/enc/encoder-half.md`,
  `docs/phases/data/fe/video-half.md`) into `docs/phases/07-results.md`
  as a "Front end" section; tick the Phase 7 checklist items they close
  (`docs/phases/07-h264-1080p30.md`), update `docs/phases/README.md`
  status and PLAN.md §9 (front-end area: measured figures replace the A5
  estimate). **Remind the user about the chroma-siting item.**

### 5.2 Launch next (one slot at a time)

1. **Fork agent** (Opus): from
   `docs/prompts/fork-patience-region-HANDOVER.md`. Patience option
   first (it unblocks better placements on the host), then the region
   legalisation fix with a small reproduction, plus a fast, informative
   failure for a region-constrained cell. Release procedure: one commit
   per topic on `carry-di-bypass` as meatbag-18a, push the fork branch
   only, bump the submodule pin and `NEXTPNR_FORK_HASH` in
   `pynq/install.sh`, entries in `vendor/nextpnr.md`, keep the previous
   binary as `pynq/opt/bin/nextpnr-himbaechel.95024cd`.
2. **Chroma siting in the SPS VUI** (Phase 7 checklist): `sw/pump/h264hdr.c`,
   `sim/hardh264/h264hdr.py` (as an option; default output unchanged),
   the byte-for-byte vectors, a venc/ctrl path, the committed TS
   regression data. Ask the user whether to do it now.
3. **Whole-design checks of the real top** once the pieces are in:
   whole-top synthesis and pack-only (`rtl/top/area.sh TOP=mode_a_top`;
   pack needs nextpnr and ~2.3 GB: only when nothing else heavy runs, or
   on the host), a 1080p-size frame through `enc_top` in Verilator if it
   can be done in minutes, the pump's C code against the simulated
   registers (it has a HAL).

### 5.3 Host packages

- When `cp15a` / `cp15b` come back: read placement Fmax per clock, the
  density maps, the router curves; record in 07-results.md and the
  closure plan's status section. Compare `a` and `b` for the cost of the
  front end.
- **The next package should be the real design**: `mode_a_top`
  synthesised from master after the motion merge (so it has the −778 LUT
  and the real front end), with the fork binary that has the patience
  option (and the region option if fixed), box-budget router. Build it
  with `rtl/h264/eval/handoff/make_package.sh` (see `make_cp15.sh` for
  the place-then-route pattern: placement-only variants, then router
  variants whose 7th column names the placement). Dry-run `run.sh` and
  `collect.sh` with a stub binary before handing it over: it caught a
  real bug last time.
- Then the closure plan's phase B (`docs/prompts/closure-plan-mode-a.md`):
  B2 area candidates only as far as routing needs them.

### 5.4 Still open on the older lists

- docs/todo-results.md: S (stress harness for the new core: not started),
  F2 (formal proofs: harnesses written, runs pending, hand-off package
  preliminary), R (`repro.sh`: not run), P (fork-built passthrough
  picture: not started). All lower priority than the above; the earlier
  "TODO orchestration" session is no longer running.
- PLAN.md "Later TODOs": the (−5, 3) disagreement item can be closed with
  the explanation in §3.2 once the user agrees; the timing TODOs still
  say S2 bounds the P floor, which the Q1 measurement contradicts.
- Phase 6b exit: timing closure is still open (it is the combined
  design's closure now).

## 6. Things to be on the lookout for

- **Master is behind the branch** for the core. Any area or P&R figure
  from master before the motion merge overstates the core by ~778 LUT
  and has the old motion search.
- **Cycles/MB after the default change.** The 71.67 MHz target assumes
  today's cycles. If the motion agent reports the new default slower in
  any 1080p P-frame case, the target moves: recompute before building
  packages.
- **`p_s1` logic depth** read 14 against 13 at one commit. Depth beyond
  ~13 in the core is a timing regression waiting to show up in P&R.
- **The whole-PL bench** is the only thing exercising both halves
  together. Until it passes, "the front end works" is two halves passing
  against a contract. A `core.progress: ERROR` line at time 0 in its log
  needs an explanation.
- **Area-pass regressions in the video half**: three blocks were
  rewritten after their broken-variant runs; a contract check
  (`fe_err[3]`) may have been dropped; outputs became unregistered; the
  last-row drain got longer (needs a margin per video mode).
- **Agents quietly changing behaviour inside a boundary** while saving
  area or cycles. Ask every agent to list behaviour changes, and have the
  consumer's bench run against the change.
- **Draft top vs real top.** `cp15` and everything before it used
  `mode_a_draft_top` (core on an LFSR harness, front-end stand-in). The
  real top pulls the AXI ports towards the PS7 corner and has four HP
  ports: expect placement to differ.
- **Fork-built bitstreams**: one T2 build gave a bad passthrough picture
  on the TV (input side clean). The final bitstream needs the user's
  board check; compare with `-o carry-di-bypass=fit` if it shows.
- **Disk and memory**: `/home` was expanded to 89 GB (76 used); `/tmp`
  1 GB. Each worktree and build directory adds up. Memory is the
  bottleneck for parallel work.
- **`build/handoff/`**: the user's naming of returned files is not
  consistent (`cp12dr_results/`, `results-cp12dr.tgz` at top level).
  Look, don't assume; unpack into the scratchpad, not there.

## 7. Where things are

| What | Where |
|---|---|
| Project rules, decisions | `CLAUDE.md`, `PLAN.md` (§13 decisions log, §3 "Later TODOs") |
| Phase 7 checklist, results | `docs/phases/07-h264-1080p30.md`, `docs/phases/07-results.md` (CP14, A1–A6, cp14r, cp12d, cp14d, cp12dr at the end) |
| Closure plan | `docs/prompts/closure-plan-mode-a.md` (status sections at the top are current; the plan below them is older) |
| TODO-list results | `docs/todo-results.md` (F1, H, F2, Q2, Q1) |
| Front-end contract and interfaces | `docs/frontend-interface.md`, `docs/encoder-interface.md` (v2), `docs/capture-interface.md` |
| Front-end results drafts, hand-overs | `docs/phases/data/fe/`, `docs/phases/data/enc/` |
| Motion-search docs | on `todo/me-combined`: `docs/todo-me-HANDOVER.md`, `docs/todo-me-combined.md`, `docs/todo-q1-coarse-me.md`, `docs/todo-q2-odd-mv.md` |
| Core spec and P-frame design | `docs/h264-core.md` (as-built table AB1–AB18), `docs/h264-pframes.md` |
| Hand-off tooling | `rtl/h264/eval/handoff/` (`make_package.sh`, `run.sh`, `collect.sh`, `make_cp15.sh`, `make_cp12dr.sh`, README) |
| P&R analysis tools | `rtl/h264/eval/congestion/` (`pnr_index.py`, `lut_density.py`, `heatmap.py`, `hier_labels.py`, `region_check.py`), `rtl/h264/eval/lut_sites.py` |
| nextpnr fork | `pynq/src/nextpnr` (branch `carry-di-bypass`, pin `95024cd`), `vendor/nextpnr.md` |
| Earlier orchestrator prompts | `docs/prompts/orchestrate-*.md` (Phase 7's has the environment and tooling notes: still valid) |
| The user's standing preferences | the auto-memory index (loaded into context each session) |
