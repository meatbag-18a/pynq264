#!/usr/bin/env bash
# Package cp14d (closure plan A2 + A3, docs/prompts/closure-plan-mode-a.md): four
# placements of the combined CP14 netlist on the host, no routing. Three with the capture
# region and a per-bin LUT density target of 0.75 / 0.70 / 0.65, one at 0.70 without
# regions (control), and a fifth, queued last, at 0.70 with the PS-side capture engine
# left out of the region. Needs the fork binary with -o region and -o lut-density
# (vendor/nextpnr.md).
#   rtl/h264/eval/handoff/make_cp14d.sh [nextpnr binary, default pynq/opt/bin/nextpnr-himbaechel]
#   -> build/handoff/cp14d.tgz, build/handoff/cp12d.tgz (+ .sha256)
# cp12d: the same density option on the H.264 core alone (Run 4's netlist, cp12f's
# placement command), four placements: no target (the fork binary's own baseline), 0.72,
# 0.65 and 0.78. The VM run at 0.72 was stopped before it ended (docs/phases/07-results.md,
# A2/A3), so the core check of the option is this package. CORE=0 skips it.
# Env, for a dry run on another design: TAG, JSON, XDC, REGION (the -o region options),
# REGION_X (those of the fifth job),
# CARRY (extra args for every job, default "-o carry-trim=on"), FREQ (default 100).
# Needs `source pynq/env.sh` and build/chipdb/.
set -euo pipefail
cd "$(dirname "$0")/../../../.."
H=rtl/h264/eval/handoff
BIN=${1:-pynq/opt/bin/nextpnr-himbaechel}
TAG=${TAG:-cp14d}
JSON=${JSON:-build/handoff/cp14/inputs/top.json} XDC=${XDC:-build/handoff/cp14/inputs/clock.xdc}
# The capture design (b.) beside the HDMI I/O and its MMCMs on the right edge. b.aud.cap is
# the PS-side capture engine (FCLK0 domain, AXI to the PS7 at the far left). Capture alone
# placed better with it inside the region than exempt (docs/phases/07-results.md, A2/A3), so
# it is inside; job D70X tries the exemption on the combined design.
REGION=${REGION:--o region=b.:128,0,183,103}
REGION_X=${REGION_X:--o region=b.:128,0,183,103 -o region=b.aud.cap.:none}
T=$(mktemp -d); trap 'rm -rf "${T:?}"' EXIT
printf '%s\n' \
	'# name<TAB>clock MHz (-)<TAB>stop rule<TAB>router args (-)<TAB>placer args' \
	"D75"$'\t-\tplace\t-\t'"-o lut-density=0.75 $REGION" \
	"D70"$'\t-\tplace\t-\t'"-o lut-density=0.70 $REGION" \
	"D65"$'\t-\tplace\t-\t'"-o lut-density=0.65 $REGION" \
	"C70"$'\t-\tplace\t-\t'"-o lut-density=0.70" \
	"D70X"$'\t-\tplace\t-\t'"-o lut-density=0.70 $REGION_X" > "$T/variants"
printf '%s\n' 'clk_px 155' 'clk_sys 130' 'clk_core 82' 'clk_rd 100' > "$T/gates"
cat > "$T/readme.md" <<'EOT'
# cp14d: placement with a capture region and a per-bin density target

**What it runs.** Five placements of the combined mode A design (CP14 netlist), four in
parallel and a fifth when a slot frees, **no routing**. The binary is the nextpnr fork with two new options
(fpga-video-mirror `vendor/nextpnr.md`): `-o region=<prefix>:x0,y0,x1,y1` keeps a
hierarchy's cells in a rectangle (soft: others may use it too), and
`-o lut-density=F` makes the placer spread LUTs to at most the fraction F of the LUT
positions of every tile.

| job | density target | capture region |
|---|---|---|
| D75 | 0.75 | `b.` (all of the capture design) in grid x 128-183, y 0-103, beside the HDMI I/O |
| D70 | 0.70 | the same |
| D65 | 0.65 | the same |
| C70 | 0.70 | none (control: what the density target does alone) |
| D70X | 0.70 | as D70, but `b.aud.cap.` (the PS-side capture engine) left free. Queued last; `VARIANTS="D75 D70 D65 C70" ./run.sh` leaves it out |

All jobs: `--freq 100`, `-o carry-trim=on`, seed 1, placer beta at its default.

**Run it** (Debian 13 or newer; details further down):

```bash
sha256sum -c cp14d.tgz.sha256
tar xzf cp14d.tgz && cd cp14d
./run.sh                 # screen session cp-cp14d; or NO_SCREEN=1 ./run.sh
tail -f run.log          # timeline
./collect.sh             # once run.log says "all jobs done"
```

**Time and memory.** Each job needs ~2.2 GB and one core; `run.sh` runs as many at once
as cores and RAM/3 GB allow (four on a 4-core, 16 GB host, the fifth when one ends;
`PARALLEL=n` overrides).
The earlier placements of this design took 35-100 min on this host. With the density
target HeAP iterations take about as long as before, but it runs more of them, because
the legal placement keeps improving (seen on the core alone on the VM; not measured on
this design yet): expect 45 min to 3 h per job. A placement prints one line per HeAP iteration (minutes
apart) and nothing during some phases, so this package's stall limit is **240 min**
without log output (`STALL_MIN`; the runner's own default of 25 would kill a healthy
placement). A job that is still silent after 4 h is hung.

**Reading the result without us.** When a job ends, `run.log` gets its post-placement
Fmax per clock next to the gate, and what it occupied:

    D70 end: exit 0, 3120 s, peak RSS 2150 MB
      D70: after placement b.aud.a.clk_sys      131.20 MHz (gate 130): PASS
      D70: after placement b.aud.a.clk_px       157.80 MHz (gate 155): PASS
      D70: after placement b.clk_core            83.10 MHz (gate 82): PASS
      D70: after placement b.aud.a.clk_rd       104.00 MHz (gate 100): PASS
      D70: Soft region 'b.' after placement: ... 0 outside ...
      D70: LUT positions after placement: 41084 SLICE_LUTX cells occupy ... positions

(figures invented for the example). Wanted: `clk_px` >= 155, `clk_sys` >= 130,
`clk_core` >= 82, `clk_rd` >= 100 MHz. For comparison, the placement without regions or
a density target (beta 0.45) had 131.04 / 112.94 / 72.93 / 109.59 MHz and 32,752
positions. `tclk_g` has no gate (374 MHz before).
`./collect.sh` writes `summary/place.txt` (these lines for every job) and
`summary/<job>-lut-density.txt`: LUT occupancy per 8x8-tile bin, one digit per bin
(0-9 = 0-100 %). Wanted there: no bin above ~80 % (digit 8), and the right-hand block
(columns from x = 136, rows 0-103) in use.

**Bring back** `results-cp14d.tgz` and `placements-cp14d.tgz` (every `placed.json`,
~15 MB each compressed: they feed the router runs that follow), into
`build/handoff/cp14d/returned/` on the VM.
EOT
PLACER_ARGS="" ROUTE_ARGS="${CARRY--o carry-trim=on}" FREQ=${FREQ:-100} STALL_MIN=240 \
	VARIANTS_FILE="$T/variants" GATES="$T/gates" README_EXTRA="$T/readme.md" \
	$H/make_package.sh "$TAG" "$JSON" "$XDC" "$BIN"

[[ ${CORE:-1} == 1 ]] || exit 0
# --- cp12d: core alone
printf '%s\n' \
	'# name<TAB>clock MHz (-)<TAB>stop rule<TAB>router args (-)<TAB>placer args' \
	"K50"$'\t-\tplace\t-\t'"--placer-heap-beta 0.5" \
	"K72"$'\t-\tplace\t-\t'"--placer-heap-beta 0.5 -o lut-density=0.72" \
	"K65"$'\t-\tplace\t-\t'"--placer-heap-beta 0.5 -o lut-density=0.65" \
	"K78"$'\t-\tplace\t-\t'"--placer-heap-beta 0.5 -o lut-density=0.78" > "$T/kvariants"
printf '%s\n' 'core.clk 69.51' > "$T/kgates"
cat > "$T/kreadme.md" <<'EOT'
# cp12d: the LUT density target on the H.264 core alone

**What it runs.** Four placements of the core alone (Run 4's netlist, the command of
cp12f's job P: `--freq 91`, beta 0.5, seed 1), **no routing**, with the nextpnr fork that
has `-o lut-density=F` (the placer spreads LUTs to at most the fraction F of the LUT
positions of every tile; fpga-video-mirror `vendor/nextpnr.md`).

| job | density target | |
|---|---|---|
| K50 | none | the fork binary's own baseline (the old one, 69.51 MHz, is from the openXC7 binary) |
| K72 | 0.72 | the setting we expect to use |
| K65 | 0.65 | |
| K78 | 0.78 | |

This is the check of the option on a real design: on the dev VM a 0.72 run was stopped
after 13 HeAP iterations (40 min there), still improving.

```bash
sha256sum -c cp12d.tgz.sha256
tar xzf cp12d.tgz && cd cp12d
./run.sh                 # screen session cp-cp12d; or NO_SCREEN=1 ./run.sh
tail -f run.log
./collect.sh             # once run.log says "all jobs done"
```

**Time and memory.** ~1.1 GB and one core per job, all four in parallel; cp12f's
placement took 15 min on this host (11 HeAP iterations). With a density target HeAP runs
more iterations, because the legal placement keeps improving (it stops after five
iterations without a better one): on the VM, iteration 13 was the best so far, at 11 %
less wirelength than the baseline's best, and iterations took as long as without the
option. Expect 20-60 min per job. It can run next to cp14d if
the host has the cores. Stall limit 240 min, as in cp14d.

**Reading the result.** When a job ends, `run.log` gets

    K72: after placement core.clk               70.10 MHz (gate 69.51): PASS
    K72: HeAP Placer Time: 1500.00s
    K72: LUT positions after placement: 34936 SLICE_LUTX cells occupy ... positions

(figures invented). The "gate" is the old baseline, 69.51 MHz, for comparison only: a
density target is allowed to cost a little here; K50 is the like-for-like baseline. `./collect.sh` writes
`summary/place.txt` and `summary/<job>-lut-density.txt` (LUT occupancy per 8x8-tile bin,
one digit per bin, 0-9 = 0-100 %; wanted: no bin above digit 8 with a target, and the
right-hand block, columns from x = 136, in use).

**Bring back** `results-cp12d.tgz` and `placements-cp12d.tgz`, into
`build/handoff/cp12d/returned/` on the VM.
EOT
PLACER_ARGS="" STALL_MIN=240 VARIANTS_FILE="$T/kvariants" GATES="$T/kgates" README_EXTRA="$T/kreadme.md" \
	$H/make_package.sh "${CORE_TAG:-cp12d}" "${CORE_JSON:-build/handoff/run4/inputs/top.json}" \
	"${CORE_XDC:-build/handoff/run4/inputs/clock.xdc}" "$BIN"
