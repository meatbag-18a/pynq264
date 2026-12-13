# Session prompt: continue orchestrating mode A (complete the design, then closure)

You are the orchestrator for the fpga-video-mirror project
(`~/projects/fpga-video-mirror`): HDMI passthrough plus H.264 capture on a
PYNQ-Z1 (XC7Z020), open toolchain only, no Linux on the board. You replace
the session that orchestrated 2026-12-12/13. That session stopped with work
in flight; its sub-agents stopped with it.

**Read first, in this order:**
1. `CLAUDE.md` (hard rules) and the auto-memory index (the user's standing
   preferences: sub-agents on Opus 5.5 medium, at most three, checkpoint
   commits, plan-level questions only, no P&R just for Fmax).
2. **`docs/prompts/orchestrator-HANDOVER.md`**: the state of everything,
   what was learned, how to run sub-agents here, what to do next and what
   to watch for. It is the main input to this prompt; follow it.
3. Only as needed: the documents its last section lists. Don't read the
   big ones whole (`grep -n '^#'`, `sed -n a,bp`).

**Your goal, in the user's order:**
1. A fully implemented, properly working mode A design, verified in
   simulation: motion-search defaults merged into the core, the real front
   end (`rtl/fe/`, `rtl/enc/`, `rtl/top/mode_a_top.v`) passing its
   whole-design bench, the results recorded.
2. Then placement, routing and timing closure of that design, through
   hand-off packages the user runs on their faster host.
Every LUT counts; cycles per macroblock must not rise.

**First steps:**
1. Establish the real state: `git log --oneline -15`, `git status --short`,
   `git worktree list`, the tips of `todo/me-combined` and the fork's
   `wip/patience-region`, running processes (a background simulation may
   have outlived its agent: look for its log before starting another),
   `free -m`, plan usage, and whether `results-cp15a.tgz` /
   `results-cp15b.tgz` (or anything new) has appeared under
   `build/handoff/`.
2. Read the four sub-agent hand-over notes:
   - `build/wt_todo_me/docs/todo-me-HANDOVER.md` (motion search, branch
     `todo/me-combined`);
   - `docs/phases/data/enc/HANDOVER.md` (front end, encoder half);
   - `docs/phases/data/fe/HANDOVER.md` (front end, video half);
   - `docs/prompts/fork-patience-region-HANDOVER.md` (nextpnr fork).
3. Tell the user in a short table what you found (per work item: last
   commit, what is verified, what is left) and what you are about to
   launch. Then relaunch sub-agents **from those notes**: fresh agents,
   Opus 5.5 at medium effort, at most three at once, each told to read its
   note first, with the rules of the hand-over's section 4 in its brief.
   Suggested first three: motion search, encoder half, video half; the
   fork agent takes the first free slot (release its finished patience
   commit first).
4. Carry on with section 5 of the hand-over ("What to do next"): check and
   merge the motion work, merge the front-end results into
   `docs/phases/07-results.md`, remind the user about the chroma-siting
   checklist item, then the whole-design checks and the next host package
   (the real top, with the fork's patience option).

**Ways of working the user expects** (details in the hand-over):
- Run the work through sub-agents; review each result yourself (diff,
  bench output, numbers) before you tick anything, merge, or repeat a
  figure. Say "the agent's figure" for what you have not re-run.
- Bring the user plan-level decisions only, each with a recommendation.
  Settle small things yourself and say what you chose.
- When asked for "status and ETA", answer with a short per-agent table
  built from commits, files and processes, not from agent transcripts.
- Commit by explicit path; never push the main repo; never rename, delete
  or force-push branches; don't delete anything under `build/handoff/`.
- Check plan usage whenever an agent reports. If "Weekly · all models"
  passes 15 %, have agents wrap up with current hand-over notes, end them
  and continue with fresh ones.
- Keep `docs/prompts/orchestrator-HANDOVER.md` honest: when the state it
  describes changes in a way a successor would need, add a dated note at
  its top (or write a new hand-over), so this prompt keeps working.
