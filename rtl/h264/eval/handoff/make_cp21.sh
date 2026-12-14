#!/usr/bin/env bash
# Package cp21: as cp20 (make_cp20.sh, SAD_DSP netlist only) on a newer commit. Derived from make_cp20.sh.
# Package cp20 / cp20b (the original header follows): the real mode A top (rtl/top/mode_a_top.v) after the 2026-12-13 evening fixes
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
	dsp)  N=${NETLIST:-build/areafix/cp21_dsp};  TAG=${TAG:-cp21} ;;
	*) echo "cp21 has only VARIANT=dsp" >&2; exit 1 ;;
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
		"E1"$'\t-\trule\t'"$E"$'\t-\t-\tP1\t1' > "$T/variants"
	GP="0 1"; PAR=3
else
	printf '%s\n' "$H0" \
		"P0"$'\t-\tplace\t-\t'"$PL $RG"$'\t-\t-\t0' \
		"E0"$'\t-\trule\t'"$E"$'\t-\t-\tP0\t0' > "$T/variants"
	GP="0 1"; PAR=1
fi
printf '%s\n' 'clk_px 155' 'clk_sys 130' 'clk_core 86' 'clk_rd 95' > "$T/gates"
cat > "$T/readme.md" <<EOT
# $TAG: place and route the real mode A design

**What it runs.** The real top \`mode_a_top\` with \`SAD_DSP\`:
\`$(cat "$N/synth.rev" 2>/dev/null)\`.
Same core as cp20 (CAVLC skid stage, SAD adders in DSP48E1 SIMD). New since cp20, all on the capture
side: a third video-reset copy for \`fe_pack\`, a registered deskew reset, registered colour-converter
load strobes, registered rescan / clr pulses, and the \`s2_ipred\` edge words in flip-flops
(-168 LUT-RAM positions). Wider capture region x 110-183, y 0-103; \`--freq 90.91\` (FCLK0);
fork binary 4af8fe5 for this host's CPU, \`-o carry-trim=on\`, HeAP patience 15, beta 0.5.

| job | group | what |
|---|---|---|
| P0, E0 | first, alone | placement with the wider region; route with the box-budget router |
| P1, E1 | bulk | as P0/E0 plus \`-o lut-density=0.65\` |
| A0 | bulk | routes P0 with the default router |

Runs **alongside cp20's E0** (keep that one routing): cp21 is capped at 3 jobs, so at most 4 run together.
When cp21's **E0** ends (\`run.log\`: "E0 end"), run \`./collect.sh\` and bring back \`results-$TAG.tgz\`;
\`./collect.sh\` after P0 ends gives the post-placement timing early.

Clock targets: clk_core 71.67, clk_px 148.5, tclk_g 148.5, clk_sys 125, FCLK0 (clk_rd / aclk) 90.91 MHz.

\`\`\`bash
sha256sum -c $TAG.tgz.sha256
tar xzf $TAG.tgz && cd $TAG
./run.sh                 # screen session cp-$TAG; or NO_SCREEN=1 ./run.sh
tail -f run.log
./collect.sh             # after P0, when E0 ends, and when run.log says "all jobs done"
\`\`\`

**Time and memory.** cp20's placement took 57 min, ~1.4 GB; a router ~2 GB. Bring back
\`results-$TAG.tgz\` into \`build/handoff/\` on the VM.
EOT
PLACER_ARGS="" ROUTE_ARGS="-o carry-trim=on --timing-allow-fail" FREQ=90.91 FLOW=reload STALL_MIN=300 PARALLEL=$PAR GROUP_PARALLEL="$GP" \
	VARIANTS_FILE="$T/variants" GATES="$T/gates" README_EXTRA="$T/readme.md" \
	$H/make_package.sh $TAG $N/top.json $N/top.xdc "$BIN"
P=build/handoff/$TAG
echo 1 > $P/SKIP_PLACE   # no job P: every placement is a variant
(cd $P && sha256sum inputs/* chipdb/* bin/nextpnr-himbaechel tools/*.py tools/db/zynq7/xc7z020/tilegrid.json > SHA256SUMS)
tar czf build/handoff/$TAG.tgz -C build/handoff $TAG
(cd build/handoff && sha256sum $TAG.tgz > $TAG.tgz.sha256); ls -la build/handoff/$TAG.tgz
