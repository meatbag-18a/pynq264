# Orchestrator hand-over: mode A, 2026-12-15 ~01:00

For the orchestrator (or any agent) that continues mode A without the context of the sessions of
2026-12-12 to 12-15. Read it with `CLAUDE.md`, PLAN.md §13 and the auto-memory index (it does not
repeat them). **§0 is the current state and supersedes everything below it where they differ;**
§§1–8 are the 2026-12-13 note (still valid for the recipe, §4's timing/area knowledge and the
watch-outs, but its state and plan are old). The dated update notes of 12-13/14 are in git history
(`git log -p -- docs/prompts/orchestrator-HANDOVER.md`). Check `git log`, `git status`, running
processes (`pgrep -af nextpnr`, check each process's cwd: other projects share the VM) and
`ls -t build/handoff/` before relying on any state.

## 0. Current state (2026-12-15 ~01:00; update 12-15 ~10:00 first)

### 0.0 Update 2026-12-15 ~10:00 (supersedes 0.1/0.2 where they differ)
- **cp25 results** (snapshot 08:31, `build/results-cp25-0833/`, recorded in 07-results "cp25"): P0 done;
  after placement clk_core 76.42 (honest, all DSPs timed), clk_px 138.48 (one path, fixed in d7996ee),
  clk_sys 159.95, aclk 111.97. E0 at iteration 20 with 5,055 overused wires, falling ~100/iteration.
  E0 ended by run.sh's stop rule at iteration 28 (minimum 5,055 at 20, then rising to 6,666); A0
  started 10:23. cp26 launched on the host 12-15 ~10:40; the user expects to shut the host down
  after PA. Resume: `VARIANTS="EA PB P0 EB E0" STALL_ROUTE_MIN=1440 ./run.sh` (PA's out/PA/exit = 0 is
  reused; killed jobs restart from scratch).
- **Congestion is core through-traffic**, not density (hot rectangle x 8–64, y 56–112 is 40–60 % full;
  core blocks spread over the whole chip). Lever chosen: a **core floorplan** (soft regions); an agent
  is designing two variants (coarse A, finer B) in rtl/h264/eval/floorplan/ with a pack-only check.
- **cp26 built** (`build/handoff/cp26.tgz`, sha256 d6899b3d…, `rtl/h264/eval/handoff/make_cp26.sh`): netlist
  `build/areafix/cp26_dsp` (master d7996ee, SAD_DSP + PACC_DSP; 33,728 LUT), same binary (ab23b1cd…) and
  chipdb (6a519eeb…) as cp25. Floorplans from 07-results "cp26 core floorplan" (e1d513f; both matched
  in the fork with no region warnings, not placed). Jobs: PA (plan A) alone, then EA (4 threads), PB,
  P0 (no core plan, control), EB, E0 (2 threads), up to 4 at once. `STALL_ROUTE_MIN=1440 ./run.sh`.
  Ran 12-15 10:43: PA failed to legalise (nested regions), PB placed (clk_px 200, clk_core 79.7, aclk
  80.8 from a spread ps.cap), EB routing; see 07-results "cp26".
- **Gates relaxed (user, 12-15, PLAN §13):** FCLK0 down to 71.43 MHz (IO PLL / 14; bitstream.sh names the
  pump divider), clk_core down to 63.31 MHz (1080p60, no margin). cp26 EB (plan B) is routing fast (11,763
  overused at iteration 5, ~6 min/iteration) and is now a bitstream candidate; P0 stopped by the user.
- **cp27** (12-15 12:52–14:53): R1–R3 router variants on PB all worse than EB (best 1,935); P4 (plan D93)
  failed in the fork's region legaliser (FF not placed with 7,243 free sites). An agent is fixing the
  legaliser on fork branch `region-legalise-fallback` and building build/nextpnr-cp28/. **cp28 built**
  (`build/handoff/cp28.tgz`, sha256 bd78ccb4…): S1–S4 router variants on PB (growth 0.25/0.35/0.5/0.5 +
  40-tile box). **cp28 rebuilt 17:43** (sha256 a109829d…) with the fixed binary
  (build/nextpnr-cp28/obj/nextpnr-himbaechel, fork 87b44d4c, sha 86d10b50…; not pinned, not pushed): P5
  (plan D93) alone, E5 alone, then S1–S4. The fix agent's regression runs were still going at build time.
- **cp26 EB** reached 691 overused wires (iteration 27), then rose: the overlap of plan B's P-cluster and
  u_x regions (07-results "cp26"). **cp27 rebuilt** (`build/handoff/cp27.tgz`, sha256 b0e130bb…): R1–R3
  route PB's shipped placement with other router settings; P4/E4 = plan D93 (u_x region off the P
  cluster). Any job that routes: `rtl/top/bitstream.sh` (relaxed gates).
- cp24 `E0n`: status not reported by the user yet.


- **Standing trigger (user, 12-15):** when `rtl/top/bitstream.sh` first writes a mode A bitstream, ask the
  user to approve the upstream control-set legaliser PR work; on a yes, send
  `docs/prompts/upstream-ctrlset-legaliser-PR-brief.md` to one parallel-nextpnr session. Not before.

- **TV drop-out fix (12-15, user decisions in PLAN §13):** the survey agent implements §7 of
  docs/phases/03-dropout-survey.md on master (99 ms HPD qualification, lock filter, TX reset split, diag),
  builds the passthrough bitstream on the VM and the mode A netlist build/areafix/cp29_dsp; the orchestrator
  packages cp29 (mode A with the fixes) from it. Done 19:34: fixes 547ddd4 + 0314962 (benches pass),
  passthrough image build/h3/hdmi_passthrough_top_0314962_orig.bit (sha256 369d0320…, all clocks pass, original
  nextpnr; the fork build fails timing), mode A synth build/areafix/cp29_dsp (+383 LUT, +747 FF, mostly diag).
  **cp29 built** (`build/handoff/cp29.tgz`, sha256 e02c2be5…, `make_cp29.sh`): P5 (D93) alone, E5 alone, then PC
  (plan C) and S1–S4 on it; binary 87b44d4c. cp28 never ran. **Rebuilt 20:03 without the diag counters** (3244b68, mode A DIAG = 0:
  +44 LUT / +41 FF over cp26), sha256 5633fae6…. The fork's passthrough timing failure was its placement, not
  its router or delay model (03-dropout-survey §8.x: the fork routes the original's placement at 174/140 MHz).
- **cp29 P5 hung** in placer1's refinement (vendor/nextpnr.md `sa-region-window`); fixed (6241cf2d) and P5's
  placement restored from the user's core dump with `-o place-from` (4ed0f189, pinned). **cp29 rebuilt 21:13**
  (sha256 f38e34f6…): ships the refined P5 placement (clk_core 85.11, clk_px 201.37, clk_sys 163.37, aclk
  100.63 after placement); E5 alone, then S1–S4 on it. Branches `sa-region-window` and `region-legalise-fallback`
  are local only.

- **FIRST BITSTREAM (12-15 21:38):** cp29 E5 routed (0 overused at iteration 34); clk_core 74.88, aclk 83.02 →
  FCLK0 / 13 = 76.92 MHz (pump updated). `build/bit/results-cp29-E5/mode_a_top.bit` (fc2f4f87…). Next: board
  bring-up (§6 item 6). Upstream PR agent started 12-15 ~21:44 with the user's OK (brief below).
- **Board IP is now 192.168.2.254/24** (user; host 192.168.2.100). **Board test package**
  `build/handoff/bt29.tgz` (`tools/boardtest/make_bt.sh`; run.sh: JTAG load of the cp29 E5 bitstream + pump,
  mirrorctl mode A recording at 20 Mb/s, check_ts, results-bt29.tgz).

- **Colours** (12-15): too dark / oversaturated / washed out in the board recordings. Suspected: full-range
  RGB from the PC taken as limited by `fe_frame` (CEA-861 default for 1080p60). bt31 `run.sh --pattern`
  and the new `fe_in`/`fe_in_range` status keys decide. TODO in PLAN "Later TODOs (HDMI)": an
  `in_range=auto|full|limited` override via reserved `FE_CFG[3:2]` (new bitstream, no floorplan change).
- **Rate control** (12-15): IDR QP pumping ("popping") fixed in 2d15f87 (agent); bt31 carries it.

### 0.1 On the user's host
- **cp25** (`build/handoff/cp25.tgz`, sha256 c3571228…, `rtl/h264/eval/handoff/make_cp25.sh`):
  the first package whose post-placement timing is trustworthy for DSP paths. Netlist
  `build/areafix/cp25_dsp` (master bea944a, `CORE_DEFS='-DSAD_DSP -DPACC_DSP'`; 33,622 LUT, 82 DSP,
  3,224 CARRY4, 63+6 RAMB); nextpnr host binary `build/nextpnr-cp25/obj/nextpnr-himbaechel`
  (fork 286bb6a6, sha ab23b1cd…, debug info kept); chipdb `build/chipdb/chipdb-xc7z020clg400-1-dspsdf.bin`
  (6a519eeb…; the P0 log must say "DSP48E1 timing: X-Ray SDF, 168 fragments, slow-corner derate 1.070").
  Jobs: P0 → E0 first and alone (capture region `b.`/`fe.` from x 119, `-o lut-density=0.72`; E0
  `--router2-cong-mult 0.5 --router2-bb-budget --router2-stale-skip pop --router2-partition-box pins
  --router2-partition-levels 2 --router2-spec-batch 8 --threads 4`), then A0 (default router + the same
  flags). Run with `STALL_ROUTE_MIN=1440 ./run.sh`. **Not yet confirmed started** — ask the user.
- **cp24 `E0n`** (cp24's P0 placement re-routed with `build/handoff/cp24mig.tgz`'s binary and
  `rerun_e0.sh`, output cp24/out/E0n): routability test only (cp24 used the stopgap DSP table, its
  timing numbers are meaningless). Overused wires 87,648 → 59,010 at iteration 2 in 16 min (cp23's E0
  took 2 h+ to iteration 2). Suggested: let it run alongside cp25 until cp25 reaches E0, then stop it
  unless it is clearly converging.
- Results come back as `build/handoff/results-cpNN.tgz` (overwritten each time); unpack under build/
  or the scratchpad, never into build/handoff (the user cleans that directory).

### 0.2 What to do next, in order
1. **Read cp25's results** when they arrive: post-placement clocks per domain (the first honest
   `clk_core`; cp24's 45.99 was an artefact of the stopgap DSP table), the 200 worst paths
   (`out/P0/place_metrics.txt`; map anonymous `$auto$ff.cc:…slice$N` cells to source through the
   netlist's `src` attributes, see build/qfix/map.py), router overuse per iteration, density map.
   Record in docs/phases/07-results.md.
2. If a router reaches **0 overused wires**: `rtl/top/bitstream.sh <unpacked results dir> <job>` (refuses
   unless routing finished and every clock meets its target: clk_core 71.67, clk_px/tclk_g 148.5,
   clk_sys 125, FCLK0 90.91 — or 83.33 with a warning, which only needs the pump's FCLK0 divider set
   to 12, no new P&R). Then board bring-up with the user (§6 item 6 below is still the plan).
3. If timing fails: fix the real worst paths (depth per endpoint with `rtl/h264/eval/fanout/wsta.py`,
   never deeper; §4.2 structures stay). Candidates already flagged: the `p_refwin.v:387` DSPs (A
   register → P, no PREG, then `+ (k<m)` → `l_ra`) and `p_refwin.v:291` — re-check them with the precise
   DSP timing first.
4. If routing stalls (cp23's routers plateaued at ~12k overused wires; cp24's start ~88–90k regardless
   of density): the remaining overuse looks DSP-bus related (parallel-nextpnr's analysis of cp23 E0:
   the slowest nets were `psad_*` into the SAD DSPs and multiplier nets, long fanout-1 hops,
   pin-access hotspots at y≈100–111). Levers: DSP-adjacent placement (regions for the SAD/quantiser
   logic near their DSP columns), using DSP input/output registers to break buses, lut-density tuning.
5. **Ask the user** before pushing: the fork branches (`lut-density-legalise`, `lut-density-on-fast`,
   `lut-density-on-fast2`, `dsp-sdf-timing`, `cp25-nextpnr`, `region-legalise-fallback`) exist only in this
   machine's submodule (`pynq/src/nextpnr`); the main repo pins 87b44d4c (1df053e). A reboot is fine (install.sh uses the
   local checkout); a fresh clone is not. Push as meatbag-18a only with the user's OK.

### 0.3 What changed in the toolchain on 12-14/15 (all documented in vendor/nextpnr.md)
- **DSP timing was missing entirely before cp24**: the chipdb had no DSP48E1 arcs, so every
  `clk_core`/`clk_px` figure up to cp23 excluded every path through a DSP (all 82, incl. inferred
  multipliers since long before SAD_DSP). Option 1 (cp24): `rtl/h264/eval/timing-cal/` dsp-only cal
  table (6f070d5) — pessimistic for registered DSPs. **Option 2 (cp25)**: per-configuration DSP timing
  from X-Ray's DSP SDF (fork `dsp-sdf-timing`, agent F; derate 1.07 on slow-corner figures,
  `-o dsp-timing=sdf|cal`, `-o dsp-timing-derate=F`; warns on any untimed DSP pin; all 82 DSPs map).
- **Density legaliser** (fork `lut-density-legalise`, agent D): `-o lut-density=F` now also limits
  HeAP's strict legaliser and SA refinement (default `-o lut-density-limit=singles`). On cp24 the core
  bins went from 80–100 % to mostly 50–80 %; router iteration-1 overuse did not drop.
- **parallel-nextpnr** (`~/projects/parallel-nextpnr`, another Claude session, read only for us; remote
  `pnfast` in the submodule with push disabled): router2 speed-ups (2.56× on cp23's congested state)
  and new defaults (pop, pins partitioning L2, spec-batch 8); a checkpoint tool that moves a running
  router onto a newer binary (`bench/checkpoint/launch.py`, copy in cp24mig). Its orchestrator messages
  this session with decisions the user makes there.
- **Packaging**: `make_package.sh` takes `CHIPDB=`; host binaries are built by copies of
  `build_host_nextpnr.sh` per branch (`build/nextpnr-cp24m/`, `build/nextpnr-cp25/`: Skylake, LTO,
  TCMalloc, debug info, empty device list, under the heavy lock).

### 0.4 RTL changes on 12-13/14/15 (all on master, each with its gates; see 07-results)
Capture side (clk_px/clk_sys/FCLK0): hdmi_pkt_parse 6458d20 + ACR 969544f, pts_sync ec8d015, fe_frame
b554511, fe_video vrst_p df10882, fe_pack 84b7d5c, fe_ds 413d9f3, fe_csc 406bf3f, hdmi_rx_board rescan
8480785, hdmi_rx_core dsk_rst 7105949, rx_deskew bb30642 (cycle-identical to before dcb9852), cap_audio
dfifo BRAM 14d3c69 + avail/fl registers e5b22ed. FCLK0 90.91 MHz (pump sets it at boot, fdd2c12).
Core: h264_cavlc skid stage 7b55444, SAD_DSP 12c0b93, mbwriter BRAM 5d4392e, s2_ipred R split e933704,
PACC_DSP ec9691c, s2_quant Qs/Db stages 32d7332 (1080p60 now needs 63.31 MHz vs 71.67). Overnight full
suites on bb30642 all passed (a5a82f9). The audio_e2e "stale sample" was a bench bug (a02547e).

### 0.5 Rules and lessons from these sessions (also in memory)
- **VM memory**: it OOM-crashed twice. One heavy process at a time under `flock build/todo_heavy.lock`,
  MemAvailable ≥ 1.5 GB (2 GB for builds/whole-top synth, 3 GB for chipdb generation); nextpnr builds
  only the binary target at -j2 with an empty Xilinx device list (no pypy chipdb generation); run
  chains stop at the first failure; a silence watchdog on long runs. The root fs resets on reboot:
  rerun `pynq/install.sh debs` if a binary can't find libtcmalloc. `/tmp` is a 1 GB tmpfs (keep scratch
  under build/). /home was full once (the user enlarged it).
- **Timing/area rules** (user): a timing fix never deepens logic, judged per endpoint with wsta.py;
  area work keeps critical/near-critical paths no slower. Run a control synth when ltp moves (abc9
  noise ±2 levels).
- **Agents**: Opus 5.5 medium, at most three, fresh agents with complete briefs (file paths, line
  ranges, data locations) so they don't re-explore; checkpoint commits; report to "main". Plan usage:
  weekly all-models was 58 % at 12-14 23:30.
- **Host packages**: the first attempt alone, then the rest; `STALL_ROUTE_MIN` raised for long routes
  (cp23's E0 was killed by the default 180 min watchdog mid-iteration).
- Open TODO in PLAN.md (tooling): yosys `xilinx_dsp` asserts in the abc9 + flatten flow (bea944a).


## 1. Goal and the user's decisions

Mode A (H.264 capture) must become a **working bitstream**: HDMI 1080p60
passthrough bit-exact, plus the capture front end, the H.264 core and the
PS side, placed, routed and meeting timing with the open toolchain, then
brought up on the board by the user.

Decisions made in these sessions (also recorded in the docs; don't reopen):
- Motion search default: `ODD_MV = 1`, `ME_RING = 2` (c1c2), `ME_COARSE = 1`.
  All off stays identical to the old master; extra cycles are acceptable
  **within the 71.67 MHz clock target's margin** (recompute the margin when
  cycles change: the 1080p60 group-average requirement is now 62.9 MHz on
  crowd_run).
- The SPS VUI signals chroma sample location type 1 (always on in the pump).
- 1080p60 passthrough is a hard requirement, so `clk_px` = 148.5 MHz is not
  negotiable (1080p30 input would pass easily; the user may consider it
  later, not now).
- Host packages: at most **4 concurrent jobs**, control placement last,
  one results tarball, binary built for the host CPU (see the memory note
  on the Hades Canyon NUC: `-O3 -march=skylake -mtune=skylake`, LTO,
  TCMalloc; FMA non-determinism accepted).
- The user wants speed on the critical path: targeted benches first, full
  suites in the background afterwards, quick packages.
- Standing preferences (memory): sub-agents on Opus 5.5 medium, at most
  three, checkpoint commits; plan-level questions only; no P&R just for
  Fmax; the user cleans `build/handoff/` themself.

## 2. State

### 2.1 The design (master)

| Part | State | Where |
|---|---|---|
| H.264 core | conformant; motion defaults above merged (f73c389); all-off identical to the old master; 54-case regression mean 134.99 cycles/MB | `rtl/h264/`, `docs/todo-me-combined.md` |
| Video half `fe_video` | 46/46 tests, 24/24 broken variants; ~1,135 LUT after the two `clk_px` fixes | `rtl/fe/`, 07-results "Front end" |
| Encoder half `enc_top` | fast 32/32, `enc_core` 4/4, `core_ref` 1/1, broken 19/19, whole-PL `pl` 2/2 (with the new core defaults); 1,513 LUT | `rtl/enc/`, 07-results "Front end" |
| Real top `mode_a_top` | synthesises; pack upper bound 41,054 LUT positions (77.2 %, at 9f550b6) | `rtl/top/mode_a_top.v` |
| PS (pump), `mirrorctl` | host-tested; encoder interface v2; chroma siting | `sw/pump/`, `mirrorctl/` |
| HDMI receive timing | `clk_px` and `clk_sys` fixes (0b166b8, a66e016) | `rtl/hdmi/` |
| Video half timing | c04eb81, 6db156f | `rtl/fe/` |

Everything is verified in simulation only. Nothing of mode A has run on the
board.

### 2.2 Place and route

- **cp19 is running on the user's host** (started ~18:35): netlist
  `build/mode_a_top_m5` (master 5b32de4: everything through the EDID fix),
  package `build/handoff/cp19.tgz` (`rtl/h264/eval/handoff/make_cp19.sh`).
  The first attempt P0 → E0 (capture region on `b.` and `fe.`, beta 0.5,
  patience 15, box-budget router) runs alone; then P1/E1
  (`-o lut-density=0.65`), P2/E2 (beta 0.45), A0 (default router on P0),
  4 at a time; the control PN / EN last. Carry-trim, `--timing-allow-fail`.
  The user collects as soon as E0 ends and brings back `results-cp19.tgz`
  (somewhere under `build/handoff/`: look with `ls -t`). Expect E0's
  placement in ~1.5 h (cp18's identical one took 93 min) and routing after
  it; **expect `clk_core` short of 71.67** (cp18's placement: 68.91 before
  routing) until §6 item 3 lands.
- cp18 (stopped after one placement; 07-results "cp18") is the first data
  on the real top; cp16 and cp17 were stopped before a placement finished.
- Best routed result so far: **cp15a E50** (the *draft* top, no front end,
  fork 95024cd): routed to 0 overused wires; `clk_core` 81.72 MHz (target
  71.67). Its capture clocks failed, partly because the old reload flow
  timed every clock at 100 MHz (fixed since).
- Small test top for the capture side: `build/capfix/fe/cap_fe_top.v`
  (capture logic + `fe_video`, ports on LFSRs). Route recipe:
  `build/edidfix/route.sh` (seed via `SEED`; netlist `build/edidfix/syn/`;
  re-synthesise as `build/fefix/syn2/script.ys` does). Latest, master
  b1329ab, region on `b.` and `fe.`: seed 1 `clk_px` 153.70 / `clk_sys`
  143.23 / FCLK0 114.03; seed 2 130.51 / 142.09 / 100.68 MHz. Variance between
  seeds is large on `clk_px` and FCLK0: judge changes on both seeds.

### 2.3 Running at hand-over

- Nothing. No sub-agents, no jobs on the VM. The EDID proxy work is done
  (b1329ab). The two next RTL items (§6 items 2 and 3) are not started: the
  user leaves them to the next orchestrator.

### 2.4 Tools on the VM and for the host

- VM yosys (0.71+, b4c586fd3) and VM nextpnr (fork 4af8fe5) are built with
  `-O3 -march=skylake -mtune=skylake` and TCMalloc; `pynq/install.sh`
  carries the flags (step keys include them). The generic nextpnr is kept
  as `pynq/opt/bin/nextpnr-himbaechel.4af8fe5-generic`. TCMalloc is
  `libgoogle-perftools-dev=2.16-1` in `pynq/debs.txt`.
- Host binary: `rtl/h264/eval/handoff/build_host_nextpnr.sh` →
  `build/nextpnr-skl/obj/nextpnr-himbaechel` (needs
  `libtcmalloc-minimal4t64` on the host, installed by the user).
- nextpnr fork (`pynq/src/nextpnr`, branch `carry-di-bypass`, pin
  4af8fe5; `vendor/nextpnr.md`): options `-o carry-trim=on`,
  `-o heap-patience=N` (HeAP's stall limit; default 5),
  `-o region=<prefix>:x0,y0,x1,y1` (soft regions; region-constrained cells
  legalised first), `-o lut-density=F` (spreader target; does not lower
  per-bin density in practice); a reloaded placement keeps the derived
  clocks (`--no-pack --no-place` with `-o xdc`).

## 3. How a host package is made (the recipe)

1. Synthesise the real top from master:
   `TOP=mode_a_top OUT=build/<dir> STAGE=synth rtl/top/area.sh` under
   `flock build/todo_heavy.lock` (`TMPDIR` under `build/`). ~4–7 min alone,
   ~20 min when the VM is busy.
2. The XDC: synth-only does not write it; `cat constraints/pynq_z1_hdmi.xdc
   rtl/top/pynq_z1_mode_a.xdc > build/<dir>/top.xdc`.
3. `TAG=cpNN NETLIST=build/<dir> rtl/h264/eval/handoff/make_cp16.sh`
   (binary default: the host build). Check the MANIFEST, `PARALLEL` (4),
   `ROUTE_ARGS`, `ROUTE_VARIANTS` (8th column = group), and that the netlist
   came from the intended commit (`synth.rev`; for a single changed flip-flop
   compare `synth.stat` cell counts: names are hidden in the flat netlist).
4. Tell the user the tarball, the `sha256sum -c` line, the run line, and
   what comes back. If the runner changed, dry-run it with a stub binary
   first (it has caught real bugs twice).

## 4. Timing and area knowledge (read before changing RTL)

### 4.1 Clocks and targets (routed)

| Clock | Domain | Target | Note |
|---|---|---:|---|
| `clk_core` | H.264 core + encoder half | 71.67 MHz | 1080p60 group average + 10 %; 1080p30 needs ~36 |
| `clk_px` | HDMI receive, audio decode, video half's pixel side | 148.5 MHz | fixed by HDMI 1080p60 |
| `tclk_g` | TMDS byte clock, passthrough | 148.5 MHz | comfortable (≥ 300) |
| `clk_sys` | 125 MHz system: EDID proxy, eye-scan control | 125 MHz | the tightest now |
| FCLK0 (`aclk`, `clk_rd`) | PS7 side: registers, HP1 writes of the video half, audio capture | 100 MHz | 115–128 |

- **Routing is 60–80 % of every critical path.** Distance and fanout decide
  timing more than logic depth. Post-placement estimates are optimistic:
  the core lost 16 % (core alone) and 9 % (combined) from placement to
  routing; aim for ≥ ~86 MHz `clk_core` after placement.
- `clk_sys` and FCLK0 move ±5–10 MHz between routes with no logic change:
  judge a change on two seeds, not one.

### 4.2 Fixes that must not be undone

Each of these looks like something an area pass or a "cleanup" would
remove. Don't, unless the same timing is shown on a route.

**Register copies that yosys would merge.** yosys `opt_merge` merges
identical flip-flops (`keep` does not stop it). Copies therefore are either
FDRE primitives under `SYNTHESIS` or registers with a different D function
that produces the same sequence:
- `p_refwin`: `p_refwin_rep` FDRE copies of the write-stage address/data per
  BRAM group and of `{l5_m, l5_y2}` per output row, `l4_s` copies per row
  bank (6f84eac, f6ae6e7). `l4_s` written as a shift operator cost +257
  LUT; the flat per-word select is the cheap form.
- `s2_ldc`: `s2_ldc_rep` copies of `hcol` / `hrow` / `rnd` per consumer
  group (fec61a0).
- `s1_intra`: `win[2]` copies per block column (`win2_k`, counting on its
  own value) (f6ae6e7).
- `p_me` current-MB store in four banks with per-bank address copies
  (`ly_tag_rep`, `s1_row_rep`), `p_mc` `sl` copies (beb2d46).
- `s2_ipred`: `lseq[0]` copies per register group, `kpar` in LUT-RAM with a
  stored top-sum (7a61e53, 6f84eac).
- `h264_coefbuf`: registered `mi_ready`, two copies of `ir` (398d27e).
- Capture side: registered control copies in the island decoder and audio
  (`ld_c`, `rc_c`, `se_c`, per-subpacket `pkt_valid` copies) (1466527).
- `fe_video`: `vrst_f`, a second video-reset flop for the two FIFO write
  sides, D = `vrst_cnt != 31` (6db156f). +12 MHz on `clk_px`.

**Pipeline stages and registered decisions:**
- `h264_cavlc` analysis stage restructured (39a3716); `s2_inv` reader with
  registered candidate set (40170b9; latency L 18 → 19); `s1_intra`
  decision registers (53199ae, 398d27e); `s2_ldc` 4-wide DC Hadamard
  (5122988).
- `s2_quant` Qs stage and Db stage (32d7332): Qs registers the shifted values and per-lane
  nonzero flags (from a registered mask `qd_msk = ~0 << sh`, not from the shifted value);
  Db holds the dequant product in the DSP P register (PREG=1) before the scale step. qe_*
  +1, dq_* +2 clocks. Merging them back recreates cp24's worst path (23.2 ns).
- `h264_cavlc` V stage is a two-entry skid (7b55444): the ready seen by U,
  W, T and C is `!x_valid` (a register), not the S-stage `s_rdy` chain that
  was cp18's worst `clk_core` path (13 hops). Removing it brings the
  9-level combinational ready chain back. Cycle counts differ slightly from
  the A/B reference before it (mean +0.004 cycles/MB; bytes identical).
- `rx_lane_align`: the eye map is LUT-RAM (ad268cd) and the search reads
  it **one clock ahead** into a register `gbit` with a separate read address
  (0b166b8). Outputs are clock-identical; the passthrough depends on this
  module, so any change needs the lane-align equivalence bench
  (`build/hdmi/lane_align_eq`, seeds 1–8).
- `edid_proxy`: the "fits" compares are constant compares; the
  standard-timing threshold and two `b1s` tests are registered in an
  existing wait clock (0b166b8, a66e016); the main state machine is one-hot
  (below).
- `fe_frame`: the frame decision is `ok_r && csc_ready`, `ok_r` registered
  one clock before the first pixel (c04eb81).
- `edid_proxy`: the main state machine `mst` is **one-hot** (24 bits,
  b1329ab). yosys does not recode a state register that has an init value,
  so a binary `mst` costs 4–5 LUT levels on every state test (`clk_sys`
  101–123 → 142–143 MHz). Keep it one-hot.
- Audio/island decoder: one extra tap pipeline stage (1466527).

**Carry-chain cuts (area, timing-neutral or better):** `s1_sad64` pair sums
without a sign chain (87f95c1, AB18), `s2_inv` recon clip as bit tests
(ff7193d), `p_me` candidate clip as bit tests (2426477), `h264_mbwriter` nC
average (d2a1c6b). Background: carry chains use only the first slice of a
CLB tile, so the device has 6,650 chain sites (not 13,300); the combined
design's ~3,700 CARRY4 use about half of them.

**Area structures (agent C):** `s1_sad64` under `SAD_DSP` (12c0b93): stage 3 as two `keep`
row-pair sums (the single 8-operand sum maps one LUT level deeper behind the DSP outputs);
`h264_mbwriter` topmem (5d4392e) is read in S_REC into the block RAM's latch and copied to the
`t_ctx` flip-flop in S_CTX: don't read it in S_CTX directly (BRAM clock-to-out in front of the nC
logic).

**Clocking:** one sysclk MMCM generates 200 MHz and the core clock (70fe0fa).

### 4.3 Area: where it stands and what was already tried

- Device: 53,200 LUT positions. Real top pack upper bound 41,054 (77.2 %),
  lower bound 25,408. The draft without a front end (70.3 %) placed at
  ~63 % and routed. Per-bin density, not the total, blocks routing: the
  placer fills bins to 90–100 % and leaves parts of the die empty.
- Big wins already taken: Phase 6b A1/A2 (buffers to BRAM, 4-wide luma DC);
  carry-trim in the fork (−2,000 positions); `p_refwin` row-bank order
  (`ROWBANK`, −778 LUT, bit-exact, 6570da0); `enc_top` counters with a
  single synchronous clear each (−292 LUT; yosys spends a LUT per bit on
  registers with two clears); `fe_video` area pass (1,729 → 1,106 LUT).
- **Rejected or not worth it:** yosys mapping of small `$alu` to LUTs;
  CAVLC V→S register (changes cycle counts); `l4_s` copies with a shift
  operator; reading `enc_regs` configuration back from BRAM (−49 LUT before
  the write path); MUXF7/F8 read multiplexer (−31 net); comparing fewer mode
  bits in `fe_frame` (changes behaviour).
- Candidates not done (closure plan phase B2): remaining LUT-RAM → BRAM;
  small adders into DSP48 SIMD (check nextpnr/prjxray support first);
  carry-out through `OUTMUX.CY`; narrower HDMI counters; `fe_video`
  medium-risk ideas (shared address adder, `fe_pack` header mux, `fe_csc`
  DSP register absorption); the `enc_regs` read multiplexer (~340 LUT).
- **Rules for an area change:** bit-exact (the core: `sim/hardh264/regress.py
  --quick --profile new --ab` 54/54 identical including cycle counts; the
  front end: its benches and broken variants); logic depth per clock domain
  not worse (`rtl/fe/syn.sh`, `rtl/enc/syn/depth.py`, per-block yosys `ltp`
  for the core); and none of §4.2 removed. Timing before area: spend LUTs
  and FFs on pipelining and copies when a path needs it (decision D9).
- **Block `ltp` moves ±2 with no logic change** (abc9 maps for the block's
  worst delay, then trades depth for area up to it everywhere else; a
  LUT6+MUXF7+MUXF8 counts as 3). A control synth of master `h264_cavlc` with
  an equivalent rewrite moved endpoints by up to 254 ps. Judge depth per
  endpoint: `rtl/h264/eval/fanout/wsta.py CELLS_SIM JSON` (the cells' `specify`
  delays, no routing; `DUMP=` writes all endpoints for a comparison).
  The core's A/B reference for cycle counts is a model at or after 7b55444.

### 4.4 How to check a timing change quickly on the VM

- Capture side: route `cap_fe_top` (recipe in §2.2), region on `b.` and
  `fe.`, two seeds; compare `clk_px`, `clk_sys`, FCLK0 against §2.2's
  reference. ~10–20 min per route on the VM.
- The core and the full design cannot be placed on the VM (hours); use a
  host package.
- nextpnr's report shows only the worst path per clock: fix, re-route, read
  the next one.

## 5. Sub-agents and the VM

- Brief each agent as if it knew nothing: goal, the few documents with line
  ranges, its files and what it must not touch, gates with numbers, these
  rules, and the final report's content; end with "don't claim anything you
  didn't run". Fresh agents from hand-over notes are far cheaper than
  resuming old ones.
- Limits stop agents without warning: checkpoint commits, long jobs in the
  background with log files, at most three agents. Check plan usage when an
  agent reports; past 15 % of "Weekly · all models", have agents wrap up and
  continue with fresh ones.
- VM: 2 vCPUs, 5.8 GB, swap full. `nice -n 19`; heavy jobs (yosys, nextpnr,
  Verilator, regressions) under `flock build/todo_heavy.lock` with ≥ 1.2 GB
  free; the lock is for memory, not for slow small simulations. Never place
  the core or the full design on the VM. `/tmp` is a 1 GB tmpfs: scratch
  under `build/`. Shell `sleep` returns early (`timeout N tail -f
  /dev/null`). `rm -rf "${VAR:?}"/...` (a hook blocks the unguarded form).
  Don't `source pynq/install.sh`: it runs the whole install.
- Git: commit by explicit path, never `git add -A`; never push the main
  repo; never rename or delete branches; one editor per shared file
  (`hdmi_rx_board.v`, `rtl/ps7/`, `rtl/top/`, `docs/frontend-interface.md`
  go through the orchestrator).
- Reports are model output: verify the commit and the key number before
  repeating it; say "the agent's figure" otherwise.

## 6. Remaining Phase 7 work, in order

1. **EDID proxy state machine: done** (b1329ab, see the update at the top).
   cp19 replaced cp18 on the host.
2. **Audio packet parser on `clk_px` (TODO, the next timing fix to do while
   cp19 runs).** `rtl/hdmi/hdmi_pkt_parse.v` (instance `b.aud.a.dec.parse`,
   pixel clock, 148.5 MHz) is the recurring worst `clk_px` path once the
   lane aligner and the video half were fixed:
   - `cap_fe_top`, `b.` + `fe.` in the region, master b1329ab, seed 2:
     `clk_px` 130.51 MHz, limiter `b.aud.a.dec.parse.step[2]`, 1.78 ns logic
     and 5.88 ns routing (seed 1 passed at 153.70);
   - earlier, with `fe` outside the region: `hdmi_pkt_parse.v:319` (`rs`),
     7.15 ns, 6.0 ns routing;
   - after the HDMI receive fix (0b166b8), the next `clk_px` path after the
     lane aligner was `hdmi_pkt_parse`, 6.06 ns.
   It sits in the audio/InfoFrame decode, off the passthrough data path, and
   audio latency of a few pixel clocks is irrelevant (the 90 kHz PTS stamps
   it), so registering the `step` / `rs` decisions or copying their
   high-fanout enables (as 1466527 did for its neighbours) is the expected
   fix. Gates: `sim/hdmi/run.py` (the packet-decode and audio benches first,
   then all 17), `sim/capture/run.py` (6), a broken variant caught, and a
   route of `cap_fe_top` on **two seeds** (recipe: `build/edidfix/route.sh`,
   seed via `SEED`; `build/edidfix/syn/` for the netlist) with `clk_px` ≥ ~155
   on both and `clk_sys` / FCLK0 not worse. If cp19's E0 misses `clk_px`, do
   this first and build the next package from it.
3. **CAVLC ready chain on `clk_core` (TODO, run in parallel with item 2).**
   In cp18's placement of the real top, `clk_core` was 68.91 MHz *after
   placement* (target 71.67 routed; routing costs 9–16 %, so aim for
   ≥ ~86 after placement). 94 of the 200 worst paths start at one
   `h264_cavlc` S-stage register (`rtl/h264/h264_cavlc.v` ~674: `s_valid`,
   `s_idx`, …) and end at clock enables of earlier stages (~365): the
   combinational ready chain `s_rdy = !s_valid || s_done` (~656) back
   through the pipeline (9 LUT levels by A4's count), 13 hops, 10–10.7 ns
   routing of 15.3–16.1 ns, one 85-tile hop. Evidence:
   `build/tmp_cp18/out/PR/place_metrics.txt` (the 200 worst paths) and
   07-results "cp18". Fix: break the chain with a registered-ready / skid
   stage (a two-entry buffer so throughput stays one token per clock) at the
   S boundary and, if needed, one more stage further back. A4 left this out
   only because it changes cycle counts; the user now accepts extra cycles
   within the clock target's margin (1080p60 group-average requirement
   62.9 MHz vs 71.67; recompute with the new cycles). Gates: `sim/h264/run.py
   cavlc s3 core` (and its `BUG` variants), the 54-case regression
   **conformant** (streams may differ only in timing, not bytes: the NAL
   bytes and reconstruction must be identical, only cycle counts may move;
   check with `--ab` and report the cycle delta), the 1080p P/I cycle cases,
   per-block yosys `ltp` for `h264_cavlc` (and §4.2: none of its earlier
   fixes 39a3716 undone). The next worst core paths after this are likely
   the other starts in that list (`h264_slicehdr`, then the S1/S2 families
   of §4.2): re-read the routed log of the next package.
4. **Read cp19's results** when they come back: post-placement and routed
   clocks per job against §4.1, router convergence, region and density
   behaviour, LUT positions. Record in 07-results and the closure plan's
   status section. Decide the next step:
   - routes and meets timing on every clock → step 5;
   - misses by a little → fix the worst paths (items 2 and 3; §4.4 for the capture side;
     the core's paths from the routed log) and/or B2 area candidates (§4.3),
     then a new package;
   - does not route → density: area candidates, region tuning (the
     rectangle has room: `b.` + `fe.` need ~8,200 of 13,600 positions and
     ~800 of 1,700 chain sites), placement options.
5. **Bitstream:** from a routed job's `top.fasm` (in the results tarball):
   `fasm2frames` and `xc7frames2bit` as `rtl/hdmi/build.sh` does. Tick
   Phase 6b's last exit item (timing closure) and the closure plan.
6. **Board, with the user** (their board time):
   - passthrough on the TV with this fork-built bitstream (one earlier fork
     build gave a bad picture; if so, compare with `-o carry-di-bypass=fit`);
     reload the known-good passthrough afterwards
     (`build/hdmi/hdmi_passthrough_top/hdmi_passthrough_top.bit`);
   - the GP0 status words (`mirrorctl status`, `jtag/bringup.sh hdmist`);
   - encoder bring-up with the pump: the HP ports' acceptance rate and
     write-response latency for the video half's small bursts (with B
     latency 30–60 clocks, 8 outstanding bursts limit 1080p60: raise `MAXO`
     if the port allows), HP2/HP3 on a fabric clock, IRQF2P[1];
   - Phase 7 exit runs with `mirrorctl`: 1080p30 H.264 + audio with the
     passthrough running, CBR holding its rate, a 1-hour recording in A/V
     sync with no TS continuity errors.
7. **Simulation gaps worth closing** (VM, while the host works): a whole
   1080p frame through `enc_top` (only ≤ 176×144 so far); the pump's C code
   against the simulated encoder registers (it has a HAL).
8. Lower priority, already listed elsewhere: F2 formal proofs, S stress
   harness, R `repro.sh` (docs/todo-results.md); the fork-built passthrough
   picture investigation; motion-search notes (c1c2 has no diagonal ±2
   points; the non-default even + coarse build reads `p_s1` depth 15);
   mode B (parked).

## 7. Watch-outs

- A fix that moves the worst path elsewhere does not mean the clock passes:
  read all clocks after every route.
- Agents' labels can be wrong (twice a figure meant something else than it
  said): ask what was measured, on which commit, with which parameters.
- Draft top vs real top: everything before cp16 used the draft (core on an
  LFSR harness). Expect the real top to place differently.
- `build/handoff/` naming of returned files varies; unpack into the
  scratchpad, not there; never delete there.
- The weekly plan usage was 14 % (all models) at mid-day 2026-12-13.

## 8. Where things are

| What | Where |
|---|---|
| Rules, decisions, TODO lists | `CLAUDE.md`, `PLAN.md` (§13, §3 "Later TODOs", §9 area) |
| Phase 7 checklist and results | `docs/phases/07-h264-1080p30.md`, `docs/phases/07-results.md` (CP14 … cp15a, Front end, the two "Capture clocks" sections at the end) |
| Closure plan | `docs/prompts/closure-plan-mode-a.md` (status sections at the top) |
| Interfaces | `docs/frontend-interface.md`, `docs/encoder-interface.md` (v2), `docs/capture-interface.md`, `docs/protocol.md` |
| Core spec, P frames, motion search | `docs/h264-core.md` (as built AB1–AB18), `docs/h264-pframes.md`, `docs/todo-me-combined.md`, `docs/todo-q1-coarse-me.md`, `docs/todo-q2-odd-mv.md` |
| TODO-list results | `docs/todo-results.md` |
| Sub-agent hand-overs | `docs/phases/data/{fe,enc}/HANDOVER.md`, `docs/todo-me-HANDOVER.md`, `docs/prompts/fork-patience-region-HANDOVER.md`, `docs/phases/data/chroma-siting.md` |
| Hand-off tooling | `rtl/h264/eval/handoff/` (`make_package.sh`, `run.sh`, `collect.sh`, `make_cp16.sh`, `build_host_nextpnr.sh`, README) |
| P&R analysis | `rtl/h264/eval/congestion/`, `rtl/h264/eval/lut_sites.py` |
| Test tops and routes | `build/capfix/` (capture alone), `build/fefix/` (capture + `fe_video`), `build/edidfix/` (EDID proxy work) |
| nextpnr fork | `pynq/src/nextpnr`, `vendor/nextpnr.md` |
