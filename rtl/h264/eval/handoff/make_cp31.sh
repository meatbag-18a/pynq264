#!/usr/bin/env bash
# Package cp31: cp30's netlist (build/areafix/cp30_dsp: v0.1 + the input range override), fork 4ed0f189 (cp29's
# host binary). cp30 did not route: E6 (plan D93, fresh placement P6) bottomed at 1,450 overused wires (it. 27,
# hot spot the u_win/P-cluster region, x 48-111 y 40-80); EC (plan C, PC) at 271 (it. 36, the known P-cluster /
# u_x overlap). cp29's P5 (same plan, nearly the same netlist) routed to 0, so the placement, not the plan, is
# the difference: P6 and P5 ran with the same seed on netlists that differ in a few cells, so this is placement noise.
#   P7 (D93, -r: a fresh random seed, logged) -> E7 (cp29 E5's router, 4 threads)            group 0, alone
#   then group 1, 4 at a time:
#   PH (D93, --placer-heap-seed inputs/P5.seed, full HeAP solve) -> EH;  P8 (D93, -r, lut-density 0.68) -> E8;
#   P9 (D93, -r) -> E9;  SC (router growth 0.35 + box budget on cp30's PC placement, shipped; it reached 271)
# inputs/P5.seed (seed_from_placement.py): cp29 P5's tile position for every cell whose name survived
# re-synthesis (35,348 of 76,847), the rest at the median of their seeded neighbours (41,467; 32 unseeded).
# Legalising that seed as it is (--placer-heap-legalise-only) was tried on the VM and is useless: wirelength
# 2.71 M after refinement (P6 1.57 M), clk_core 45.66 MHz after placement. PH lets HeAP solve from it instead.
# Routes use 2 threads in group 1.
# Derived from make_cp30.sh (cp30: this netlist; P6/E6, then PC/EC), itself derived from make_cp29.sh, whose header follows.
# Package cp29: mode A at 3244b68 with the HDMI drop-out fixes (547ddd4/0314962: 99 ms sink-HPD qualification,
# qualified-lock resets, separate TX reset; all on) without the diagnostic counters (3244b68, DIAG = 0), SAD_DSP + PACC_DSP; nextpnr from
# fork region-legalise-fallback 87b44d4c (as cp28's rebuild). cp28 was never run.
#   P5 (plan D93) group 0, alone; E5 (EB's router on P5, 4 threads) group 0, alone after P5;
#   then PC (plan C = B + ps.cap + enc.seq: cp26 PB's placement no longer fits the netlist) and S1-S4 on PC.
# Second build (2026-12-15 ~21:15): P5 ran on the host and hung in placer1's refinement (random_bel_for_cell
# looped forever for a soft-region LUT outside its region beside a BRAM column). Fork branch sa-region-window
# (6241cf2d: the search window widens instead; 4ed0f189: -o place-from=FILE). P5's placement was read from the
# user's core dump and refined on the VM with -o place-from (29 iterations, 3 min): it ships as out/P5/placed.json
# (post-placement clk_core 85.11, clk_px 201.37, clk_sys 163.37, aclk 100.63). So no placement job:
#   E5 (router on P5, 4 threads) group 0, alone;  then S1-S4 on P5 (group 1).
# Derived from make_cp28.sh; its header follows.
# Package cp28: more router settings on cp26's PB placement (plan B, shipped). cp27's results (minimum overused
# wires): R1 congestion growth 2.0 + box budget 2,762 (it. 8); R2 1.0 + box budget 1,935 (16); R3 0.5 without the
# box budget 2,935 (15); cp26 EB 0.5 + box budget 691 (27). Lower growth and the box budget both help, so:
#   S1 0.25 + box budget;  S2 0.35 + box budget;  S3 0.5 + box budget (EB repeated: run-to-run spread);
#   S4 0.5 + box budget with a tighter loosest box (--router2-bb-budget-max 40, default 60)
# Rebuilt (user, 12-15): new nextpnr from fork branch region-legalise-fallback (87b44d4c: the strict legaliser
# clears a control-set group for a stuck flip-flop instead of failing; cp26 PA / cp27 P4), and plan D93 first:
#   P5 (plan D93 placement)  group 0, alone;  E5 (EB's router on P5, 4 threads) group 0, alone after P5;
#   then S1-S4 together (group 1).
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
BIN=${1:-build/nextpnr-cp29/obj/nextpnr-himbaechel}   # rtl/h264/eval/handoff/build_host_nextpnr.sh
VARIANT=${VARIANT:?VARIANT=dsp or VARIANT=base}
case $VARIANT in
	dsp)  N=${NETLIST:-build/areafix/cp30_dsp};  TAG=${TAG:-cp31} ;;
	*) echo "cp31 has only VARIANT=dsp" >&2; exit 1 ;;
esac
# cp22 must be the all-DSP build: refuse a netlist without both defines.
for d in SAD_DSP PACC_DSP; do
	grep -q -- "-D$d" "$N/synth.rev" || { echo "make_cp31: $N/synth.rev lacks -D$d (CORE_DEFS='-DSAD_DSP -DPACC_DSP')" >&2; exit 1; }
done
T=$(mktemp -d); trap 'rm -rf "${T:?}"' EXIT
PL='--placer-heap-beta 0.5 -o heap-patience=15'
RG='-o region=b.:110,0,183,103 -o region=fe.:110,0,183,103'
RG119='-o region=b.:119,0,183,103 -o region=fe.:119,0,183,103'   # P0 only: between cp19's x 128 and cp20-cp21's x 110
E='--router2-cong-mult 0.5 --router2-bb-budget'
H0='# name<TAB>clock MHz (-)<TAB>stop rule<TAB>router args (-)<TAB>placer args (-)<TAB>expected iteration-1 overuse (-)<TAB>placement<TAB>group'
FD='-o region=enc.core.u_s1.:0,105,57,156 -o region=enc.core.u_win.:58,0,97,124 -o region=enc.core.u_psad.:58,0,97,124 -o region=enc.core.u_p.u_me.:58,0,97,124 -o region=enc.core.u_p.u_mc.:58,0,97,124 -o region=enc.core.ly_:58,0,97,124 -o region=enc.core.psad_:58,0,97,124 -o region=enc.core.u_p.:58,95,97,140 -o region=enc.core.u_x.u_q.:68,0,118,60 -o region=enc.core.u_x.u_fwd.:68,0,118,60 -o region=enc.core.u_x.u_ldc.:68,0,118,60 -o region=enc.core.u_x.:93,10,118,104 -o region=enc.core.u_ip.:58,105,118,156 -o region=enc.core.u_mbw.:119,104,150,156 -o region=enc.core.u_pk.:119,104,150,156 -o region=enc.core.u_arb.:119,104,150,156 -o region=enc.core.u_cavlc.:143,104,186,156 -o region=enc.core.u_feed.:143,104,186,156 -o region=enc.core.u_sh.:143,104,186,156 -o region=ps.cap.:119,0,183,103 -o region=enc.seq.:58,0,97,124'
FC='-o region=enc.core.u_s1.:0,105,57,156 -o region=enc.core.u_win.:58,0,97,124 -o region=enc.core.u_psad.:58,0,97,124 -o region=enc.core.u_p.u_me.:58,0,97,124 -o region=enc.core.u_p.u_mc.:58,0,97,124 -o region=enc.core.ly_:58,0,97,124 -o region=enc.core.psad_:58,0,97,124 -o region=enc.core.u_p.:58,95,97,140 -o region=enc.core.u_x.u_q.:68,0,118,60 -o region=enc.core.u_x.u_fwd.:68,0,118,60 -o region=enc.core.u_x.u_ldc.:68,0,118,60 -o region=enc.core.u_x.:81,30,118,104 -o region=enc.core.u_ip.:58,105,118,156 -o region=enc.core.u_mbw.:119,104,150,156 -o region=enc.core.u_pk.:119,104,150,156 -o region=enc.core.u_arb.:119,104,150,156 -o region=enc.core.u_cavlc.:143,104,186,156 -o region=enc.core.u_feed.:143,104,186,156 -o region=enc.core.u_sh.:143,104,186,156 -o region=ps.cap.:119,0,183,103 -o region=enc.seq.:58,0,97,124'
SP='--router2-stale-skip pop --router2-partition-box pins --router2-partition-levels 2 --router2-spec-batch 8 --threads 2'
SP4='--router2-stale-skip pop --router2-partition-box pins --router2-partition-levels 2 --router2-spec-batch 8 --threads 4'
printf '%s\n' "$H0" \
	"P7"$'\t-\tplace\t-\t'"$PL $RG119 -o lut-density=0.72 $FD -r"$'\t-\t-\t0' \
	"E7"$'\t-\trule\t'"--router2-cong-mult 0.5 --router2-bb-budget $SP4"$'\t-\t-\tP7\t0' \
	"PH"$'\t-\tplace\t-\t'"$PL $RG119 -o lut-density=0.72 $FD --placer-heap-seed inputs/P5.seed"$'\t-\t-\t1' \
	"EH"$'\t-\trule\t'"--router2-cong-mult 0.5 --router2-bb-budget $SP"$'\t-\t-\tPH\t1' \
	"P8"$'\t-\tplace\t-\t'"$PL $RG119 -o lut-density=0.68 $FD -r"$'\t-\t-\t1' \
	"E8"$'\t-\trule\t'"--router2-cong-mult 0.5 --router2-bb-budget $SP"$'\t-\t-\tP8\t1' \
	"P9"$'\t-\tplace\t-\t'"$PL $RG119 -o lut-density=0.72 $FD -r"$'\t-\t-\t1' \
	"E9"$'\t-\trule\t'"--router2-cong-mult 0.5 --router2-bb-budget $SP"$'\t-\t-\tP9\t1' \
	"SC"$'\t-\trule\t'"--router2-cong-mult 0.35 --router2-bb-budget $SP"$'\t-\t-\tPC\t1' > "$T/variants"
GP="0 1"; PAR=4
printf '%s\n' 'clk_px 155' 'clk_sys 130' 'clk_core 86' 'clk_rd 95' > "$T/gates"
cat > "$T/readme.md" <<EOT
# $TAG: mode A with the input range override (cp30's netlist, second attempt)

**What it runs.** \`$(cat "$N/synth.rev" 2>/dev/null)\` plus rtl/fe at 756b754 (as cp30). nextpnr fork
\`4ed0f189\` (as cp29/cp30). cp30 placed but did not route (E6 1,450, EC 271 overused wires at best).
\`inputs/P5.seed\` starts the placer from cp29 P5's routed placement (the v0.1 bitstream's).

| job | when | what |
|---|---|---|
| P7 | first, alone | plan D93 placement (cp29 P5's floorplan), a fresh random seed (\`-r\`, logged) |
| E7 | after P7, alone | cp29 E5's router: congestion growth 0.5 + box budget, 4 threads |
| PH, EH | after E7 | plan D93 started from cp29 P5's placement (\`inputs/P5.seed\`); the same router, 2 threads |
| P8, E8 | after E7 | plan D93, lut-density 0.68, random seed |
| P9, E9 | after E7 | plan D93, random seed |
| SC | after E7 | router with growth 0.35 + box budget on cp30's PC placement (shipped) |

If any route reaches 0 overused wires, \`./collect.sh\` and bring it back (the others may be stopped then; E7 first).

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
CHIPDB=${CHIPDB:-build/chipdb/chipdb-xc7z020clg400-1-dspsdf.bin} \
	PLACER_ARGS="" ROUTE_ARGS="-o carry-trim=on --timing-allow-fail" FREQ=90.91 FLOW=reload STALL_MIN=300 PARALLEL=$PAR GROUP_PARALLEL="$GP" \
	VARIANTS_FILE="$T/variants" GATES="$T/gates" README_EXTRA="$T/readme.md" \
	PLACED="PC=build/results-cp30/out/PC/placed.json" PLACED_NOTE="cp30 PC (plan C), routed to 271 overused wires by cp30 EC" \
	$H/make_package.sh $TAG $N/top.json $N/top.xdc "$BIN"
P=build/handoff/$TAG
echo 1 > $P/SKIP_PLACE   # no job P: every placement is a variant
# seed: rtl/h264/eval/handoff/seed_from_placement.py build/handoff/cp29/out/P5/placed.json build/results-cp30/out/P6/placed.json build/cp31_seed/P5.seed
cp "${SEED:-build/cp31_seed/P5.seed}" $P/inputs/P5.seed
(cd $P && sha256sum inputs/* chipdb/* out/PC/placed.json bin/nextpnr-himbaechel tools/*.py tools/db/zynq7/xc7z020/tilegrid.json > SHA256SUMS)
tar czf build/handoff/$TAG.tgz -C build/handoff $TAG
(cd build/handoff && sha256sum $TAG.tgz > $TAG.tgz.sha256); ls -la build/handoff/$TAG.tgz
