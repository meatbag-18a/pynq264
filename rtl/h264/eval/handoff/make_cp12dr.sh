#!/usr/bin/env bash
# Package cp12dr: route the two good core-alone placements that cp12d returned
# (K65: -o lut-density=0.65, 83.27 MHz after placement; K50: no density target, 79.59 MHz;
# docs/phases/07-results.md "cp12d") with the reload flow. Nothing is placed on the host.
#   rtl/h264/eval/handoff/make_cp12dr.sh [dir with out/K65/placed.json and out/K50/placed.json]
#   -> build/handoff/cp12dr.tgz (+ .sha256)
# The binary and netlist are cp12d's own (a reloaded placement needs the binary that packed it).
# Needs `source pynq/env.sh`, build/chipdb/ and build/handoff/cp12d/.
set -euo pipefail
cd "$(dirname "$0")/../../../.."
H=rtl/h264/eval/handoff
R=${1:-build/handoff/cp12d_results/x}
T=$(mktemp -d); trap 'rm -rf "${T:?}"' EXIT
printf '%s\n' \
	'# name<TAB>clock MHz (-)<TAB>stop rule<TAB>router args (- = none)<TAB>placer args (-: reload)<TAB>expected iteration-1 overuse (-)<TAB>placement' \
	$'E65\t-\trule\t--router2-cong-mult 0.5 --router2-bb-budget\t-\t-\tK65' \
	$'E50\t-\trule\t--router2-cong-mult 0.5 --router2-bb-budget\t-\t-\tK50' \
	$'A65\t-\trule\t-\t-\t-\tK65' > "$T/variants"
cat > "$T/readme.md" <<'EOT'
# cp12dr: route the K65 and K50 core placements (reload flow)

**What it runs.** No placement. The package ships two placements of the H.264 core
alone (run 4 netlist) that cp12d made on this host, and routes them with
`--no-pack --no-place`:

| job | placement | router | what it answers |
|---|---|---|---|
| E65 | K65 (`-o lut-density=0.65`, 83.27 MHz after placement) | `--router2-cong-mult 0.5 --router2-bb-budget` | does the best core placement route, and at what Fmax |
| E50 | K50 (no density target, 79.59 MHz) | the same | the same without the density option |
| A65 | K65 | default router2 | baseline: run 4's default-router floor was 14,302 overused wires |

For comparison, the box-budget router on the combined CP14 placement (cp14r, job E)
fell to 3,251 overused wires at iteration 19 and flattened. A job that reaches 0
finishes by itself and writes `top.fasm`.

```bash
sha256sum -c cp12dr.tgz.sha256
tar xzf cp12dr.tgz && cd cp12dr
./run.sh                 # screen session cp-cp12dr; or NO_SCREEN=1 ./run.sh
tail -f run.log          # timeline; one line per job after router iteration 1
./collect.sh             # once run.log says "all jobs done": results-cp12dr.tgz
```

**Time and memory.** About 2 GB per router; all three run at once on a 4-core,
32 GB host. Iteration 1 prints after ~5-15 min. Each job then runs until it routes
or the stop rule ends it (overuse rising 8 iterations in a row, or not below 500 by
iteration 40): expect 1-3 hours. You can stop a job by hand once its trend is clear
(`kill` its nextpnr); `./collect.sh` works on whatever is there.

**Bring back one file:** `results-cp12dr.tgz`, into `build/handoff/cp12dr_results/`
on the VM.
EOT
PLACER_ARGS="" VARIANTS_FILE="$T/variants" README_EXTRA="$T/readme.md" \
	PLACED="K65=$R/out/K65/placed.json K50=$R/out/K50/placed.json" \
	PLACED_NOTE="cp12d jobs K65 and K50 on the user's host, fork 95024cd, beta 0.5" \
	$H/make_package.sh cp12dr build/handoff/cp12d/inputs/top.json build/handoff/cp12d/inputs/clock.xdc \
	build/handoff/cp12d/bin/nextpnr-himbaechel build/handoff/cp12d/bin/lib
