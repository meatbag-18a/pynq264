#!/usr/bin/env bash
# Packages cp15a and cp15b: the combined mode A design after the A4 fanout fixes, placed and
# routed on the host. cp15a = build/mode_a_fe0 (capture + core, 70.3 % pack upper bound),
# cp15b = build/mode_a_fe1 (the same with the front-end stand-in, 75.8 %). Each package
# places twice and routes those placements with the reload flow:
#   P65  --placer-heap-beta 0.5 -o lut-density=0.65   (cp12d: the best core placement)
#   P50  --placer-heap-beta 0.5                        (as CP14 V1)
#   E65, A65: P65 with the box-budget router and with the default router;  E50: P50, box budget.
# No capture region (it fails to legalise next to the core, 07-results "cp14d") and the
# stock HeAP stop rule: both wait for fork changes.
#   rtl/h264/eval/handoff/make_cp15.sh [nextpnr binary, default pynq/opt/bin/nextpnr-himbaechel]
# Needs `source pynq/env.sh`, build/chipdb/, build/mode_a_fe0 and build/mode_a_fe1.
set -euo pipefail
cd "$(dirname "$0")/../../../.."
H=rtl/h264/eval/handoff
BIN=${1:-pynq/opt/bin/nextpnr-himbaechel}
T=$(mktemp -d); trap 'rm -rf "${T:?}"' EXIT
E='--router2-cong-mult 0.5 --router2-bb-budget'
printf '%s\n' \
	'# name<TAB>clock MHz (-)<TAB>stop rule<TAB>router args (-)<TAB>placer args (-)<TAB>expected iteration-1 overuse (-)<TAB>placement' \
	$'P65\t-\tplace\t-\t--placer-heap-beta 0.5 -o lut-density=0.65' \
	$'P50\t-\tplace\t-\t--placer-heap-beta 0.5' \
	"E65"$'\t-\trule\t'"$E"$'\t-\t-\tP65' \
	$'A65\t-\trule\t-\t-\t-\tP65' \
	"E50"$'\t-\trule\t'"$E"$'\t-\t-\tP50' > "$T/variants"
printf '%s\n' 'clk_px 155' 'clk_sys 130' 'clk_core 82' 'clk_rd 100' > "$T/gates"
for ab in a:fe0:"capture + H.264 core" b:fe1:"capture + H.264 core + front-end stand-in"; do
	IFS=: read -r x d what <<<"$ab"; TAG=cp15$x
	cat > "$T/readme.md" <<EOT
# $TAG: place and route the combined mode A design ($what)

**What it runs.** Netlist \`build/mode_a_$d\` (after the A4 fanout fixes), \`--freq 100\`,
\`-o carry-trim=on\`. Two placements, then three router jobs on them (reload flow):

| job | what |
|---|---|
| P65 | placement, \`--placer-heap-beta 0.5 -o lut-density=0.65\` |
| P50 | placement, \`--placer-heap-beta 0.5\` |
| E65 | routes P65, \`--router2-cong-mult 0.5 --router2-bb-budget\` |
| A65 | routes P65, default router |
| E50 | routes P50, box-budget router |

The router jobs wait for their placement (\`run.log\`: "waiting for placement"). After
each placement \`run.log\` prints the Fmax per clock against the gates (clk_px 155,
clk_sys 130, clk_core 82, clk_rd 100 MHz: PASS/FAIL); the final targets after routing
are clk_px 148.5, clk_sys 125, clk_core 71.67, clk_rd 100.

\`\`\`bash
sha256sum -c $TAG.tgz.sha256
tar xzf $TAG.tgz && cd $TAG
./run.sh                 # screen session cp-$TAG; or NO_SCREEN=1 ./run.sh
tail -f run.log
./collect.sh             # when run.log says "all jobs done" (or after stopping jobs by hand)
\`\`\`

**Time and memory.** A placement of this design took 1-2 h on this host (HeAP 3,664 s
at beta 0.5 for CP14) and ~1.1 GB; a router ~2-2.2 GB. On the core alone (cp12dr) both
routers finished in 12-30 min; on the old combined placement they did not converge
(floors of 13.5k and 3.3k overused wires after 2+ hours). A job whose overuse rises 8
iterations in a row is stopped by the rule. cp15a and cp15b can run side by side on a
host with 8 cores and 16 GB free; otherwise run cp15a first.

**Bring back one file:** \`results-$TAG.tgz\` (logs, summaries, both placements, and
\`top.fasm\` of any job that routed), into \`build/handoff/\` on the VM.
EOT
	PLACER_ARGS="" ROUTE_ARGS="-o carry-trim=on" FREQ=100 FLOW=reload STALL_MIN=240 \
		VARIANTS_FILE="$T/variants" GATES="$T/gates" README_EXTRA="$T/readme.md" \
		$H/make_package.sh $TAG build/mode_a_$d/top.json build/mode_a_$d/top.xdc "$BIN"
	echo 1 > build/handoff/$TAG/SKIP_PLACE   # no job P: the placements are P65 and P50
	(cd build/handoff/$TAG && sha256sum inputs/* chipdb/* bin/nextpnr-himbaechel tools/*.py tools/db/zynq7/xc7z020/tilegrid.json > SHA256SUMS)
	tar czf build/handoff/$TAG.tgz -C build/handoff $TAG
	(cd build/handoff && sha256sum $TAG.tgz > $TAG.tgz.sha256); ls -la build/handoff/$TAG.tgz
done
