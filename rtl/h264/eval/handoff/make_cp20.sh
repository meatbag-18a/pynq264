#!/usr/bin/env bash
# Package cp20 / cp20b: the real mode A top (rtl/top/mode_a_top.v) after the 2026-12-13 evening fixes
# (hdmi_pkt_parse 6458d20, pts_sync ec8d015, FCLK0 90.91 MHz fdd2c12, cap_audio dfifo BRAM 14d3c69,
# h264_cavlc skid2 7b55444, SAD_DSP 12c0b93, mbwriter BRAM 5d4392e), placed and routed on the host.
# Changes from cp19: the capture region is wider (x 110-183 instead of 128-183, from the
# capture-test-top route r2_s2_wide), FCLK0 is timed at 90.91 MHz (--freq 90.91), and there are two
# netlists from one commit:
#   VARIANT=dsp  -> TAG cp20  (CORE_DEFS=-DSAD_DSP; full job set: the first attempt alone, then bulk)
#   VARIANT=base -> TAG cp20b (fabric SAD; one placement + one route, for comparison)
#   VARIANT=dsp  rtl/h264/eval/handoff/make_cp20.sh [nextpnr binary]
# Needs `source pynq/env.sh`, build/chipdb/, and the netlists in build/areafix/cp20_dsp and
# build/areafix/cp20_base (TOP=mode_a_top STAGE=synth rtl/top/area.sh, plus top.xdc).
set -euo pipefail
cd "$(dirname "$0")/../../../.."
H=rtl/h264/eval/handoff
BIN=${1:-build/nextpnr-skl/obj/nextpnr-himbaechel}   # rtl/h264/eval/handoff/build_host_nextpnr.sh
VARIANT=${VARIANT:?VARIANT=dsp or VARIANT=base}
case $VARIANT in
	dsp)  N=${NETLIST:-build/areafix/cp20_dsp};  TAG=${TAG:-cp20} ;;
	base) N=${NETLIST:-build/areafix/cp20_base}; TAG=${TAG:-cp20b} ;;
	*) echo "VARIANT must be dsp or base" >&2; exit 1 ;;
esac
T=$(mktemp -d); trap 'rm -rf "${T:?}"' EXIT
PL='--placer-heap-beta 0.5 -o heap-patience=15'
RG='-o region=b.:110,0,183,103 -o region=fe.:110,0,183,103'
E='--router2-cong-mult 0.5 --router2-bb-budget'
H0='# name<TAB>clock MHz (-)<TAB>stop rule<TAB>router args (-)<TAB>placer args (-)<TAB>expected iteration-1 overuse (-)<TAB>placement<TAB>group'
if [[ $VARIANT == dsp ]]; then
	printf '%s\n' "$H0" \
		"P0"$'\t-\tplace\t-\t'"$PL $RG"$'\t-\t-\t0' \
		"E0"$'\t-\trule\t'"$E"$'\t-\t-\tP0\t0' \
		"P1"$'\t-\tplace\t-\t'"$PL $RG -o lut-density=0.65"$'\t-\t-\t1' \
		$'A0\t-\trule\t-\t-\t-\tP0\t1' \
		"E1"$'\t-\trule\t'"$E"$'\t-\t-\tP1\t1' \
		"PN"$'\t-\tplace\t-\t'"$PL"$'\t-\t-\t2' \
		"EN"$'\t-\trule\t'"$E"$'\t-\t-\tPN\t2' > "$T/variants"
	GP="0 1"; PAR=3
else
	printf '%s\n' "$H0" \
		"P0"$'\t-\tplace\t-\t'"$PL $RG"$'\t-\t-\t0' \
		"E0"$'\t-\trule\t'"$E"$'\t-\t-\tP0\t0' > "$T/variants"
	GP="0 1"; PAR=1
fi
printf '%s\n' 'clk_px 155' 'clk_sys 130' 'clk_core 86' 'clk_rd 95' > "$T/gates"
cat > "$T/readme.md" <<EOT
# $TAG: place and route the real mode A design ($VARIANT netlist)

**What it runs.** The real top \`mode_a_top\` from master $(cat "$N/synth.rev" 2>/dev/null | sed 's/.*from //; s/,.*//'):
\`$(cat "$N/synth.rev" 2>/dev/null)\`.
New since cp19: the audio packet parser and the PTS Gray decode pipelined (pixel clock), the CAVLC
ready chain cut by a skid stage (core clock), the PS fabric clock FCLK0 timed at **90.91 MHz**
(the pump sets it at boot), BRAM for two LUT-RAMs, and in **cp20** the SAD adders in DSP48E1
SIMD (\`SAD_DSP\`, about -1,400 LUT, -430 CARRY4, +40 DSP). **cp20b** is the same commit without
\`SAD_DSP\`, for comparison. The capture region is **wider**: x 110-183 (was 128-183), y 0-103.
Fork binary 4af8fe5 built for this host's CPU (\`-O3 -march=skylake\`, TCMalloc), \`--freq 90.91\`,
\`-o carry-trim=on\`, HeAP patience 15, beta 0.5.

| package | job | group | what |
|---|---|---|---|
| cp20 | P0, E0 | first, alone | placement with the wider region; route with the box-budget router |
| cp20 | P1, E1 | bulk | as P0/E0 plus \`-o lut-density=0.65\` |
| cp20 | A0 | bulk | routes P0 with the default router |
| cp20 | PN, EN | last | no region (control) |
| cp20b | P0, E0 | alone | as cp20's P0/E0 on the fabric-SAD netlist |

**Run cp20 and cp20b at the same time** (two placements at once; cp20's bulk phase is capped at
3 jobs, so at most 4 jobs run together). When cp20's **E0** ends (\`run.log\`: "E0 end"), run
\`./collect.sh\` there right away and bring back \`results-cp20.tgz\`; same for cp20b's E0. You can
also run \`./collect.sh\` any time after a placement ends: it brings back the post-placement
timing (\`place_metrics.txt\`) before routing finishes.

Clock targets: clk_core 71.67, clk_px 148.5, tclk_g 148.5, clk_sys 125, FCLK0 (clk_rd / aclk) 90.91 MHz.

\`\`\`bash
sha256sum -c $TAG.tgz.sha256
tar xzf $TAG.tgz && cd $TAG
./run.sh                 # screen session cp-$TAG; or NO_SCREEN=1 ./run.sh
tail -f run.log
./collect.sh             # when E0 ends, again when run.log says "all jobs done"
\`\`\`

**Time and memory.** Placement 1.5-4 h, ~1.4 GB; a router ~2 GB. A router stops by itself when its
overuse rises 8 iterations in a row. Bring back \`results-$TAG.tgz\` into \`build/handoff/\` on the VM.
EOT
PLACER_ARGS="" ROUTE_ARGS="-o carry-trim=on --timing-allow-fail" FREQ=90.91 FLOW=reload STALL_MIN=300 PARALLEL=$PAR GROUP_PARALLEL="$GP" \
	VARIANTS_FILE="$T/variants" GATES="$T/gates" README_EXTRA="$T/readme.md" \
	$H/make_package.sh $TAG $N/top.json $N/top.xdc "$BIN"
P=build/handoff/$TAG
echo 1 > $P/SKIP_PLACE   # no job P: every placement is a variant
(cd $P && sha256sum inputs/* chipdb/* bin/nextpnr-himbaechel tools/*.py tools/db/zynq7/xc7z020/tilegrid.json > SHA256SUMS)
tar czf build/handoff/$TAG.tgz -C build/handoff $TAG
(cd build/handoff && sha256sum $TAG.tgz > $TAG.tgz.sha256); ls -la build/handoff/$TAG.tgz
