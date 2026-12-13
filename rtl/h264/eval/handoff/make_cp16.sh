#!/usr/bin/env bash
# Package cp16: the real mode A design (rtl/top/mode_a_top.v, from master after the motion merge
# f73c389: hdmi_rx_board + fe_video + enc_top + ps7_mode_a), placed and routed on the host.
# Fork 4af8fe5: -o heap-patience, region legalisation, reload keeps the derived clocks.
# The binary is built for the host's CPU (Hades Canyon NUC, Kaby Lake: -O3 -march=skylake) and
# linked with TCMalloc (libtcmalloc_minimal.so.4 from the host's libtcmalloc-minimal4t64).
#   rtl/h264/eval/handoff/make_cp16.sh [nextpnr binary, default build/nextpnr-skl/obj/nextpnr-himbaechel]
# Needs `source pynq/env.sh`, build/chipdb/ and the netlist in build/mode_a_top_m/
# (TOP=mode_a_top OUT=build/mode_a_top_m rtl/top/area.sh).
set -euo pipefail
cd "$(dirname "$0")/../../../.."
H=rtl/h264/eval/handoff
BIN=${1:-build/nextpnr-skl/obj/nextpnr-himbaechel}   # rtl/h264/eval/handoff/build_host_nextpnr.sh
N=${NETLIST:-build/mode_a_top_m}
TAG=${TAG:-cp16}   # cp17 and later: the same package on a newer netlist (TAG=cp17 NETLIST=...)
T=$(mktemp -d); trap 'rm -rf "${T:?}"' EXIT
PL='--placer-heap-beta 0.5 -o heap-patience=15'
RG='-o region=b.:128,0,183,103 -o region=fe.:128,0,183,103'
E='--router2-cong-mult 0.5 --router2-bb-budget'
printf '%s\n' \
	'# name<TAB>clock MHz (-)<TAB>stop rule<TAB>router args (-)<TAB>placer args (-)<TAB>expected iteration-1 overuse (-)<TAB>placement' \
	"PR"$'\t-\tplace\t-\t'"$PL $RG"$'\t-\t-\t1' \
	"PR65"$'\t-\tplace\t-\t'"$PL $RG -o lut-density=0.65"$'\t-\t-\t1' \
	"ER"$'\t-\trule\t'"$E"$'\t-\t-\tPR\t1' \
	"ER65"$'\t-\trule\t'"$E"$'\t-\t-\tPR65\t1' \
	$'AR\t-\trule\t-\t-\t-\tPR\t1' \
	"PN"$'\t-\tplace\t-\t'"$PL"$'\t-\t-\t2' \
	"EN"$'\t-\trule\t'"$E"$'\t-\t-\tPN\t2' > "$T/variants"
printf '%s\n' 'clk_px 155' 'clk_sys 130' 'clk_core 86' 'clk_rd 100' > "$T/gates"
cat > "$T/readme.md" <<EOT
# $TAG: place and route the real mode A design

**What it runs.** The real top \`mode_a_top\` (HDMI passthrough + audio, the capture front end
\`fe_video\`, the encoder \`enc_top\` with the H.264 core, the PS7 with four HP ports), synthesised
from master after the motion-search merge. Fork binary 4af8fe5 built for this host's CPU
(\`-O3 -march=skylake\`) and linked with TCMalloc (needs the Debian package
\`libtcmalloc-minimal4t64\` on the host), \`--freq 100\`, \`-o carry-trim=on\`, HeAP patience 15 (\`-o heap-patience=15\`:
HeAP stops after 15 iterations without a better placement instead of 5).

| job | what |
|---|---|
| PR | placement, capture region: \`b.\` (HDMI receive, passthrough, audio) and \`fe.\` (video front end) in x 128-183, y 0-103, beside the HDMI I/O |
| PR65 | as PR, plus \`-o lut-density=0.65\` |
| PN | placement without a region (control; it and EN start only after every other job has started) |
| ER, ER65, EN | route PR, PR65, PN with the box-budget router (\`--router2-cong-mult 0.5 --router2-bb-budget\`) |
| AR | route PR with the default router |

The router jobs wait for their placement. The reload flow now times every clock at its real
target (fork 4af8fe5), so the final timing report is right this time: clk_core 71.7,
clk_px 148.5, clk_sys 125, clk_rd 100, tclk_g 148.5 MHz.

\`\`\`bash
sha256sum -c $TAG.tgz.sha256
tar xzf $TAG.tgz && cd $TAG
./run.sh                 # screen session cp-$TAG; or NO_SCREEN=1 ./run.sh
tail -f run.log
./collect.sh             # when run.log says "all jobs done" (or after stopping jobs by hand)
\`\`\`

**Time and memory.** A placement of a design this size took 1-2.5 h here with the old stop
rule; with patience 15 expect longer, perhaps 2-4 h. ~1.4 GB per placement, ~2 GB per router.
At most **4 jobs run at once** (placements and routers together; a router job starts only
when its placement has finished). The control placement PN and its router EN come last. A router job stops by itself
when its overuse rises 8 iterations in a row. You can stop any job by hand once its trend is
clear; \`./collect.sh\` works on whatever is there.

**Bring back one file:** \`results-$TAG.tgz\` (logs, summaries, the placements, and \`top.fasm\` of
any job that routed), into \`build/handoff/\` on the VM.
EOT
PLACER_ARGS="" ROUTE_ARGS="-o carry-trim=on --timing-allow-fail" FREQ=100 FLOW=reload STALL_MIN=300 PARALLEL=4 \
	VARIANTS_FILE="$T/variants" GATES="$T/gates" README_EXTRA="$T/readme.md" \
	$H/make_package.sh $TAG $N/top.json $N/top.xdc "$BIN"
P=build/handoff/$TAG
echo 1 > $P/SKIP_PLACE   # no job P: the placements are PR, PR65 and PN
(cd $P && sha256sum inputs/* chipdb/* bin/nextpnr-himbaechel tools/*.py tools/db/zynq7/xc7z020/tilegrid.json > SHA256SUMS)
tar czf build/handoff/$TAG.tgz -C build/handoff $TAG
(cd build/handoff && sha256sum $TAG.tgz > $TAG.tgz.sha256); ls -la build/handoff/$TAG.tgz
