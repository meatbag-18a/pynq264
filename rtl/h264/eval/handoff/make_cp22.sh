#!/usr/bin/env bash
# Package cp22: SAD_DSP + PACC_DSP netlist; three placements with different per-tile LUT density targets
# (0.72 first and alone, 0.80, none). Derived from make_cp21.sh / make_cp20.sh.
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
	dsp)  N=${NETLIST:-build/areafix/cp22_dsp};  TAG=${TAG:-cp22} ;;
	*) echo "cp22 has only VARIANT=dsp" >&2; exit 1 ;;
esac
# cp22 must be the all-DSP build: refuse a netlist without both defines.
for d in SAD_DSP PACC_DSP; do
	grep -q -- "-D$d" "$N/synth.rev" || { echo "make_cp22: $N/synth.rev lacks -D$d (CORE_DEFS='-DSAD_DSP -DPACC_DSP')" >&2; exit 1; }
done
T=$(mktemp -d); trap 'rm -rf "${T:?}"' EXIT
PL='--placer-heap-beta 0.5 -o heap-patience=15'
RG='-o region=b.:110,0,183,103 -o region=fe.:110,0,183,103'
RG119='-o region=b.:119,0,183,103 -o region=fe.:119,0,183,103'   # P0 only: between cp19's x 128 and cp20-cp21's x 110
E='--router2-cong-mult 0.5 --router2-bb-budget'
H0='# name<TAB>clock MHz (-)<TAB>stop rule<TAB>router args (-)<TAB>placer args (-)<TAB>expected iteration-1 overuse (-)<TAB>placement<TAB>group'
if [[ $VARIANT == dsp ]]; then
	printf '%s\n' "$H0" \
		"P0"$'\t-\tplace\t-\t'"$PL $RG119 -o lut-density=0.72"$'\t-\t-\t0' \
		"E0"$'\t-\trule\t'"$E"$'\t-\t-\tP0\t0' \
		"P1"$'\t-\tplace\t-\t'"$PL $RG -o lut-density=0.80"$'\t-\t-\t1' \
		"P2"$'\t-\tplace\t-\t'"$PL $RG"$'\t-\t-\t1' \
		$'A0\t-\trule\t-\t-\t-\tP0\t1' \
		"E1"$'\t-\trule\t'"$E"$'\t-\t-\tP1\t1' \
		"E2"$'\t-\trule\t'"$E"$'\t-\t-\tP2\t1' > "$T/variants"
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

**What it runs.** The real top \`mode_a_top\`:
\`$(cat "$N/synth.rev" 2>/dev/null)\`.
New since cp21: \`fe_pack\` registered busy/entry flags, the audio parser's ACR start decision registered,
a registered deskew register, \`cap_audio\` avail / flush kept as registers (FCLK0), and the intra
\`pacc\` accumulators in DSP48E1 (\`PACC_DSP\`). Capture region x 119-183 (P0) or 110-183 (P1, P2), y 0-103; \`--freq 90.91\`;
fork binary 4af8fe5 for this host's CPU, \`-o carry-trim=on\`, HeAP patience 15, beta 0.5.

**The question this package answers:** does a per-tile LUT density target (\`-o lut-density=F\`: the
spreader fills each CLB tile to F of its LUT positions) relieve the 90-100 % bins and the router
congestion of cp19/cp20, and what does it cost in timing?

| job | group | what |
|---|---|---|
| P0, E0 | first, alone | capture region from **x 119** (between cp19's 128 and cp20/cp21's 110) plus \`-o lut-density=0.72\` (the design uses 66.6 % of the positions: close to an even spread); box-budget router |
| P1, E1 | bulk | region from x 110, \`-o lut-density=0.80\` |
| P2, E2 | bulk | region from x 110, no density target (as cp20/cp21) |
| A0 | bulk | routes P0 with the default router |

At most 3 jobs at once. When **E0** ends (\`run.log\`: "E0 end"), run \`./collect.sh\` and bring back
\`results-$TAG.tgz\`; \`./collect.sh\` after each placement gives post-placement timing early.

Clock targets: clk_core 71.67, clk_px 148.5, tclk_g 148.5, clk_sys 125, FCLK0 (clk_rd / aclk) 90.91 MHz.

\`\`\`bash
sha256sum -c $TAG.tgz.sha256
tar xzf $TAG.tgz && cd $TAG
./run.sh                 # screen session cp-$TAG; or NO_SCREEN=1 ./run.sh
tail -f run.log
./collect.sh             # after each placement, when E0 ends, and when run.log says "all jobs done"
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
