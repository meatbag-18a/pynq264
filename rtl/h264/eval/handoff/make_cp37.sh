#!/usr/bin/env bash
# Package cp37 (user, 2026-12-16: "a quick cp37"): cp36 re-routed. cp36's results (07-results "cp36"):
#   Pon (clock-tree=on, bram-place=on) died in HeAP: a CARRY4 (alumacc replace_alu$213901) found no legal site
#     after 23 iterations, so Eon never ran;
#   Pof (both off) placed (clk_core 80.55 after placement) and Eof (router growth 0.5 + box budget) went
#     86,000 -> 403 overused wires at iteration 37, then rose to 1,390 at 68 (stop rule). The overuse is in the
#     motion-estimation area (u_win / u_me / u_psad / u_p with u_x's edge: X 65-100, Y 64-100), as in cp26 EB.
# Slower present-cost growth converges late but converges (cp31 SC, 0.35: routed at iteration 97), so cp37
# routes cp36's Pof placement (shipped as out/Pof/placed.json) with slower growth and the new stop rule "slow"
# (16 rising iterations, < 500 by iteration 80, cap 250); a fresh placement at lut-density 0.68 (cp31 E8's
# density: routed in 32 iterations) is the back-up. Same netlist, binary and chipdb as cp36 (sha256-identical).
#   R35: 0.35 + box budget on Pof    R25: 0.25 + box budget on Pof    (start at once)
#   P68 -> E68: plan D93j, lut-density 0.68, both models off; E68 = Eof's router, normal rule
set -euo pipefail
cd "$(dirname "$0")/../../../.."
H=rtl/h264/eval/handoff
BIN=${1:-build/nextpnr-cp35/obj/nextpnr-himbaechel}
N=${NETLIST:-build/areafix/cp36_dsp}; TAG=${TAG:-cp37}
POF=${POF:-build/results-cp36/out/Pof/placed.json}
[[ -f $POF ]] || { echo "make_cp37: $POF missing (tar xzf build/handoff/results-cp36.tgz -C build/results-cp36)" >&2; exit 1; }
[[ $(sha256sum < "$N/top.json") == $(sha256sum < build/handoff/cp36/inputs/top.json) ]] || { echo "make_cp37: $N/top.json is not cp36's netlist" >&2; exit 1; }
[[ $(sha256sum < "$BIN") == $(sha256sum < build/handoff/cp36/bin/nextpnr-himbaechel) ]] || { echo "make_cp37: $BIN is not cp36's binary" >&2; exit 1; }
T=$(mktemp -d); trap 'rm -rf "${T:?}"' EXIT
PL='--placer-heap-beta 0.5 -o heap-patience=15'
H0='# name<TAB>clock MHz (-)<TAB>stop rule<TAB>router args (-)<TAB>placer args (-)<TAB>expected iteration-1 overuse (-)<TAB>placement<TAB>group'
SP='--router2-stale-skip pop --router2-partition-box pins --router2-partition-levels 2 --router2-spec-batch 8 --threads 2'
RD=$(python3 -I rtl/h264/eval/floorplan/plan.py --args-all D93j)
printf '%s\n' "$H0" \
	"R35"$'\t-\tslow\t'"--router2-cong-mult 0.35 --router2-bb-budget $SP -o clock-tree=off"$'\t-\t-\tPof\t0' \
	"R25"$'\t-\tslow\t'"--router2-cong-mult 0.25 --router2-bb-budget $SP -o clock-tree=off"$'\t-\t-\tPof\t0' \
	"P68"$'\t-\tplace\t-\t'"$PL $RD -o lut-density=0.68 -o clock-tree=off -o bram-place=off"$'\t-\t-\t0' \
	"E68"$'\t-\trule\t'"--router2-cong-mult 0.5 --router2-bb-budget $SP -o clock-tree=off"$'\t-\t-\tP68\t0' > "$T/variants"
GP="0 3"; PAR=3
printf '%s\n' 'clk_px 155' 'clk_sys 130' 'clk_core 86' 'clk_rd 95' > "$T/gates"
cat > "$T/readme.md" <<EOT
# $TAG: cp36 re-routed (slower congestion growth), plus a back-up placement

**What it runs.** cp36's design and toolchain unchanged (\`$(cat "$N/synth.rev" 2>/dev/null)\`; HDMI OUT on
BUFIO + BUFR / 5, CAVLC speed-up, plan D93j, fork 71f9a5cf). cp36's Eof got down to 403 overused wires and then
diverged; cp37 routes **the same placement** (cp36 Pof, shipped as \`out/Pof/placed.json\`) with slower growth,
which converges later but converges (cp31 SC routed at iteration 97). No placement is needed for R35/R25.

| job | what |
|---|---|
| R35 | router growth 0.35 + box budget on cp36's Pof, stop rule \`slow\` |
| R25 | router growth 0.25 + box budget on cp36's Pof, stop rule \`slow\` |
| P68 → E68 | back-up: a new placement at LUT density 0.68 (cp36: 0.72), then cp36's router |

All three start at once (2 threads each; E68 starts when P68 has placed, ~40 min). Rule \`slow\`: a router stops after
16 rising iterations, without < 500 overused wires by iteration 80, or at iteration 250. Expect 1-3 hours.

Any job that routes with all clocks passing is enough: \`./collect.sh\` and bring back \`results-$TAG.tgz\`
(the others may be stopped then).

\`\`\`bash
sha256sum -c $TAG.tgz.sha256
tar xzf $TAG.tgz && cd $TAG
STALL_ROUTE_MIN=1440 ./run.sh      # screen session cp-$TAG; or NO_SCREEN=1 ...
tail -f run.log
./collect.sh                       # during routing, and at the end
\`\`\`

Peak RSS: placement ~1.6 GB, router ~2.2 GB each (three jobs: ~6.5 GB). Keep \`bin/\` unchanged during the run.
Clock targets: clk_core 71.43, clk_px 148.5, b.tx1 148.5, clk_sys 125, FCLK0 90.91 MHz (83.33 acceptable).
Bring back \`results-$TAG.tgz\` into \`build/handoff/\` on the VM.
EOT
CHIPDB=${CHIPDB:-build/chipdb/chipdb-xc7z020clg400-1-dspsdf-bufr.bin} \
	PLACED="Pof=$POF" PLACED_NOTE="cp36 Pof (plan D93j, lut-density 0.72, clock-tree/bram-place off, seed 1) from results-cp36.tgz" \
	PLACER_ARGS="" ROUTE_ARGS="-o carry-trim=on --timing-allow-fail" FREQ=90.91 FLOW=reload STALL_MIN=300 PARALLEL=$PAR GROUP_PARALLEL="$GP" \
	VARIANTS_FILE="$T/variants" GATES="$T/gates" README_EXTRA="$T/readme.md" \
	$H/make_package.sh $TAG $N/top.json $N/top.xdc "$BIN"
P=build/handoff/$TAG
echo 1 > $P/SKIP_PLACE   # no job P: every placement is a variant or shipped
(cd $P && sha256sum inputs/* chipdb/* out/Pof/placed.json bin/nextpnr-himbaechel tools/*.py tools/db/zynq7/xc7z020/tilegrid.json > SHA256SUMS)
tar czf build/handoff/$TAG.tgz -C build/handoff $TAG
(cd build/handoff && sha256sum $TAG.tgz > $TAG.tgz.sha256); ls -la build/handoff/$TAG.tgz
