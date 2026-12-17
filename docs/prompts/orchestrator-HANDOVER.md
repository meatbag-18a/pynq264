# Orchestrator hand-over: mode A, 2026-12-16 ~21:20

For the orchestrator (or any agent) that continues without the context of the sessions of
2026-12-12 to 12-16. Read it with `CLAUDE.md`, PLAN.md §13 and the auto-memory index (it does not
repeat them), and **`docs/pnr-tips.md`** (everything learned about placing and routing this design,
the fork's options, device and yosys quirks, board/JTAG quirks). **§0 is the current state and
supersedes everything below it where they differ;** §0a is the day's running log (2026-12-16); §§1–8 are the 2026-12-13 note (still valid for
§4's timing/area knowledge and the watch-outs; its state and plan are old). Earlier states are in git
history (`git log -p -- docs/prompts/orchestrator-HANDOVER.md`). Check `git log`, `git status`,
running processes (`pgrep -af nextpnr`, each one's cwd: other projects share the VM) and
`ls -t build/handoff/` before relying on any state.

## 0. Current state (2026-12-16 ~21:20, end of day)

### 0.1 Where things stand
- **Phase 7 complete** (user, 12-16). Production bitstream so far: **cp31 E7** (`build/bit/results-cp31-E7/`,
  9940cc4a…): v0.1 + colour fix (`in_range`), all clocks pass (clk_core 72.33). Colour check passed on the board
  (bt36). Board-test packages: **bt38** = E7 + pump edb4684 + run.sh fixes (`--no-load`, ping/EPERM, record
  `--force`); `make_bt.sh` now ships `jtag_sw/` (hdmi_status.py with the lite diag decoder).
- **TV drop-outs on HDMI OUT, mode A only** (never with the original-nextpnr passthrough-only images; the
  capture stays clean, so the input is healthy). Leading cause: the 742.5 MHz x5 serial clock on a BUFG rated
  464 MHz (DS187 -1). Merged into master: agent B's TX clean-up clock (48ac034), C's OREG stage (d3389ba),
  hdmi_diag LITE (DIAG = 2, 963d8f6), and tx-D (84f494b): **HDMI OUT on bank-35's MMCM → BUFIO + BUFR / 5**,
  msys on the bank-35 PLL, **clk_core 71.43 MHz**.
- **cp36 supersedes cp35** (21:30): `build/handoff/cp36.tgz` sha256 5b46e1ca…, `make_cp36.sh` = cp35 + CAVLC option A
  (master c3e81c7 merged `cavlc-k4-trim`; netlist `build/areafix/cp36_dsp`, +1,217 LUT vs cp35), same toolchain, plan
  D93j and the same two flows. The CAVLC gates all passed after the merge (core 9/9, s3 3/3 on b01fdb5, all 16 BUG
  variants caught; docs/phases/data/cavlc-k4-trim.md). Left: the 48 I-frame runs (measurement).
- cp35 (superseded by cp36, never run): `build/handoff/cp35.tgz` sha256 54905699…,
  `make_cp35.sh`: netlist `build/areafix/cp35_dsp` (rtl/h264 4ad7a68, DIAG = 2), plan **D93j**, host binary
  `build/nextpnr-cp35/obj` = fork **71f9a5cf** (branch `cp35-nextpnr`/`clock-tree-z020`: BUFR sites, SERDES and
  PS7 timing, measured clock tree), chipdb `chipdb-xc7z020clg400-1-dspsdf-bufr.bin`. Two flows side by side,
  seed 1: Pon→Eon (`-o clock-tree=on -o bram-place=on`) vs Pof→Eof (both off). cp33/cp34 did not route or were
  superseded (07-results; hand-over §0a).
- **CAVLC speed-up (option A, user):** K = 4 levels/clock + 4-code walker + trims T1/T2 + header merge on branch
  `cavlc-k4-trim` (lead agent, `docs/phases/data/cavlc-k4-trim.md` there): S3 alone 103-120 cycles/MB on the
  high-rate cases (was 155-178); +1,293 LUT before the two last trims. T3 (K = 3) not merged, written up. Gates
  still to run: core, BUG variants on the merged RTL, 54-case regression, 48 I-frame runs. Plan D93i/D93j
  already re-split S3 for it (u_mbw x 119-140, u_cavlc x 141-186, y 100-156).
- **Toolchain:** the main repo still pins fork 4ed0f189. Fork branches (local in `pynq/src/nextpnr`):
  `zynq7-bufr`, `oserdes-timing`, `cp35-nextpnr` = 71f9a5cf (all of it). Meta fork
  `github.com/meatbag-18a/nextpnr-xilinx-meta` (made by the user), branch `zynq7-bufr` pushed (da0d3e60). Pin
  `cp35-nextpnr` once cp35 routes (push the fork branch first, with the user's OK). vendor/nextpnr.md.

- **cp36 did not route; cp37 built** (23:15): Pon died in HeAP (CARRY4 with no legal site), Eof reached 403 overused
  wires at iteration 37, then diverged (07-results "cp36"). **cp37** (`make_cp37.sh`, sha256 2ab212be…) routes cp36's
  Pof with growth 0.35 / 0.25 (new run.sh stop rule `slow`) plus a back-up P68 → E68 (lut-density 0.68). Waiting for
  `results-cp37.tgz`; item 1 below then applies to its routed job (clock-tree off flow only).

- **cp37 R25 routed** (2026-12-17 01:02; 07-results "cp37"): clk_core 73.17, clk_sys 125.99, all clocks pass:
  `build/results-cp37/out/R25/top.fasm` is the bitstream candidate. **cp38** (`make_cp38.sh`, sha256 ba8de4f4…):
  clk_core timed at 76.92 (one PLL divider up, XDC on `b.mcore.ccore_u`; netlist stays / 14): C25, C25t
  (`--tmg-ripup`), P77 → E77. Waiting for `results-cp38.tgz`; the best routed clk_core of R25/cp38 gives the bitstream.

- **01:15: bitstream from R25** `build/bit/results-cp37-R25/mode_a_top.bit` (1486f85d…; bitstream.sh now checks
  `b.rxp.tclk_buf` and `b.tx1`), board package **bt39** (R25 + pump 5a291411 = bt38's; `bt39.tgz` 5ec1a269…) for the
  TV soak with `jtag_sw/hdmi_status.py --diag --watch 2 --json`. cp38 is being REBUILT (user): a sub-agent retimes
  the s2_ipred → s2_xform ready loop (`docs/prompts/agent-cp38-ready-retime.md` → `build/areafix/cp38r_dsp`,
  report `docs/phases/data/cp38-ready-retime.md`); then `make_cp38.sh` (second build: C25, C25t, PR → ER on the
  retimed netlist at once, then P77 → E77 on `inputs/cp36.json`); move the first build to `cp38a` before running it.
  All cp38 jobs time clk_core at 76.92 and **clk_sys at 133.33** (sysclk 7.5 ns; user 01:30; checked on a Pof reload:
  clk_px/b.tx1 unchanged, c200 213 MHz has no logic). clk_sys stays 125 on the board (user asked about 100 MHz:
  not done, it is the passthrough's control clock).
- **01:20: cp38 built WITHOUT the retimed netlist** (user: "just build the new cp38.tgz now"; the agent was still
  working): `NO_RETIME=1 make_cp38.sh`, `build/handoff/cp38.tgz` sha256 df16831e…: C25, C25t, P77 → E77 at once on
  cp36's netlist, clk_core timed 76.92, clk_sys 133.33. The first build is kept as `cp38a(.tgz)`. The retimed
  netlist goes in **cp39** (PR → ER with these clocks).
- **01:35: cp39 built BEFORE the agent's gates** (user: "assume the bench will pass"): agent commit 9b265f7 (s2_fwd
  `in_ready` a register one clock ahead, exact; core `SLOT_CHECK=0`), synthesised by main into
  `build/areafix/cp39_dsp` (-168 LUT, -47 FF; check.sh/audit.py as cp36_dsp's), `make_cp39.sh`, `cp39.tgz` sha256
  51a35258…: PR → ER (Pof's settings, seed 1) and PRr → ERr (`-r`), both timed 76.92 / 133.33. The agent's gates then
  **all passed on 9b265f7** (54/54 identical incl. cycles; 07-results "cp38r"): cp39 stands. Sibling left: `p_recwr`
  `rec_ready` → s2_ipred → s2_xform (fix only if a route shows it).

- **2026-12-17 ~08:05: cp38 C25t is the production candidate** (07-results "cp38 / cp39 results"): clk_core 77.38,
  clk_sys 141.20 routed (timed at 76.92 / 133.33; real 71.43 / 125, PLL dividers checked in the FASM); bitstream
  `build/bit/results-cp38-C25t/mode_a_top.bit` (e361cce4…), board package **bt40** (a93f23c6…) for the TV soak.
  cp39 died in HeAP on unregioned carry chains (as cp36 Pon, cp33). **cp40** (`make_cp40.sh`, `cp40.tgz` bc88df31…):
  fork branch `cp40-nextpnr` f631bdb2 (nearest-fit fallback for unregioned clusters; not pushed, not pinned),
  host binary `build/nextpnr-cp40/obj` (5ad98e5e…), the retimed netlist cp39_dsp, `--tmg-ripup` on every route,
  PA (seed 1) / PB (`-r`) / PC (`-r`, density 0.70). Waiting for `results-cp40.tgz` and the bt40 soak.

- **2026-12-17 ~10:45: release v0.2 = cp40 EB** (tag `v0.2`, local; `releases/v0.2/`; bt41 c85027e4…): clk_core 77.18,
  clk_sys 139.08. cp40 PA/PC died again (the free-fit fallback found no empty run); fork 82ff38f7 evicts single cells
  for the chain; **cp41** (d4e33585…) runs PA again, S1/S2 router variants on PB, PD (timing weight 20), PE. A cycle
  measurement v0.1 vs v0.2 (48 I frames + 32 1080p 10-frame groups per model) runs in `build/v02meas/` (heavy slots).

- **2026-12-17 ~15:30: release v0.21 = cp41 S1** (tag `v0.21`, local; bt42 2ba1f5a7…): v0.2's placement re-routed
  with `--router2-slack-order`: clk_core 78.73, clk_sys 139.88. PA died after 5 evictions (cluster-held LUTs), ED
  never ended (tmg rip-up until 1500): fork dd7d75f0 fixes both (binary 1c7d672c…), not yet packaged. S1's limit:
  unregioned `u_wr` (`b_n = a_y * fw + a_x` → compare) — region + running row-start address are the next step.

### 0.2 Next, in order
1. **cp42 results (`cp42.tgz` 97ab16d1…, built 15:30: dd7d75f0, slack order + patience 20 on every route, PA again,
   S3/S4, PF/PG), bt42 soak (was: cp41 results):** compare Eon vs Eof (clocks per the collect.sh table, convergence, bram-place's effect);
   `bitstream.sh` first: its clock checks name `tclk_g` (renamed `tclk_buf` by tx-B) and need `b.tx1` >= 148.5,
   clk_core target 71.43 (tx-D changed that). Then a board package (make_bt.sh) and the **TV soak with the lite
   counters**: `jtag_sw/hdmi_status.py --diag --watch 2 --json` while mode A runs.
2. **CAVLC:** branch `cavlc-k4-trim` tip a7e7767, final RTL b01fdb5 (S3 +1,189 LUT block alone: cavlc 3,635,
   mbwriter 1,428; u_cavlc group ~3,540 LUT positions = ~68 % of D93i's 5,184). Passed: cavlc 100k (5/5), 54-case
   A/B regression (NAL bytes + recon identical 54/54, cycles −3.3 %, 21 low-rate frames up by ≤ 0.43 cycles/MB).
   Still to run: `build/wt_k4trim/build/chain2.sh` (core, s3 on b01fdb5, all BUG variants; via heavy.sh), then once
   the 48 I-frame runs (`iframes.py` command in `docs/phases/data/cavlc-k4-trim.md`, model
   `build/wt_k4trim/build/vl_core_trim/tb_core`, baseline `build/cavlc_k4/ref_iframes.jsonl`). Then review, merge to
   master, package on D93j. Header merge removable (doc: 3 steps, −213 LUT).
3. Pin the fork (`cp35-nextpnr`) and push it (user's OK); host binary from the pin.
4. TODOs: post-placement register duplication (PLAN, "Broseph optimization"); regions/RTL for `u_cb`, `u_wr`
   (running row-start address instead of `a_y * fw`), `enc.regs`, `enc.core` top level (audit B); the 90-92 MHz
   core paths (`u_p.c16` → p_pdec, `u_wr.b_n` → s2_ipred); the PS7 → p_refwin path the new timing exposed;
   CAVLC T3 if area demands; keyframe-every-frame (`idr=1`) board test.

### 0.3 Tools and rules added today
- `build/heavy.sh <cmd>`: two heavy-job slots (second only with >= 2.5 GB free); every agent brief uses it.
- Placement what-ifs `rtl/h264/eval/placement/` (dump/refine/paths/edit), pre-flight `audit.py`, `check.sh BIN= DB=`,
  `collect.sh` per-clock table (`TABLE_ONLY=1`). Agent briefs of the day: `docs/prompts/agent-*.md`.
- Agents in worktrees can't commit in the main checkout's submodule (isolation): fork work goes to a clone,
  then `git fetch` into `pynq/src/nextpnr`.
- User preferences saved to memory: quality first (no bitrate crutches, keyframe-every-frame ideal), clever
  arithmetic, two heavy jobs at a time.

## 0a. The day's log (2026-12-16 ~00:00 → ~21:00; superseded by §0 where they differ)

### 0.1 Where things stand
- **Phase 7 is done; tag `v0.1`** (4df426f, `releases/v0.1/`: bitstream fc2f4f87…, its placement
  xz, the host package bt29). First end-to-end board run 2026-12-15: mode A H.264 + audio over UDP,
  recorded by mirrorctl, video decodes, audio bit-exact, 0 datagrams lost. The exit checks are
  recorded as passed by the user's decision, **assumed pending `tools/boardtest/exit.sh`**
  (07-results "Phase 7 exit"): revise 07 if a run fails.
- **The bitstream:** cp29 E5 (netlist 3244b68: mode A + TV drop-out fixes F1–F3 without the diag
  counters; floorplan plan D93; fork `sa-region-window` 4ed0f189). Routed: clk_core 74.88, clk_px
  174.67, clk_sys 133.46, tclk_g 457.88, aclk 83.02 → **FCLK0 runs at IO PLL / 13 = 76.92 MHz**
  (pump `clk.h`). PLAN §13 now allows FCLK0 down to / 14 and clk_core down to 63.31 MHz.
- **Board and host:** board **192.168.2.254/24** (PLAN §13), host "hades1" 192.168.2.100 (Debian 13,
  Xfce, AMD Radeon, Kodi/mpv as the HDMI source, firewall needs UDP 5004 open, rmem_max raised).
  Everything loads over JTAG with `tools/boardtest` (JP4 in JTAG mode).
- **Found on the board and fixed since v0.1 (not yet on the board):**
  - IDR QP pumping ("popping") at low rates: pump rate control 2d15f87 (+0a24dfc docs);
  - full-range RGB from the PC taken as limited (crushed blacks, clipped highlights; pattern test
    proved it): `in_range=auto|full|limited`, RTL b2eafb6 (`FE_CFG[3:2]`) + pump b01069f (**needs a
    new bitstream**: netlist `build/areafix/cp30_dsp` synthesised 23:49, agent's depth check pending);
  - no HDMI audio while the PC shows a still image → empty audio track: the pump sends 302M silence
    (ca7f578); it also locks the capture clock to `CAP_PTS_LO/HI` (untested on hardware: check
    `cap_clock=1`, `aud_silence_blocks>0`, `aud_silence_jumps=0`, `v_lead_ms`≈400 on a silent run);
  - 1080p60 encoding works with the one core (`frames=all`, 92a15ad): Phase 11 is mostly
    verification now.
- **Upstream:** parallel-nextpnr has the HeAP control-set fix for upstream (`fix/heap-ctrlset-evict`
  d6faf440, PR text on `docs/pr-14-heap-ctrlset-evict`), not pushed; push/merge wait for the user.
  The fork branches `lut-density-legalise`, `lut-density-on-fast(2)`, `dsp-sdf-timing`,
  `cp25-nextpnr`, `region-legalise-fallback`, `sa-region-window` exist only in this machine's
  submodule; the main repo pins 4ed0f189. Push as meatbag-18a only with the user's OK.

- **2026-12-16 ~01:15: Phase 7 complete (user).** Exit runs bt35a/bt35b pass (07-results "Phase 7 exit
  runs on the board"; game skipped, A/V sync passed per the user). Confirmed on the board: the rate-control
  fix (QP 23–30 at 20 Mb/s) and the silence + PTS-register clock lock (`cap_clock=1`, `v_lead_ms` 392).
  Standing by for cp30's results to build the colour-fix board package (bt35 with the cp30 bitstream).
- **2026-12-16 ~08:40: cp30 did not route** (07-results "cp30"): E6 (D93, P6) best 1,450 overused wires,
  EC (plan C) best 271; both stopped by the rising-overuse rule. Placement noise (cp29 P5, same plan and
  seed, routed). **cp31 built** (`make_cp31.sh`, `build/handoff/cp31.tgz`, sha256 9a7f0a01…): P7 → E7 (D93,
  random seed) alone, then PH/EH (HeAP from cp29 P5's positions, `inputs/P5.seed`), P8/E8, P9/E9, SC (router
  0.35 on cp30 PC). Waiting for `results-cp31.tgz`; then `rtl/top/bitstream.sh build/results-cp31 <job>`
  and the board package (§0.2 item 2; tags bt35a/b are used, take the next free one).
- **~11:00: cp31m built** (07-results "cp31 P7: clk_core"): cp31 P7 placed at clk_core 79.47 because two
  unregioned u_win div3 DSPs sat in the far corner; P7m moves them (88.14 after placement). `cp31m.tgz`
  (sha256 71953685…) routes P7m (EM, then EN). Either cp31's E7 or cp31m's EM can give the bitstream.
- **~11:25: cp31 E7 routed** (clk_core 72.33, all clocks pass; bitstream `build/bit/results-cp31-E7/`,
  9940cc4a…; 07-results "cp31 E7"). Routed limit: `enc.nalwr` issue chain (unregioned). cp31m won't help it.
  A sub-agent (Opus 5.5 medium) works on `docs/prompts/agent-cp32-core-timing.md` → `build/areafix/cp32_dsp`;
  its report goes to `docs/phases/data/cp32-core-timing.md`. Then package cp32 (plan from the agent).
  **bt36 built** (11:30): cp31 E7 bitstream 9940cc4a… + pump edb4684 (bt35b's, clean); `bt36.tgz` sha256
  fef1120d…. **Colour check PASS** (07-results "Colour check on the board (bt36)"): all Phase 7 exit steps done
  except the game step (skipped by the user). cp31 P8/PH/P9 still routing (07-results "cp31: the other jobs").
- **~13:30: cp32 built** (07-results "cp32"): agent fixes (nalwr issue, div3 tables, registered core reset) +
  floorplan D93f; `cp32.tgz` sha256 08717473…. cp31 finished: E7 72.33 (the bitstream), E8 69.31, SC 71.54.
  New tools: placement what-ifs `rtl/h264/eval/placement/`, pre-flight `rtl/h264/eval/floorplan/audit.py`.
  bt38 = bt36 + run.sh fixes (ping wait, EPERM hint, record --force). cp32 was NOT run (user waits for cp33d). Then the CAVLC K=4
  agent (PLAN timing TODOs; `u_cavlc` has room in D93f); item 4 paths; maybe regions/RTL for u_cb / u_wr.
- **~14:30: TV drop-outs happen only in mode A** (user: none with the original-nextpnr passthrough-only images).
  Agents A (MMCM bandwidth), B (TX jitter-cleaning PLL + elastic buffer), C (last hop to OSERDES) in worktrees
  (`docs/prompts/agent-tx-link.md`); B done: branch `worktree-agent-aae4d5b956e0d3911`, mode A netlist
  `build/areafix/cp33b_dsp`. CAVLC K=4 agent on master (`docs/prompts/agent-cavlc-k4.md`), I-frame runs deferred
  (user). **cp33d** = cp32 + DIAG=1 (`make_cp33d.sh`, `build/handoff/cp33d.tgz` sha256 f3a32cdc…, three placements at
  once): the counters show on the host with `hdmi_status.py --diag --watch 2 --json` while mode A runs.
- **~15:05: cp33 = the one TV drop-out package** (`make_cp33.sh`, `build/handoff/cp33.tgz` sha256 6fea361b…,
  supersedes cp33d): cp32's core (4ad7a68) + DIAG = 1 + agent B's TX PLL (48ac034) + agent C's OREG stage
  (d3389ba), plan D93g (D93f + `b.txp.oreg_`:176,16,176,35). Agent A (MMCM bandwidth) done, not merged (branch
  worktree-agent-afaaa9225cfe213d0; B made it moot for the TX). Agent C found OSERDESE2 untimed in the chipdb and is
  now adding OSERDES timing in a fork branch (user). CAVLC lead agent (`docs/prompts/agent-cavlc-k4-trim.md`):
  K = 4 + 4-code walker + header merge, trimming to ~+500 LUT with three sub-agents; first agent's numbers in
  `docs/phases/data/cavlc-k4.md` (worst I frame 223.7 cycles/MB = 109.5 MHz for 1080p60 per frame).
- **~19:10: cp33 did not route** (P1/P2: carry chains of unregioned enc.regs / enc.core.st_bits found no legal site;
  P3 placed with 233 capture cells outside, E3 6,170 overused at it. 11). **cp34** (`make_cp34.sh`, sha256 ba613a35…):
  cp33 with hdmi_diag LITE (DIAG = 2, 963d8f6: 265 FF vs 701; TX clock status included) and plan D93h (capture y 0-99,
  u_cavlc y 100-156). Agent C: SERDES timing done (fork branch `oserdes-timing` d08caa7e in a clone in its worktree);
  DS187: -1 BUFG max 464 MHz vs our 742.5 MHz x5 clocks (strongest drop-out lead; BUFIO/BUFR TX clocking not
  started); now the clock-skew measurement image, then PS7 timing.
- **~20:50: cp35** (`make_cp35.sh`, sha256 9f879c03…): cp35_dsp (master 84f494b: tx-D HDMI OUT on bank-35 MMCM ->
  BUFIO + BUFR/5, msys on PLLE2_ADV_X1Y2, clk_core 71.43 MHz; DIAG = 2), plan D93j (D93i S3 re-split + tx-D regions),
  host binary build/nextpnr-cp35/obj (fork branch cp35-nextpnr e5359ebc = zynq7-bufr + oserdes-timing incl. PS7
  timing), chipdb -dspsdf-bufr. Meta fork github.com/meatbag-18a/nextpnr-xilinx-meta (zynq7-bufr pushed).
  Clock-skew measured on the board (Y1->Y2 ~111-126 ps, Y0->Y1 ~0): agent C folding it into clock_tree.cc on
  cp35-nextpnr (then rebuild the host binary). bitstream.sh: check clock names (tclk_g renamed tclk_buf by tx-B; add
  b.tx1 >= 148.5) before making cp35's bitstream. CAVLC: option A on `cavlc-k4-trim` (lead finishing trims + gates);
  floorplan D93i/j already sized for it.

### 0.2 What to do next, in order
1. **cp31 on the host** (cp30 did not route; see §0.1's last entry). Earlier: **cp30 built** (2026-12-16 00:17, `build/handoff/cp30.tgz`, sha256 2a06a39a…, `make_cp30.sh`): netlist
   cp30_dsp (range override; −33 LUT, +4 FF vs cp29; changed endpoints not deeper; `fe_frame.m_ok`
   +588 ps in unchanged RTL judged abc9 noise), P6 (plan D93) → E6, then PC/EC backup. Was: a host package
   for cp30: the netlist changed, so P5's placement can't be reused as is (`-o place-from` needs
   every cell). Plan D93 placement first and alone, then E5's router (`--router2-cong-mult 0.5
   --router2-bb-budget`, the router2 defaults, 4 threads); new host binary not needed (4ed0f189).
   `make_cp29.sh` is the template; check the regions match the new netlist with
   `rtl/h264/eval/floorplan/check.sh D93 cp30_dsp` first.
2. **bt35** = `tools/boardtest/make_bt.sh bt35 <new bitstream>` (exit.sh, sync clip, pattern, the
   pump with all fixes). The user may want an interim package first: v0.1 bitstream + silence pump
   for exit steps 2–7 (asked 2026-12-15, no answer yet).
3. Read the exit runs (`exit_summary.txt`), update 07-results / the Phase 7 exit table, revise if a
   step failed.
4. Then Phases 9 (quality, measured through the board) and 11 (1080p60 verification): see their files.
   Phase 8 (mode B) and Phase 10 (standalone boot) are revised too.

### 0.3 How the board-test packages work (tools/boardtest)
- `make_bt.sh <tag> [bitstream] [pump.bin]` → `build/handoff/<tag>.tgz`: bitstream, pump, JTAG
  scripts (quieted), mirrorctl, bundled openFPGALoader + libs, check_ts, pattern + avsync tools.
  **Build the pump from a clean tree** (`make -B pump` after committing; agents' uncommitted edits
  otherwise end up in it; the build ID shows `-dirty`).
- `run.sh`: checks, JTAG load (`modea.tcl`), ping, status, `mirrorctl record`, check_ts, frames, CBR
  summary; options `--seconds --bitrate --frames --qp-min --in-range --pattern --sync --x265-crf
  --x265-bitrate --out --no-load --no-collect --screen`. `exit.sh`: the Phase 7 exit runs.
- Results come back as `results-<tag>.tgz`; unpack under `build/results-<tag>/`.

### 0.4 What changed in the toolchain on 12-14/15 (all documented in vendor/nextpnr.md)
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

- **12-15 (pinned 4ed0f189, branch `sa-region-window` on `region-legalise-fallback`):** the strict
  legaliser evicts a control-set group for a stuck flip-flop instead of failing (87b44d4c; cp26 PA
  and cp27 P4 had died on it); placer1's refinement no longer loops forever for a soft-region cell
  outside its region (6241cf2d; cp29's first P5 hung); `-o place-from=FILE` binds a complete earlier
  placement and only refines (4ed0f189; P5 was rescued from the user's core dump with it). Host binary
  `build/nextpnr-cp29/obj/nextpnr-himbaechel` (e3491413…). docs/pnr-tips.md §4.3.

### 0.5 RTL changes on 12-13/14/15 (all on master, each with its gates; see 07-results)
Capture side (clk_px/clk_sys/FCLK0): hdmi_pkt_parse 6458d20 + ACR 969544f, pts_sync ec8d015, fe_frame
b554511, fe_video vrst_p df10882, fe_pack 84b7d5c, fe_ds 413d9f3, fe_csc 406bf3f, hdmi_rx_board rescan
8480785, hdmi_rx_core dsk_rst 7105949, rx_deskew bb30642 (cycle-identical to before dcb9852), cap_audio
dfifo BRAM 14d3c69 + avail/fl registers e5b22ed. FCLK0 90.91 MHz (pump sets it at boot, fdd2c12).
Core: h264_cavlc skid stage 7b55444, SAD_DSP 12c0b93, mbwriter BRAM 5d4392e, s2_ipred R split e933704,
PACC_DSP ec9691c, s2_quant Qs/Db stages 32d7332 (1080p60 now needs 63.31 MHz vs 71.67). Overnight full
suites on bb30642 all passed (a5a82f9). The audio_e2e "stale sample" was a bench bug (a02547e).

### 0.6 Rules and lessons from these sessions (also in memory)
- **12-15/16 additions:** build packages' pumps from a clean tree; read board results before
  re-running anything (the firewall, the source's refresh switch, missing audio all looked like board
  faults first); a host-side check (`ip route get`, tcpdump, the PC's kernel log) before suspecting
  the board's network; floorplan first (pnr-tips §4.2) when routing stalls; the user wants status
  tables with ETAs and plan-level questions only.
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
