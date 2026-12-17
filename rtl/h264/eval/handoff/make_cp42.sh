#!/usr/bin/env bash
# Package cp42 (user, 2026-12-17 ~15:35: "build cp42"). cp41 (07-results "cp41"): S1 (v0.2's placement + the router
# queue ordered by worst slack) routed best: clk_core 78.73, clk_sys 139.88 (release v0.21). PA died after 5 chain
# evictions (a u_cb chain found no run of single cells: most LUTs sit in LUT+FF / LUT6_2 clusters); ED was legal from
# iteration ~104 but timing rip-up kept going to run.sh's cap (no output).
# Fix: fork cp40-nextpnr dd7d75f0: the eviction also moves small non-chain clusters and serves region chains;
# --router2-tmg-ripup-patience N. Host binary build/nextpnr-cp40/obj (1c7d672c...).
# Every route: growth 0.25 + box budget + --tmg-ripup + --router2-slack-order (S1's) + --router2-tmg-ripup-patience 20.
# Netlist cp39_dsp (v0.2's), plan D93j, clocks timed at 76.92 / 133.33 as cp38-cp41.
#   PA -> EA:  seed 1 again (died in cp40 and cp41): the test of the fix
#   S3:        cp41 PE's placement (shipped; EE routed it at 77.55 without slack order)
#   S4:        cp40 PB's placement (v0.2/v0.21's, shipped), slack order with growth 0.35
#   PF -> EF, PG -> EG: random seeds, cp40 PB's settings
set -euo pipefail
cd "$(dirname "$0")/../../../.."
H=rtl/h264/eval/handoff
BIN=${1:-build/nextpnr-cp40/obj/nextpnr-himbaechel}
N=${NETLIST:-build/areafix/cp39_dsp}; TAG=${TAG:-cp42}; PLAN=${PLAN:-D93j}
grep -q "rtl/h264 from 9b265f7" "$N/synth.rev" || { echo "make_cp42: $N/synth.rev is not rtl/h264 9b265f7" >&2; exit 1; }
grep -q "DIAG=2" "$N/synth.rev" && grep -q -- "-DSAD_DSP -DPACC_DSP" "$N/synth.rev" || { echo "make_cp42: $N/synth.rev lacks DIAG=2 or the CORE_DEFS" >&2; exit 1; }
! grep -q dirty "$N/synth.rev" || { echo "make_cp42: $N was synthesised from a dirty tree" >&2; exit 1; }
[[ -x $BIN ]] || { echo "make_cp42: no $BIN (build/nextpnr-cp40/build_host.sh)" >&2; exit 1; }
[[ $(git -C build/nextpnr-cp40/src rev-parse --short=8 HEAD) == dd7d75f0 ]] || { echo "make_cp42: build/nextpnr-cp40/src is not dd7d75f0" >&2; exit 1; }
grep -qa "units; no free fit anywhere" "$BIN" && grep -qa "router2-tmg-ripup-patience" "$BIN" || { echo "make_cp42: $BIN lacks the eviction fallback (rebuild)" >&2; exit 1; }
PB=${PB:-build/results-cp40/out/PB/placed.json}; PE=${PE:-build/results-cp41/out/PE/placed.json}
for f in "$PB" "$PE"; do [[ -f $f ]] || { echo "make_cp42: no $f (unpack results-cp40 / results-cp41 under build/)" >&2; exit 1; }; done
T=$(mktemp -d); trap 'rm -rf "${T:?}"' EXIT
PL='--placer-heap-beta 0.5 -o heap-patience=15 --placer-heap-cell-placement-timeout 64'
H0='# name<TAB>clock MHz (-)<TAB>stop rule<TAB>router args (-)<TAB>placer args (-)<TAB>expected iteration-1 overuse (-)<TAB>placement<TAB>group'
SP='--router2-stale-skip pop --router2-partition-box pins --router2-partition-levels 2 --router2-spec-batch 8 --threads 2'
RT="--router2-cong-mult 0.25 --router2-bb-budget --tmg-ripup --router2-slack-order --router2-tmg-ripup-patience 20 $SP -o clock-tree=off"
RD=$(python3 -I rtl/h264/eval/floorplan/plan.py --args-all "$PLAN")
PA="$PL $RD -o clock-tree=off -o bram-place=off"
printf '%s\n' "$H0" \
	"PA"$'\t-\tplace\t-\t'"$PA -o lut-density=0.72"$'\t-\t-\t0' \
	"S3"$'\t-\tslow\t'"$RT"$'\t-\t-\tPE\t0' \
	"S4"$'\t-\tslow\t'"${RT/--router2-cong-mult 0.25/--router2-cong-mult 0.35}"$'\t-\t-\tPB\t0' \
	"EA"$'\t-\tslow\t'"$RT"$'\t-\t-\tPA\t0' \
	"PF"$'\t-\tplace\t-\t'"$PA -o lut-density=0.72 -r"$'\t-\t-\t0' \
	"EF"$'\t-\tslow\t'"$RT"$'\t-\t-\tPF\t0' \
	"PG"$'\t-\tplace\t-\t'"$PA -o lut-density=0.72 -r"$'\t-\t-\t0' \
	"EG"$'\t-\tslow\t'"$RT"$'\t-\t-\tPG\t0' > "$T/variants"
# clk_sys timed at 133.33 (sysclk 7.5 ns), clk_core at 76.92 (its own constraint wins over the derived 76.2)
{ sed -E 's/-period 8\.00 (\[get_ports \{ sysclk \}\])/-period 7.500 \1/' "$N/top.xdc"
  printf '\n# cp38-cp40: clk_core over-constrained to the next PLL divider (VCO 1000 / 13 = 76.92 MHz; the netlist PLL stays / 14 = 71.43)\ncreate_clock -period 13.000 [get_nets { b.mcore.ccore_u }]\n'; } > "$T/clock.xdc"
grep -q -- '-period 7.500 \[get_ports { sysclk }\]' "$T/clock.xdc" || { echo "make_cp42: sysclk period not rewritten" >&2; exit 1; }
printf '%s\n' 'clk_px 155' 'clk_sys 130' 'clk_core 86' 'clk_rd 95' > "$T/gates"
cat > "$T/readme.md" <<EOT
# $TAG: more seeds on v0.21's recipe, with the placer and router fixes from cp41

**What it runs.** \`$(cat "$N/synth.rev")\` (v0.2's netlist). nextpnr fork dd7d75f0: a carry chain that finds no
place now also moves small LUT+FF groups aside (cp41's PA died for want of that), and a route that has been legal
for 20 iterations finishes even if a net still misses the raised timing targets (cp41's ED ran to the cap and wrote
nothing). Every route uses v0.21's recipe: growth 0.25 + box budget + timing-driven rip-up + the queue ordered by
worst slack. The tools aim at clk_core **76.92** (runs 71.43) and clk_sys **133.33** (runs 125); \`FAIL at 76.92\` /
\`FAIL at 133.33\` with an Fmax above 71.43 / 125 is fine.

| job | what |
|---|---|
| PA → EA | seed 1 again (died in cp40 and cp41): the test of the fix |
| S3 | cp41 PE's placement (shipped; EE routed it at 77.55 without the slack order) |
| S4 | cp40 PB's placement (v0.21's, shipped), slack order with growth 0.35 |
| PF → EF, PG → EG | two more random seeds |

Three jobs at a time (2 threads each): PA, S3 and S4 start at once; PF and PG as slots free; each route follows its
placement. Expect ~3-3.5 hours. A warning "Cluster ... placed at ... by moving N cells away" in a placement log is
the fallback at work; "no more timing rip-up" in a route log is the patience limit.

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
	PLACED="PB=$PB PE=$PE" PLACED_NOTE="cp40 PB (v0.2/v0.21: D93j, lut-density 0.72, seed 10096123950424812514) and cp41 PE (D93j, lut-density 0.72, random seed)" \
	PLACER_ARGS="" ROUTE_ARGS="-o carry-trim=on --timing-allow-fail" FREQ=90.91 FLOW=reload STALL_MIN=300 PARALLEL=3 \
	VARIANTS_FILE="$T/variants" GATES="$T/gates" README_EXTRA="$T/readme.md" \
	$H/make_package.sh $TAG $N/top.json "$T/clock.xdc" "$BIN"
P=build/handoff/$TAG
echo 1 > $P/SKIP_PLACE   # no job P: every placement is a variant or shipped
(cd $P && sha256sum inputs/* chipdb/* out/PB/placed.json out/PE/placed.json bin/nextpnr-himbaechel tools/*.py tools/db/zynq7/xc7z020/tilegrid.json > SHA256SUMS)
tar czf build/handoff/$TAG.tgz -C build/handoff $TAG
(cd build/handoff && sha256sum $TAG.tgz > $TAG.tgz.sha256); ls -la build/handoff/$TAG.tgz
