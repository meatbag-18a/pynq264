#!/usr/bin/env bash
# Package cp28: more router settings on cp26's PB placement (plan B, shipped). cp27's results (minimum overused
# wires): R1 congestion growth 2.0 + box budget 2,762 (it. 8); R2 1.0 + box budget 1,935 (16); R3 0.5 without the
# box budget 2,935 (15); cp26 EB 0.5 + box budget 691 (27). Lower growth and the box budget both help, so:
#   S1 0.25 + box budget;  S2 0.35 + box budget;  S3 0.5 + box budget (EB repeated: run-to-run spread);
#   S4 0.5 + box budget with a tighter loosest box (--router2-bb-budget-max 40, default 60)
# cp27's P4 (plan D93) failed in the fork's region legaliser; that fix comes in a later package.
# Derived from make_cp27.sh; its header follows.
# Package cp27 (second build, 2026-12-15 ~13:00; the first cp27, plan C, was never run): cp26's netlist
# (master d7996ee), binary and chipdb. cp26 EB (plan B) routed 82,674 -> 691 overused wires (iteration 27) and
# then rose (840 at 35): the rest sits where B's P-cluster region (x 58-97) and u_x's region (x 81-118)
# overlap (x 72-96, y 64-96; u_mc + u_x.u_inv, short wires and LUT-input pins). Two lines of attack:
#   R1-R3: other router settings on cp26's PB placement (shipped as out/PB/placed.json; start at once)
#   P4/E4: plan D93 = B + ps.cap + enc.seq regions + u_x's region moved to x 93-118 (overlap only on the
#          BRAM column 93-97); E4 with EB's router settings
# Derived from make_cp26.sh; its header follows.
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
	dsp)  N=${NETLIST:-build/areafix/cp26_dsp};  TAG=${TAG:-cp28} ;;
	*) echo "cp28 has only VARIANT=dsp" >&2; exit 1 ;;
esac
# cp22 must be the all-DSP build: refuse a netlist without both defines.
for d in SAD_DSP PACC_DSP; do
	grep -q -- "-D$d" "$N/synth.rev" || { echo "make_cp28: $N/synth.rev lacks -D$d (CORE_DEFS='-DSAD_DSP -DPACC_DSP')" >&2; exit 1; }
done
T=$(mktemp -d); trap 'rm -rf "${T:?}"' EXIT
PL='--placer-heap-beta 0.5 -o heap-patience=15'
RG='-o region=b.:110,0,183,103 -o region=fe.:110,0,183,103'
RG119='-o region=b.:119,0,183,103 -o region=fe.:119,0,183,103'   # P0 only: between cp19's x 128 and cp20-cp21's x 110
E='--router2-cong-mult 0.5 --router2-bb-budget'
H0='# name<TAB>clock MHz (-)<TAB>stop rule<TAB>router args (-)<TAB>placer args (-)<TAB>expected iteration-1 overuse (-)<TAB>placement<TAB>group'
SP='--router2-stale-skip pop --router2-partition-box pins --router2-partition-levels 2 --router2-spec-batch 8 --threads 2'
printf '%s\n' "$H0" \
	"S1"$'\t-\trule\t'"--router2-cong-mult 0.25 --router2-bb-budget $SP"$'\t-\t-\tPB\t1' \
	"S2"$'\t-\trule\t'"--router2-cong-mult 0.35 --router2-bb-budget $SP"$'\t-\t-\tPB\t1' \
	"S3"$'\t-\trule\t'"--router2-cong-mult 0.5 --router2-bb-budget $SP"$'\t-\t-\tPB\t1' \
	"S4"$'\t-\trule\t'"--router2-cong-mult 0.5 --router2-bb-budget --router2-bb-budget-max 40 $SP"$'\t-\t-\tPB\t1' > "$T/variants"
GP=""; PAR=4
printf '%s\n' 'clk_px 155' 'clk_sys 130' 'clk_core 86' 'clk_rd 95' > "$T/gates"
cat > "$T/readme.md" <<EOT
# $TAG: router settings on cp26's plan B placement

**What it runs.** \`$(cat "$N/synth.rev" 2>/dev/null)\`, nextpnr and chipdb as cp25-cp27, cp26's PB placement
(shipped). cp26 EB (congestion growth 0.5 + box budget) reached 691 overused wires; cp27's 2.0 / 1.0 / 0.5
without the box budget did worse (2,762 / 1,935 / 2,935).

| job | router (all with the box budget, 2 threads) |
|---|---|
| S1 | congestion growth 0.25 |
| S2 | 0.35 |
| S3 | 0.5 (EB repeated: run-to-run spread) |
| S4 | 0.5, loosest box 40 tiles (default 60) |

All four at once (8 threads). If one reaches 0 overused wires, \`./collect.sh\` and bring it back.

\`\`\`bash
sha256sum -c $TAG.tgz.sha256
tar xzf $TAG.tgz && cd $TAG
STALL_ROUTE_MIN=1440 ./run.sh      # screen session cp-$TAG; or NO_SCREEN=1 ...
tail -f run.log
./collect.sh                       # during routing, and at the end, and at the end
\`\`\`

Peak RSS: placement ~1.3 GB, router ~2.3 GB. The binary keeps its debug
info; keep \`bin/\` unchanged during the run. Clock targets: clk_core 71.67, clk_px 148.5, tclk_g 148.5,
clk_sys 125, FCLK0 90.91 MHz (83.33 acceptable). Bring back \`results-$TAG.tgz\` into \`build/handoff/\` on the VM.
EOT
PLACED="PB=build/results-cp26/out/PB/placed.json" PLACED_NOTE="cp26 PB (plan B), d7996ee" CHIPDB=${CHIPDB:-build/chipdb/chipdb-xc7z020clg400-1-dspsdf.bin} \
	PLACER_ARGS="" ROUTE_ARGS="-o carry-trim=on --timing-allow-fail" FREQ=90.91 FLOW=reload STALL_MIN=300 PARALLEL=$PAR GROUP_PARALLEL="$GP" \
	VARIANTS_FILE="$T/variants" GATES="$T/gates" README_EXTRA="$T/readme.md" \
	$H/make_package.sh $TAG $N/top.json $N/top.xdc "$BIN"
P=build/handoff/$TAG
echo 1 > $P/SKIP_PLACE   # no job P: every placement is a variant
(cd $P && sha256sum inputs/* chipdb/* out/PB/placed.json bin/nextpnr-himbaechel tools/*.py tools/db/zynq7/xc7z020/tilegrid.json > SHA256SUMS)
tar czf build/handoff/$TAG.tgz -C build/handoff $TAG
(cd build/handoff && sha256sum $TAG.tgz > $TAG.tgz.sha256); ls -la build/handoff/$TAG.tgz
