#!/usr/bin/env bash
# Packages cp14r and cp12r (closure plan step A1, docs/prompts/closure-plan-mode-a.md):
# the host checks that the fork binary (68242b5 or later: delay matrix built in preRoute, carry DI tags from placement)
# routes a RELOADED placement like the full flow did, and runs the router sweep on the
# combined design's existing placement. Nothing is placed on the host.
#   rtl/h264/eval/handoff/make_cp14r.sh [nextpnr binary, default pynq/opt/bin/nextpnr-himbaechel]
#   -> build/handoff/cp14r.tgz, build/handoff/cp12r.tgz (+ .sha256)
# Needs `source pynq/env.sh`, build/chipdb/ and the placements named below.
set -euo pipefail
cd "$(dirname "$0")/../../../.."
H=rtl/h264/eval/handoff
BIN=${1:-pynq/opt/bin/nextpnr-himbaechel}
T=$(mktemp -d); trap 'rm -rf "${T:?}"' EXIT

# --- cp14r: combined design, CP14's beta 0.45 placement (job P of cp14 = V5's placement)
printf '%s\n' \
	'# name<TAB>clock MHz (-)<TAB>stop rule<TAB>router args (- = none)<TAB>placer args (-: reload)<TAB>expected overused wires after iteration 1' \
	$'A\t-\trule\t-\t-\t86849' \
	$'B\t-\trule\t--router2-cong-mult 0.5 --router2-bb-expand-max 3' \
	$'E\t-\trule\t--router2-cong-mult 0.5 --router2-bb-budget' > "$T/cp14r.variants"
cat > "$T/cp14r.md" <<'EOT'
# cp14r: reload check and router sweep on the combined design

**What it runs.** No placement: the package ships CP14's placement (beta 0.45,
`-o carry-trim=on`, `--freq 100`; the one V5 and job P of cp14 both produced) as
`out/P/placed.json`, and every job routes it with `--no-pack --no-place`
(`FLOW=reload`, `SKIP_PLACE=1` are this package's defaults). The binary is the
fork at 68242b5, which builds the measured delay matrix on a reloaded design.

| job | router | stops | what it answers |
|---|---|---|---|
| A | default router2 | rule | **check 2**: iteration 1 must match the full flow's 86,849 (V5). V5's later iterations for comparison: 38,259, 21,813, 15,782, 13,932, 13,898 (iteration 6, its floor) |
| B | `--router2-cong-mult 0.5 --router2-bb-expand-max 3` | rule | bounded router on the combined design (no data yet) |
| E | `--router2-cong-mult 0.5 --router2-bb-budget` | rule | the same with the bounding-box budget |

**Run it** (Debian 13 or newer, see below for details):

```bash
sha256sum -c cp14r.tgz.sha256
tar xzf cp14r.tgz && cd cp14r
./run.sh                 # screen session cp-cp14r; or NO_SCREEN=1 ./run.sh
tail -f run.log          # timeline
./collect.sh             # once run.log says "all jobs done": results-cp14r.tgz
```

**Reading the result without us.** As soon as a job finishes router iteration 1,
`run.log` gets a line like

    A: iteration 1: 86849 overused wires, expected 86849 (+0.0 %): PASS

PASS means within 2 % of the expected figure; DIFFERS means the reload fix does
not work as intended (the old reload behaviour would give roughly +37 %). B and E
have no expected figure and just print theirs. `./collect.sh` repeats these lines
in `summary/iter1.txt`.

**Time and memory.** Each router needs ~2.0-2.2 GB; `run.sh` runs as many at once
as cores and RAM/3 GB allow (all three on a 4-core, 32 GB host). A's iteration 1,
the check, should print 15-30 min after the start. The jobs then run until
they route or the stop rule ends them (overuse rising 8 iterations in a row, or
not below 500 by iteration 40): the default router took 6.3 h for 14 iterations on
the slow dev VM, so expect a few hours per job, possibly overnight for B and E.
A router iteration prints nothing until it ends; the watchdog only kills a
router that has been silent for 180 min (`STALL_ROUTE_MIN`).

**Bring back** `results-cp14r.tgz`, and `out/<job>/top.fasm` of any job that
routed (`collect.sh` lists them), into `build/handoff/cp14r/returned/` on the VM.
EOT
PLACER_ARGS="--placer-heap-beta 0.45" ROUTE_ARGS="-o carry-trim=on" FREQ=100 \
	VARIANTS_FILE="$T/cp14r.variants" README_EXTRA="$T/cp14r.md" \
	PLACED=build/handoff/cp14_results/out/P/placed.json \
	PLACED_NOTE="cp14 job P on the user's host, fork 9935c3f, beta 0.45, carry-trim; same placement as V5" \
	$H/make_package.sh cp14r build/handoff/cp14/inputs/top.json build/handoff/cp14/inputs/clock.xdc "$BIN"

# --- cp12r: H.264 core alone (run 4 netlist), cp12f's placement (openXC7 binary, beta 0.5)
printf '%s\n' \
	'# name<TAB>clock MHz (-)<TAB>stop rule<TAB>router args (- = none)<TAB>placer args (-: reload)<TAB>expected overused wires after iteration 1' \
	$'A\t-\tstop1\t-\t-\t72014' > "$T/cp12r.variants"
cat > "$T/cp12r.md" <<'EOT'
# cp12r: reload check on the H.264 core alone

**What it runs.** One job, no placement: the package ships cp12f's placement of
the run 4 core netlist (openXC7 binary, beta 0.5, no carry options) as
`out/P/placed.json`. Job A routes it with `--no-pack --no-place` and the default
router, using the fork binary at 68242b5, and is stopped after router iteration 1.

**Check 1:** the full flow had 72,014 overused wires after iteration 1; the old
binaries gave 98,726 on this reloaded placement. `run.log` prints

    A: iteration 1: 72014 overused wires, expected 72014 (+0.0 %): PASS

(PASS = within 2 %.)

```bash
sha256sum -c cp12r.tgz.sha256
tar xzf cp12r.tgz && cd cp12r
./run.sh                 # or NO_SCREEN=1 ./run.sh
tail -f run.log          # ~10 min, ~1.8 GB; ends with "all jobs done"
./collect.sh             # results-cp12r.tgz
```

It can run next to cp14r if the host has 2 GB to spare. Bring back
`results-cp12r.tgz` (into `build/handoff/cp12r/returned/` on the VM).
EOT
PLACER_ARGS="--placer-heap-beta 0.5" VARIANTS_FILE="$T/cp12r.variants" README_EXTRA="$T/cp12r.md" \
	PLACED=build/handoff/cp12f/cp12_out/P/placed.json \
	PLACED_NOTE="cp12f job P, openXC7 12b4fb4 binary, beta 0.5" \
	$H/make_package.sh cp12r build/handoff/cp12f/inputs/top.json build/handoff/cp12f/inputs/clock.xdc "$BIN"
