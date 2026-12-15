#!/usr/bin/env bash
# Package cp26: master d7996ee (fe_afifo `full` fix for cp25's only failing clk_px path), SAD_DSP + PACC_DSP,
# the same nextpnr (cp25-nextpnr 286bb6a6) and DSP-SDF chipdb as cp25, plus the core floorplans of
# rtl/h264/eval/floorplan (07-results "cp26 core floorplan"): plan A (4 stage regions) and plan B (one
# region per large block), both on top of cp25's capture region and -o lut-density=0.72.
#   PA (plan A placement)          group 0, alone (the most likely attempt: coarse, least over-constrained)
#   EA (router on PA, 4 threads)   group 1
#   PB, P0 (plan B; no core plan)  group 1, then EB / E0 on them (2 threads each)
# Derived from make_cp25.sh; its header follows.
# Package cp25: master with the s2_quant stages (32d7332), SAD_DSP + PACC_DSP; nextpnr from fork branch
# cp25-nextpnr (density legaliser + parallel-nextpnr 0ebe08db router2 defaults + per-configuration DSP48E1
# timing from X-Ray's SDF); chipdb with the DSP SDF fragments. Derived from make_cp24.sh.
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
BIN=${1:-build/nextpnr-cp25/obj/nextpnr-himbaechel}   # rtl/h264/eval/handoff/build_host_nextpnr.sh
VARIANT=${VARIANT:?VARIANT=dsp or VARIANT=base}
case $VARIANT in
	dsp)  N=${NETLIST:-build/areafix/cp26_dsp};  TAG=${TAG:-cp26} ;;
	*) echo "cp26 has only VARIANT=dsp" >&2; exit 1 ;;
esac
# cp22 must be the all-DSP build: refuse a netlist without both defines.
for d in SAD_DSP PACC_DSP; do
	grep -q -- "-D$d" "$N/synth.rev" || { echo "make_cp26: $N/synth.rev lacks -D$d (CORE_DEFS='-DSAD_DSP -DPACC_DSP')" >&2; exit 1; }
done
T=$(mktemp -d); trap 'rm -rf "${T:?}"' EXIT
PL='--placer-heap-beta 0.5 -o heap-patience=15'
RG='-o region=b.:110,0,183,103 -o region=fe.:110,0,183,103'
RG119='-o region=b.:119,0,183,103 -o region=fe.:119,0,183,103'   # P0 only: between cp19's x 128 and cp20-cp21's x 110
E='--router2-cong-mult 0.5 --router2-bb-budget'
H0='# name<TAB>clock MHz (-)<TAB>stop rule<TAB>router args (-)<TAB>placer args (-)<TAB>expected iteration-1 overuse (-)<TAB>placement<TAB>group'
FA='-o region=enc.core.u_win.:58,0,97,129 -o region=enc.core.u_psad.:58,0,97,129 -o region=enc.core.u_p.:58,0,97,129 -o region=enc.core.ly_:58,0,97,129 -o region=enc.core.psad_:58,0,97,129 -o region=enc.core.u_s1.:0,105,57,156 -o region=enc.core.u_ip.:58,0,122,156 -o region=enc.core.u_x.:58,0,122,156 -o region=enc.core.u_wr.:58,0,122,156 -o region=enc.core.u_cb.:58,0,122,156 -o region=enc.core.u_mbw.:119,104,186,156 -o region=enc.core.u_cavlc.:119,104,186,156 -o region=enc.core.u_pk.:119,104,186,156 -o region=enc.core.u_sh.:119,104,186,156 -o region=enc.core.u_feed.:119,104,186,156 -o region=enc.core.u_arb.:119,104,186,156'
FB='-o region=enc.core.u_s1.:0,105,57,156 -o region=enc.core.u_win.:58,0,97,124 -o region=enc.core.u_psad.:58,0,97,124 -o region=enc.core.u_p.u_me.:58,0,97,124 -o region=enc.core.u_p.u_mc.:58,0,97,124 -o region=enc.core.ly_:58,0,97,124 -o region=enc.core.psad_:58,0,97,124 -o region=enc.core.u_p.:58,95,97,140 -o region=enc.core.u_x.u_q.:68,0,118,60 -o region=enc.core.u_x.u_fwd.:68,0,118,60 -o region=enc.core.u_x.u_ldc.:68,0,118,60 -o region=enc.core.u_x.:81,30,118,104 -o region=enc.core.u_ip.:58,105,118,156 -o region=enc.core.u_mbw.:119,104,150,156 -o region=enc.core.u_pk.:119,104,150,156 -o region=enc.core.u_arb.:119,104,150,156 -o region=enc.core.u_cavlc.:143,104,186,156 -o region=enc.core.u_feed.:143,104,186,156 -o region=enc.core.u_sh.:143,104,186,156'
SP='--router2-stale-skip pop --router2-partition-box pins --router2-partition-levels 2 --router2-spec-batch 8'
printf '%s\n' "$H0" \
	"PA"$'\t-\tplace\t-\t'"$PL $RG119 -o lut-density=0.72 $FA"$'\t-\t-\t0' \
	"EA"$'\t-\trule\t'"$E $SP --threads 4"$'\t-\t-\tPA\t1' \
	"PB"$'\t-\tplace\t-\t'"$PL $RG119 -o lut-density=0.72 $FB"$'\t-\t-\t1' \
	"P0"$'\t-\tplace\t-\t'"$PL $RG119 -o lut-density=0.72"$'\t-\t-\t1' \
	"EB"$'\t-\trule\t'"$E $SP --threads 2"$'\t-\t-\tPB\t1' \
	"E0"$'\t-\trule\t'"$E $SP --threads 2"$'\t-\t-\tP0\t1' > "$T/variants"
GP="0 1"; PAR=4
printf '%s\n' 'clk_px 155' 'clk_sys 130' 'clk_core 86' 'clk_rd 95' > "$T/gates"
cat > "$T/readme.md" <<EOT
# $TAG: place and route the real mode A design with a core floorplan

**What it runs.** \`$(cat "$N/synth.rev" 2>/dev/null)\`: master d7996ee (fe_afifo fix for cp25's only
failing clk_px path). nextpnr and chipdb as cp25 (\`$("$BIN" --version 2>/dev/null | grep -o 'Version [^)]*')\`,
DSP48E1 timing from X-Ray's SDF; the log says "DSP48E1 timing: X-Ray SDF, 168 fragments"). New: soft
regions for the H.264 core (cp25's routing overuse was core through-traffic between blocks spread
over the whole chip).

| job | group | what |
|---|---|---|
| PA | first, alone | cp25's P0 + core floorplan A (4 stage regions) |
| EA | then | box-budget router + router2 flags on PA, 4 threads |
| PB, P0 | then, with EA | floorplan B (one region per block); no core floorplan (control for the afifo fix) |
| EB, E0 | after PB / P0 | the same router on them, 2 threads each |

\`\`\`bash
sha256sum -c $TAG.tgz.sha256
tar xzf $TAG.tgz && cd $TAG
STALL_ROUTE_MIN=1440 ./run.sh      # screen session cp-$TAG; or NO_SCREEN=1 ...
tail -f run.log
./collect.sh                       # after PA, during routing, and at the end
\`\`\`

Up to 4 jobs at once after PA (peak RSS: placement ~1.3 GB, router ~2.3 GB). The binary keeps its debug
info; keep \`bin/\` unchanged during the run. Clock targets: clk_core 71.67, clk_px 148.5, tclk_g 148.5,
clk_sys 125, FCLK0 90.91 MHz (83.33 acceptable). Bring back \`results-$TAG.tgz\` into \`build/handoff/\` on the VM.
EOT
CHIPDB=${CHIPDB:-build/chipdb/chipdb-xc7z020clg400-1-dspsdf.bin} \
	PLACER_ARGS="" ROUTE_ARGS="-o carry-trim=on --timing-allow-fail" FREQ=90.91 FLOW=reload STALL_MIN=300 PARALLEL=$PAR GROUP_PARALLEL="$GP" \
	VARIANTS_FILE="$T/variants" GATES="$T/gates" README_EXTRA="$T/readme.md" \
	$H/make_package.sh $TAG $N/top.json $N/top.xdc "$BIN"
P=build/handoff/$TAG
echo 1 > $P/SKIP_PLACE   # no job P: every placement is a variant
(cd $P && sha256sum inputs/* chipdb/* bin/nextpnr-himbaechel tools/*.py tools/db/zynq7/xc7z020/tilegrid.json > SHA256SUMS)
tar czf build/handoff/$TAG.tgz -C build/handoff $TAG
(cd build/handoff && sha256sum $TAG.tgz > $TAG.tgz.sha256); ls -la build/handoff/$TAG.tgz
