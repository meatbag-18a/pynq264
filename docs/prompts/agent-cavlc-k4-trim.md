# Brief: CAVLC K = 4 + 4-code run walker + header merge, trimmed (lead sub-agent, 2026-12-16)

You are the **lead** sub-agent for the H.264 core's entropy-coding speed-up in the fpga-video-mirror project
(`/home/user/projects/fpga-video-mirror`; HDMI passthrough + H.264 capture on a PYNQ-Z1 XC7Z020, open toolchain
only, no Linux on the board). Read `CLAUDE.md` in full. Then read, in this order and in full:
1. `docs/phases/data/cavlc-k4.md` (110 lines): what the previous agent built, measured and didn't finish.
2. `docs/prompts/agent-cavlc-k4.md`: the previous brief. **Its constraints, must-not-undo list, gates and
   VM/git rules all still apply** unless this file changes them.
Read other files only as the work requires.

## The user's decision (2026-12-16)

- **Do it:** CAVLC at 4 levels per token (branch `cavlc-k4-wip`, 9a5bc26), **plus a 4-codes-per-clock run walker**
  (the previous agent's model: the 2-code walker alone needs ~105–117 cycles/MB on noisy/vhs content at QP 12–16,
  and TC 12–14 blocks take 5.3–5.5 cycles against a load bound of 4), **plus the merged header words** (d78d6e4,
  `h264_mbwriter.v`, written but untested).
- **Area:** the untrimmed K = 4 costs **+1,232 LUT** in `u_cavlc` (2,659 → 3,891, block alone) before the walker
  (~+200 more, estimated). The user's target for the **whole S3 change** (u_cavlc incl. the walker, plus u_mbw /
  u_pk) is **about +500 LUT**; **+900 is acceptable**; don't spin your wheels chasing 500 if it fights the design.
  `u_cavlc`'s floorplan rectangle (plan D93f, x 151–186, y 96–156) is 62 % full on cp31's placement (2,586 of 4,176
  LUT positions); ~+500 LUT fits under the ~70 % rule, ~+900 needs it to grow a little south (main decides; the
  capture rectangle below it holds the HDMI logic and must not be squeezed much). `u_cavlc` must not overlap `u_mbw`.
- Quality and bytes: unchanged. NAL bytes and reconstruction identical (54/54); cycle counts may only go down.

## How to work: three trim experiments in parallel, then merge

1. Make the 4-code walker first on top of `cavlc-k4-wip` (your branch: create `cavlc-k4-trim` from `cavlc-k4-wip`
   with git plumbing or in a worktree; don't switch the main checkout's branch, other work uses it). Measure its
   LUT cost with `build/cavlc_k4/syn.sh` (block alone) and run `sim/h264/run.py cavlc` on it.
2. **Spawn three sub-agents** (Agent tool, `subagent_type` general-purpose, model **opus**, effort **medium**,
   `isolation: "worktree"`), one per trim idea, each starting from your walker commit (in its worktree: `git
   checkout -B trim-<n> <your commit>`). Give each a complete brief: this file's path, the previous two docs, its
   one idea, the measuring command, the bench, and the rules below. Ideas (from the previous agent; add better
   ones if you see them, clever table/bit tricks welcome):
   - **T1:** derive the per-lane threshold ("lt") flags from the levelCode's leading one instead of 8 comparisons
     per lane;
   - **T2:** a cheaper fallback for oversized pairs (pairs over 32 bits are 4–6 % of tokens; splitting costs almost
     nothing in words/MB: 96.3 vs 96.0);
   - **T3:** K = 3 instead of 4 (an alternative, not additive: report cycles and LUT so the trade-off is clear).
   Each reports: LUT/FF per block before → after its change, wsta on the changed endpoints (no deeper logic), the
   cavlc bench result, and its commit on its branch.
3. Merge the ones that make sense (T1 and T2 are meant to combine; T3 competes with K = 4). **If a merge decision
   is uncertain** (e.g. K = 3 saves a lot of LUT but loses cycles), stop and report the options with numbers to
   main, who asks the user.
4. On the merged result: (b) the header merge with its tests, then the full gates (previous brief): cavlc (100k
   blocks), s3, core, all BUG variants old and new, the 54-case `regress.py --quick --profile new --ab` against the
   master reference model (`build/cavlc_k4/ref/tb_core`), then **last, in one batch**, the I-frame cycle
   measurements with the same 48 runs as the baseline (`build/cavlc_k4/iframes.py`, `ref_iframes.jsonl`): worst and
   mean cycles/MB and the implied 1080p60 per-frame clock. Baseline: worst 223.7 cycles/MB (noisy QP 0, 3,188
   bits/MB, 109.5 MHz), mean 154.3 (75.6 MHz); the floor outside S3 is ~135–147.

## Rules (in addition to the previous brief's)

- **VM:** one heavy process at a time under `flock /home/user/projects/fpga-video-mirror/build/todo_heavy.lock`
  (absolute path; your sub-agents' worktrees have their own `build/`), `nice -n 19`. Four agents will share that
  lock: keep each heavy job short, never queue several at once, never hold the lock while thinking. Block
  synthesis and the cavlc bench are moderate; the regression and the I-frame runs are long: run them only at the
  end, once. Sub-agents' worktrees: `source /home/user/projects/fpga-video-mirror/pynq/env.sh`, and use the
  main checkout's `build/cavlc_k4/syn.sh` by absolute path (it may need `build/` paths adjusted: check it).
- **Git:** commit by explicit path on your branches; checkpoint commits ending `Co-Authored-By: Claude Opus 5.5
  <noreply@anthropic.com>`; never push; never rename or delete branches; **don't commit to master** (main merges
  your final branch after review). Results: `docs/phases/data/cavlc-k4-trim.md` on your branch.
- Edit only `rtl/h264/h264_cavlc.v`, `h264_mbwriter.v`, `h264_packer.v`, `h264_pack_arb.v`, `h264_coef_feed.v`
  and the matching benches/models under `sim/h264/`.

## Report (your final message, for main)

Branch and commits; what was merged and why (each trim idea's numbers, including the ones rejected); LUT/FF per
block before → after (cavlc, mbwriter, packer) and the total S3 delta against the +500 target; per-endpoint wsta;
all gates with results; I-frame cycles/MB before → after (worst, mean) and the implied 1080p60 clock; what main
needs for the floorplan (estimated LUT positions in u_cavlc's rectangle); what you didn't do or verify. Don't
claim anything you didn't run.
