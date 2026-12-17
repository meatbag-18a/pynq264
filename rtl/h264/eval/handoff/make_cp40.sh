#!/usr/bin/env bash
# Package cp40 (user, 2026-12-17 ~08:00: "tell me what went wrong with cp39 and generate a new cp40 with all lessons
# learned"). Lessons from cp36-cp39 (07-results "cp38 / cp39 results"):
#   1. cp39 PR and PRr (and cp36 Pon, cp33 P1/P2) died in HeAP: "Unable to find legal placement" for a CARRY4 of an
#      UNREGIONED 32-bit counter (enc.core.st_bits / s1f_wp, enc.regs.wr_ptr). The strict legaliser had a fallback for
#      single cells (control-set eviction) and for region cells (nearest fit outside), none for an unregioned chain.
#      -> fork branch cp40-nextpnr f631bdb2 (= cp35-nextpnr 71f9a5cf + that fallback; a design that legalises is
#      unchanged), host binary build/nextpnr-cp40/obj; and --placer-heap-cell-placement-timeout 64 (100M attempts,
#      ~6 min, instead of 800M / ~50 min before a stuck cell takes its fallback).
#   2. Timing-driven rip-up is what bought margin: cp38 C25t (--tmg-ripup) routed clk_core 77.38 / clk_sys 141.20 /
#      clk_px 174.67, against 73.17 / 125.99 / 154.23 for the same placement without it (C25 = R25, bit for bit).
#      -> every route: growth 0.25 + box budget + --tmg-ripup, stop rule slow (C25t: 142 iterations, 57 min).
#   3. Asking for faster clocks alone changed nothing (C25 = R25, P77 = Pof): kept anyway (clk_core timed at 76.92,
#      clk_sys at 133.33), since C25t's rip-up ran against those targets.
#   4. Seed 1 is no promise on a new netlist: three placements.
#   5. The retimed netlist (rtl/h264 9b265f7: the s2_ipred -> s2_xform ready loop registered; all gates passed,
#      54/54 identical incl. cycles): build/areafix/cp39_dsp, plan D93j.
#   PA -> EA: seed 1, lut-density 0.72 (cp36 Pof's settings)
#   PB -> EB: random seed (-r, logged), lut-density 0.72
#   PC -> EC: random seed, lut-density 0.70
set -euo pipefail
cd "$(dirname "$0")/../../../.."
H=rtl/h264/eval/handoff
BIN=${1:-build/nextpnr-cp40/obj/nextpnr-himbaechel}
N=${NETLIST:-build/areafix/cp39_dsp}; TAG=${TAG:-cp40}; PLAN=${PLAN:-D93j}
grep -q "rtl/h264 from 9b265f7" "$N/synth.rev" || { echo "make_cp40: $N/synth.rev is not rtl/h264 9b265f7" >&2; exit 1; }
grep -q "DIAG=2" "$N/synth.rev" && grep -q -- "-DSAD_DSP -DPACC_DSP" "$N/synth.rev" || { echo "make_cp40: $N/synth.rev lacks DIAG=2 or the CORE_DEFS" >&2; exit 1; }
! grep -q dirty "$N/synth.rev" || { echo "make_cp40: $N was synthesised from a dirty tree" >&2; exit 1; }
[[ -x $BIN ]] || { echo "make_cp40: no $BIN (build/nextpnr-cp40/build_host.sh)" >&2; exit 1; }
[[ $(git -C build/nextpnr-cp40/src rev-parse --short=8 HEAD) == f631bdb2 ]] || { echo "make_cp40: build/nextpnr-cp40/src is not f631bdb2" >&2; exit 1; }
T=$(mktemp -d); trap 'rm -rf "${T:?}"' EXIT
PL='--placer-heap-beta 0.5 -o heap-patience=15 --placer-heap-cell-placement-timeout 64'
H0='# name<TAB>clock MHz (-)<TAB>stop rule<TAB>router args (-)<TAB>placer args (-)<TAB>expected iteration-1 overuse (-)<TAB>placement<TAB>group'
SP='--router2-stale-skip pop --router2-partition-box pins --router2-partition-levels 2 --router2-spec-batch 8 --threads 2'
RT="--router2-cong-mult 0.25 --router2-bb-budget --tmg-ripup $SP -o clock-tree=off"
RD=$(python3 -I rtl/h264/eval/floorplan/plan.py --args-all "$PLAN")
PA="$PL $RD -o clock-tree=off -o bram-place=off"
printf '%s\n' "$H0" \
	"PA"$'\t-\tplace\t-\t'"$PA -o lut-density=0.72"$'\t-\t-\t0' \
	"EA"$'\t-\tslow\t'"$RT"$'\t-\t-\tPA\t0' \
	"PB"$'\t-\tplace\t-\t'"$PA -o lut-density=0.72 -r"$'\t-\t-\t0' \
	"EB"$'\t-\tslow\t'"$RT"$'\t-\t-\tPB\t0' \
	"PC"$'\t-\tplace\t-\t'"$PA -o lut-density=0.70 -r"$'\t-\t-\t0' \
	"EC"$'\t-\tslow\t'"$RT"$'\t-\t-\tPC\t0' > "$T/variants"
# clk_sys timed at 133.33 (sysclk 7.5 ns), clk_core at 76.92 (its own constraint wins over the derived 76.2)
{ sed -E 's/-period 8\.00 (\[get_ports \{ sysclk \}\])/-period 7.500 \1/' "$N/top.xdc"
  printf '\n# cp38-cp40: clk_core over-constrained to the next PLL divider (VCO 1000 / 13 = 76.92 MHz; the netlist PLL stays / 14 = 71.43)\ncreate_clock -period 13.000 [get_nets { b.mcore.ccore_u }]\n'; } > "$T/clock.xdc"
grep -q -- '-period 7.500 \[get_ports { sysclk }\]' "$T/clock.xdc" || { echo "make_cp40: sysclk period not rewritten" >&2; exit 1; }
printf '%s\n' 'clk_px 155' 'clk_sys 130' 'clk_core 86' 'clk_rd 95' > "$T/gates"
cat > "$T/readme.md" <<EOT
# $TAG: the retimed netlist, a placer that no longer dies on a carry chain, timing-driven rip-up

**What it runs.** \`$(cat "$N/synth.rev")\`: cp36's design with the s2_ipred → s2_xform ready path registered
(the netlist cp39 tried to place). New nextpnr build (fork f631bdb2): when a carry chain of logic without a
floorplan region finds no legal place, it now takes the nearest free fit instead of ending the run (what killed
both cp39 placements, and cp36's Pon). Every route uses timing-driven rip-up, which gave cp38 C25t its margin
(clk_core 77.38, clk_sys 141.20). As cp38/cp39 the tools aim at clk_core **76.92** (runs 71.43) and clk_sys
**133.33** (runs 125); \`FAIL at 76.92\` / \`FAIL at 133.33\` with an Fmax above 71.43 / 125 is fine.

| job | what |
|---|---|
| PA → EA | placed with cp36 Pof's settings (seed 1), routed as cp38 C25t |
| PB → EB | the same with a random seed (logged) |
| PC → EC | random seed, LUT density 0.70 instead of 0.72 |

All three placements start at once (~40-50 min); each route follows its placement (2 threads each, ~1 hour;
C25t took 142 iterations). Stop rule \`slow\`. A line "Cluster ... (no region) placed at the nearest free fit" in a
placement log is the new fallback at work, not an error.

Let all routes end if you can (the best clk_core wins), then \`./collect.sh\` and bring back \`results-$TAG.tgz\`.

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
	PLACER_ARGS="" ROUTE_ARGS="-o carry-trim=on --timing-allow-fail" FREQ=90.91 FLOW=reload STALL_MIN=300 PARALLEL=3 \
	VARIANTS_FILE="$T/variants" GATES="$T/gates" README_EXTRA="$T/readme.md" \
	$H/make_package.sh $TAG $N/top.json "$T/clock.xdc" "$BIN"
P=build/handoff/$TAG
echo 1 > $P/SKIP_PLACE   # no job P: every placement is a variant
(cd $P && sha256sum inputs/* chipdb/* bin/nextpnr-himbaechel tools/*.py tools/db/zynq7/xc7z020/tilegrid.json > SHA256SUMS)
tar czf build/handoff/$TAG.tgz -C build/handoff $TAG
(cd build/handoff && sha256sum $TAG.tgz > $TAG.tgz.sha256); ls -la build/handoff/$TAG.tgz
