#!/usr/bin/env bash
# Package cp19 (fast first attempt, then bulk): the real mode A design (rtl/top/mode_a_top.v, from master after the motion merge
# f73c389: hdmi_rx_board + fe_video + enc_top + ps7_mode_a), placed and routed on the host.
# Fork 4af8fe5: -o heap-patience, region legalisation, reload keeps the derived clocks.
# The binary is built for the host's CPU (Hades Canyon NUC, Kaby Lake: -O3 -march=skylake) and
# linked with TCMalloc (libtcmalloc_minimal.so.4 from the host's libtcmalloc-minimal4t64).
#   rtl/h264/eval/handoff/make_cp19.sh [nextpnr binary, default build/nextpnr-skl/obj/nextpnr-himbaechel]
# Needs `source pynq/env.sh`, build/chipdb/ and the netlist in build/mode_a_top_m/
# (TOP=mode_a_top OUT=build/mode_a_top_m rtl/top/area.sh).
set -euo pipefail
cd "$(dirname "$0")/../../../.."
H=rtl/h264/eval/handoff
BIN=${1:-build/nextpnr-skl/obj/nextpnr-himbaechel}   # rtl/h264/eval/handoff/build_host_nextpnr.sh
N=${NETLIST:-build/mode_a_top_m}
TAG=${TAG:-cp19}
T=$(mktemp -d); trap 'rm -rf "${T:?}"' EXIT
PL='--placer-heap-beta 0.5 -o heap-patience=15'
RG='-o region=b.:128,0,183,103 -o region=fe.:128,0,183,103'
E='--router2-cong-mult 0.5 --router2-bb-budget'
printf '%s\n' \
	'# name<TAB>clock MHz (-)<TAB>stop rule<TAB>router args (-)<TAB>placer args (-)<TAB>expected iteration-1 overuse (-)<TAB>placement<TAB>group' \
	"P0"$'\t-\tplace\t-\t'"$PL $RG"$'\t-\t-\t0' \
	"E0"$'\t-\trule\t'"$E"$'\t-\t-\tP0\t0' \
	"P1"$'\t-\tplace\t-\t'"$PL $RG -o lut-density=0.65"$'\t-\t-\t1' \
	"P2"$'\t-\tplace\t-\t'"--placer-heap-beta 0.45 -o heap-patience=15 $RG"$'\t-\t-\t1' \
	$'A0\t-\trule\t-\t-\t-\tP0\t1' \
	"E1"$'\t-\trule\t'"$E"$'\t-\t-\tP1\t1' \
	"E2"$'\t-\trule\t'"$E"$'\t-\t-\tP2\t1' \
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

**Order.** First **one attempt runs alone** (most likely to give a working bitstream), then
the rest **4 at a time**:

| job | group | what |
|---|---|---|
| P0 | first, alone | placement: capture region (\`b.\` HDMI receive/passthrough/audio and \`fe.\` video front end in x 128-183, y 0-103, beside the HDMI I/O), \`--placer-heap-beta 0.5\` |
| E0 | first, alone | routes P0 with the box-budget router (\`--router2-cong-mult 0.5 --router2-bb-budget\`), the only router that has routed the combined design |
| P1, E1 | bulk | as P0/E0 plus \`-o lut-density=0.65\` |
| P2, E2 | bulk | as P0/E0 with \`--placer-heap-beta 0.45\` |
| A0 | bulk | routes P0 with the default router |
| PN, EN | last | no region (control) |

**When E0 ends** (\`run.log\`: "E0 end", followed by its clocks), run \`./collect.sh\` right away and
bring back \`results-$TAG.tgz\`: it holds E0's \`top.fasm\`, from which the bitstream is made. The
bulk jobs carry on; run \`./collect.sh\` again at the end.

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
P0 then E0 run alone; afterwards at most **4 jobs run at once** (placements and routers together;
a router job starts only when its placement has finished). PN and EN come last. A router job stops by itself
when its overuse rises 8 iterations in a row. You can stop any job by hand once its trend is
clear; \`./collect.sh\` works on whatever is there.

**Bring back one file:** \`results-$TAG.tgz\` (logs, summaries, the placements, and \`top.fasm\` of
any job that routed), into \`build/handoff/\` on the VM.
EOT
PLACER_ARGS="" ROUTE_ARGS="-o carry-trim=on --timing-allow-fail" FREQ=100 FLOW=reload STALL_MIN=300 PARALLEL=4 GROUP_PARALLEL="0 1" \
	VARIANTS_FILE="$T/variants" GATES="$T/gates" README_EXTRA="$T/readme.md" \
	$H/make_package.sh $TAG $N/top.json $N/top.xdc "$BIN"
P=build/handoff/$TAG
echo 1 > $P/SKIP_PLACE   # no job P: every placement is a variant
(cd $P && sha256sum inputs/* chipdb/* bin/nextpnr-himbaechel tools/*.py tools/db/zynq7/xc7z020/tilegrid.json > SHA256SUMS)
tar czf build/handoff/$TAG.tgz -C build/handoff $TAG
(cd build/handoff && sha256sum $TAG.tgz > $TAG.tgz.sha256); ls -la build/handoff/$TAG.tgz
