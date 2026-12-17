#!/usr/bin/env bash
# Package cp41 (user, 2026-12-17 ~10:35: "investigate why the other jobs failed, fix them, and give me a cp41 ... to
# hopefully find an even better solution"). cp40: PB -> EB routed (clk_core 77.18, clk_sys 139.08: release v0.2);
# PA and PC died in HeAP again on an unregioned carry chain (enc.core.s1f_wp): f631bdb2's nearest-free-fit fallback
# ran but found no run of entirely free sites (the LUT-density limit leaves a cell in nearly every slice).
# Fix: fork cp40-nextpnr 82ff38f7: such a cluster now takes the nearest run where it fits by moving the single cells
# there (queued again), as evict_for does for a flip-flop. Host binary build/nextpnr-cp40/obj (052bf4a9...).
# Same netlist (cp39_dsp, rtl/h264 9b265f7), plan D93j, clocks timed as cp38-cp40 (76.92 / 133.33), EB's router
# (0.25 + box budget + --tmg-ripup, rule slow).
#   PA -> EA:  cp40 PA again (seed 1: it died there; the direct test of the fix)
#   PD -> ED:  random seed, --placer-heap-timingweight 20 (EB lost 11.5 MHz clk_core from placement to route)
#   PE -> EE:  random seed, as cp40 PB
#   S1, S2:    cp40 PB's placement (shipped): EB + --router2-slack-order; EB with growth 0.15
set -euo pipefail
cd "$(dirname "$0")/../../../.."
H=rtl/h264/eval/handoff
BIN=${1:-build/nextpnr-cp40/obj/nextpnr-himbaechel}
N=${NETLIST:-build/areafix/cp39_dsp}; TAG=${TAG:-cp41}; PLAN=${PLAN:-D93j}
grep -q "rtl/h264 from 9b265f7" "$N/synth.rev" || { echo "make_cp41: $N/synth.rev is not rtl/h264 9b265f7" >&2; exit 1; }
grep -q "DIAG=2" "$N/synth.rev" && grep -q -- "-DSAD_DSP -DPACC_DSP" "$N/synth.rev" || { echo "make_cp41: $N/synth.rev lacks DIAG=2 or the CORE_DEFS" >&2; exit 1; }
! grep -q dirty "$N/synth.rev" || { echo "make_cp41: $N was synthesised from a dirty tree" >&2; exit 1; }
[[ -x $BIN ]] || { echo "make_cp41: no $BIN (build/nextpnr-cp40/build_host.sh)" >&2; exit 1; }
[[ $(git -C build/nextpnr-cp40/src rev-parse --short=8 HEAD) == 82ff38f7 ]] || { echo "make_cp41: build/nextpnr-cp40/src is not 82ff38f7" >&2; exit 1; }
grep -qa "no free fit anywhere" "$BIN" || { echo "make_cp41: $BIN lacks the eviction fallback (rebuild)" >&2; exit 1; }
PB=${PB:-build/results-cp40/out/PB/placed.json}
[[ -f $PB ]] || { echo "make_cp41: no $PB (tar xzf build/handoff/results-cp40.tgz -C build/results-cp40)" >&2; exit 1; }
T=$(mktemp -d); trap 'rm -rf "${T:?}"' EXIT
PL='--placer-heap-beta 0.5 -o heap-patience=15 --placer-heap-cell-placement-timeout 64'
H0='# name<TAB>clock MHz (-)<TAB>stop rule<TAB>router args (-)<TAB>placer args (-)<TAB>expected iteration-1 overuse (-)<TAB>placement<TAB>group'
SP='--router2-stale-skip pop --router2-partition-box pins --router2-partition-levels 2 --router2-spec-batch 8 --threads 2'
RT="--router2-cong-mult 0.25 --router2-bb-budget --tmg-ripup $SP -o clock-tree=off"
RD=$(python3 -I rtl/h264/eval/floorplan/plan.py --args-all "$PLAN")
PA="$PL $RD -o clock-tree=off -o bram-place=off"
printf '%s\n' "$H0" \
	"PA"$'\t-\tplace\t-\t'"$PA -o lut-density=0.72"$'\t-\t-\t0' \
	"S1"$'\t-\tslow\t'"$RT --router2-slack-order"$'\t-\t-\tPB\t0' \
	"S2"$'\t-\tslow\t'"${RT/--router2-cong-mult 0.25/--router2-cong-mult 0.15}"$'\t-\t-\tPB\t0' \
	"EA"$'\t-\tslow\t'"$RT"$'\t-\t-\tPA\t0' \
	"PD"$'\t-\tplace\t-\t'"$PA -o lut-density=0.72 --placer-heap-timingweight 20 -r"$'\t-\t-\t0' \
	"ED"$'\t-\tslow\t'"$RT"$'\t-\t-\tPD\t0' \
	"PE"$'\t-\tplace\t-\t'"$PA -o lut-density=0.72 -r"$'\t-\t-\t0' \
	"EE"$'\t-\tslow\t'"$RT"$'\t-\t-\tPE\t0' > "$T/variants"
# clk_sys timed at 133.33 (sysclk 7.5 ns), clk_core at 76.92 (its own constraint wins over the derived 76.2)
{ sed -E 's/-period 8\.00 (\[get_ports \{ sysclk \}\])/-period 7.500 \1/' "$N/top.xdc"
  printf '\n# cp38-cp40: clk_core over-constrained to the next PLL divider (VCO 1000 / 13 = 76.92 MHz; the netlist PLL stays / 14 = 71.43)\ncreate_clock -period 13.000 [get_nets { b.mcore.ccore_u }]\n'; } > "$T/clock.xdc"
grep -q -- '-period 7.500 \[get_ports { sysclk }\]' "$T/clock.xdc" || { echo "make_cp41: sysclk period not rewritten" >&2; exit 1; }
printf '%s\n' 'clk_px 155' 'clk_sys 130' 'clk_core 86' 'clk_rd 95' > "$T/gates"
cat > "$T/readme.md" <<EOT
# $TAG: hunting for a better route than v0.2 (cp40 EB), with the placer fix for the jobs that died

**What it runs.** \`$(cat "$N/synth.rev")\` (v0.2's netlist). nextpnr fork 82ff38f7: when a carry chain of logic
without a floorplan region finds no legal place, it now moves the single cells off the nearest spot where it fits
(cp40's PA and PC died there; f631bdb2's first fallback only looked for entirely free spots, and there were none).
Every route as cp40 EB (growth 0.25 + box budget + timing-driven rip-up). The tools aim at clk_core **76.92** (runs
71.43) and clk_sys **133.33** (runs 125); \`FAIL at 76.92\` / \`FAIL at 133.33\` with an Fmax above 71.43 / 125 is fine.

| job | what |
|---|---|
| PA → EA | cp40 PA again (seed 1, which died in cp40): the test of the fix |
| S1 | cp40 PB's placement (shipped, the one v0.2 routed), router ordered by worst slack (\`--router2-slack-order\`) |
| S2 | cp40 PB's placement, slower congestion growth (0.15) |
| PD → ED | random seed, placer timing weight 20 (default 10) |
| PE → EE | random seed, as cp40 PB |

Three jobs at a time (2 threads each): PA, S1 and S2 start at once; PD and PE start as slots free; each route
follows its placement. Expect ~3 hours in all. Stop rule \`slow\`. A warning "Cluster ... (no region) placed ..."
in a placement log is the fallback at work, not an error.

Let all jobs end if you can (the best clk_core wins), then \`./collect.sh\` and bring back \`results-$TAG.tgz\`.

\`\`\`bash
sha256sum -c $TAG.tgz.sha256
tar xzf $TAG.tgz && cd $TAG
STALL_ROUTE_MIN=1440 ./run.sh      # screen session cp-$TAG; or NO_SCREEN=1 ...
tail -f run.log
./collect.sh                       # during routing, and at the end
\`\`\`

Peak RSS: placement ~1.6 GB, router ~2.2 GB each (three at once: ~6.6 GB). Keep \`bin/\` unchanged during the run.
Clock targets: clk_core 71.43 (timed at 76.92), clk_px 148.5, b.tx1 148.5, clk_sys 125 (timed at 133.33),
FCLK0 90.91 MHz. Bring back \`results-$TAG.tgz\` into \`build/handoff/\` on the VM.
EOT
CHIPDB=${CHIPDB:-build/chipdb/chipdb-xc7z020clg400-1-dspsdf-bufr.bin} \
	PLACED="PB=$PB" PLACED_NOTE="cp40 PB (v0.2's placement: D93j, lut-density 0.72, seed 10096123950424812514) from results-cp40.tgz" \
	PLACER_ARGS="" ROUTE_ARGS="-o carry-trim=on --timing-allow-fail" FREQ=90.91 FLOW=reload STALL_MIN=300 PARALLEL=3 \
	VARIANTS_FILE="$T/variants" GATES="$T/gates" README_EXTRA="$T/readme.md" \
	$H/make_package.sh $TAG $N/top.json "$T/clock.xdc" "$BIN"
P=build/handoff/$TAG
echo 1 > $P/SKIP_PLACE   # no job P: every placement is a variant or shipped
(cd $P && sha256sum inputs/* chipdb/* out/PB/placed.json bin/nextpnr-himbaechel tools/*.py tools/db/zynq7/xc7z020/tilegrid.json > SHA256SUMS)
tar czf build/handoff/$TAG.tgz -C build/handoff $TAG
(cd build/handoff && sha256sum $TAG.tgz > $TAG.tgz.sha256); ls -la build/handoff/$TAG.tgz
