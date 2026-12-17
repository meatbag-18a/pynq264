#!/usr/bin/env bash
# Package cp36 (user, 2026-12-16 ~21:40: "all the fixins'"): cp35 + the CAVLC speed-up, option A (branch
# cavlc-k4-trim, final RTL b01fdb5: K = 4 levels per token, 4-code run walker, trims T1/T2, 13-bit level path,
# merged header words; S3 +1,189 LUT block alone; 54-case regression NAL bytes + recon identical; cycles -3.3 %,
# dense I frames up to -23 %). Netlist build/areafix/cp36_dsp (rtl/h264 b01fdb5, DIAG = 2). Plan D93j (S3 re-split
# already sized for option A: u_cavlc group ~68 %). Same toolchain and the same two flows as cp35:
#   Pon -> Eon: -o clock-tree=on -o bram-place=on;   Pof -> Eof: -o clock-tree=off -o bram-place=off
# Derived from make_cp35.sh, whose header follows.
# Package cp35: the TV drop-out package with HDMI OUT on BUFIO/BUFR (user, 2026-12-16). Netlist build/areafix/cp35_dsp
# (master 84f494b, rtl/h264 4ad7a68, DIAG = 2): cp34 + agent tx-D: HDMI OUT clocked from bank 35's MMCM
# (MMCME2_ADV_X1Y2, LOW bandwidth) through a BUFIO (OSERDES CLK, 742.5 MHz) and a BUFR / 5 (CLKDIV + the tx1 logic),
# instead of BUFGs (DS187 -1: BUFG 464 MHz, BUFIO 600, BUFR 315); msys moved to PLLE2_ADV_X1Y2 (VCO 1000 MHz:
# 200.0 MHz IDELAYCTRL ref, **clk_core 71.43 MHz**). Toolchain: fork branch cp35-nextpnr e5359ebc (zynq7 BUFR site +
# OSERDES/ISERDES timing + PS7 timing), host binary build/nextpnr-cp35/obj, chipdb ...-dspsdf-bufr.bin (BUFR bels).
# Plan D93j = D93i (S3 re-split) + the BUFR-side TX logic in clock region X1Y2.
# Rebuilt 2026-12-16 ~21:10 (user): binary 71f9a5cf = cp35-nextpnr + agent C's measured clock tree for the xc7z020
# (Y1->Y2 120 ps; enabling it also turns on bram-place). Two flows side by side, seed 1 both, to compare:
#   Pon -> Eon: -o clock-tree=on -o bram-place=on;   Pof -> Eof: -o clock-tree=off -o bram-place=off
# Package cp34: the TV drop-out package, second try (user, 2026-12-16). cp33 (D93g, full hdmi_diag) did not route:
# two of three placements died on a carry chain (enc.regs.wr_ptr, enc.core.st_bits: unregioned logic), the third left
# 233 capture cells outside its rectangle and routed badly (6,170 overused wires at iteration 11).
# Changes: hdmi_diag LITE (DIAG = 2: 128-bit map, the TV counters + the TX clean-up clock status; 265 FF / 124 LUT vs
# 701 / 371) and plan D93h (the capture rectangle back to y 0-99; u_cavlc/u_feed/u_sh at x 151-186, y 100-156).
# Otherwise as cp33: cp32's core (4ad7a68) + agent B's TX PLL + agent C's OREG stage. Three placements at once.
# Package cp33: the one package for the TV drop-outs (user, 2026-12-16: "combine everything into one package").
# Netlist build/areafix/cp33_dsp: cp32's design (rtl/h264 4ad7a68: colour fix + clk_core fixes; floorplan D93f) +
#   - DIAG = 1: the hdmi_diag drop-out counters on JTAG USER3 (e9b8f17; read with hdmi_status.py --diag);
#   - agent B's TX clock (48ac034): the HDMI OUT clocks from a LOW-bandwidth PLL in bank 35 fed by the input
#     clock, through a 16-entry elastic buffer; RX events no longer stop the clock to the TV (docs/phases/data/tx-B.md).
#   - agent C's OREG stage (d3389ba): one tx1 register stage in front of the OSERDES inputs (31 FF), placed in
#     the CLB column next to the HDMI OUT IOIs by plan D93g = D93f + `b.txp.oreg_`:176,16,176,35.
# Supersedes cp33d (DIAG only) and the first cp33 build (without OREG, netlist build/areafix/cp33_noC_dsp). Three placements at once; any routed job is enough.
#   P1 (seed 1), P2, P3 (random seeds) -> E1, E2, E3 (cp29 E5's router, 2 threads each)
# Derived from make_cp33d.sh, whose header follows.
# Package cp33d: a DIAGNOSTIC mode A image: cp32's design (rtl/h264 4ad7a68, floorplan D93f) with the hdmi_diag
# counters on (mode_a_top DIAG = 1, e9b8f17; +~383 LUT / +~747 FF in the capture rectangle; BSCANE2 USER3). The
# user sees TV drop-outs only with mode A images (never with the original-nextpnr passthrough-only ones); the
# counters (TX/RX resets, lock lows, lane unlocks, HPD edges and widths, blanks) show on the host with
# `hdmi_status.py --diag` while mode A runs. Any routed job will do, so three placements run at once.
#   P1 (seed 1), P2, P3 (random seeds) -> E1, E2, E3 (cp29 E5's router, 2 threads each)
# Derived from make_cp32.sh, whose header follows.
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
BIN=${1:-build/nextpnr-cp35/obj/nextpnr-himbaechel}   # rtl/h264/eval/handoff/build_host_nextpnr.sh
VARIANT=${VARIANT:?VARIANT=dsp or VARIANT=base}
case $VARIANT in
	dsp)  N=${NETLIST:-build/areafix/cp36_dsp};  TAG=${TAG:-cp36} ;;
	*) echo "cp36 has only VARIANT=dsp" >&2; exit 1 ;;
esac
grep -q "DIAG=2" "$N/synth.rev" || { echo "make_cp36: $N/synth.rev lacks DIAG=2 (area.sh DIAG=2)" >&2; exit 1; }
grep -q "MMCME2_ADV_X1Y2" "$N/top.json" || { echo "make_cp36: $N/top.json has no TX MMCM at X1Y2 (TX_BUFIO)" >&2; exit 1; }
grep -q "BUFR_DIVIDE" "$N/top.json" || { echo "make_cp36: $N/top.json has no BUFR (TX_BUFIO)" >&2; exit 1; }
grep -q "PLLE2_ADV_X1Y2" "$N/top.json" || { echo "make_cp36: $N/top.json has no msys PLL at X1Y2" >&2; exit 1; }
grep -q "b.txp.oreg_q0" "$N/top.json" || { echo "make_cp36: $N/top.json has no OREG stage (hdmi_tx_phy OREG)" >&2; exit 1; }
# cp22 must be the all-DSP build: refuse a netlist without both defines.
for d in SAD_DSP PACC_DSP; do
	grep -q -- "-D$d" "$N/synth.rev" || { echo "make_cp36: $N/synth.rev lacks -D$d (CORE_DEFS='-DSAD_DSP -DPACC_DSP')" >&2; exit 1; }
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
RD=$(python3 -I rtl/h264/eval/floorplan/plan.py --args-all D93j)   # capture regions included
printf '%s\n' "$H0" \
	"Pon"$'\t-\tplace\t-\t'"$PL $RD -o lut-density=0.72 -o clock-tree=on -o bram-place=on"$'\t-\t-\t0' \
	"Pof"$'\t-\tplace\t-\t'"$PL $RD -o lut-density=0.72 -o clock-tree=off -o bram-place=off"$'\t-\t-\t0' \
	"Eon"$'\t-\trule\t'"--router2-cong-mult 0.5 --router2-bb-budget $SP -o clock-tree=on"$'\t-\t-\tPon\t0' \
	"Eof"$'\t-\trule\t'"--router2-cong-mult 0.5 --router2-bb-budget $SP -o clock-tree=off"$'\t-\t-\tPof\t0' > "$T/variants"
GP="0 2"; PAR=2
printf '%s\n' 'clk_px 155' 'clk_sys 130' 'clk_core 86' 'clk_rd 95' > "$T/gates"
cat > "$T/readme.md" <<EOT
# $TAG: cp35 + the CAVLC speed-up (option A): HDMI OUT on BUFIO/BUFR, faster I frames

**What it runs.** \`$(cat "$N/synth.rev" 2>/dev/null)\`: cp35's design (HDMI OUT clocked from bank 35's MMCM
through BUFIO + BUFR / 5, clk_core 71.43 MHz on the bank PLL, trimmed drop-out counters, output register stage) plus
the **CAVLC speed-up** (4 levels per token, 4-code run walker, merged header words: large I frames need fewer
cycles per macroblock; the output stream is byte-identical). Toolchain as cp35: nextpnr fork 71f9a5cf (BUFR sites,
SERDES and PS7 timing, measured clock tree), BUFR chipdb. Floorplan D93j.

| job | when | what |
|---|---|---|
| Pon → Eon | at once with Pof | the measured clock-tree model on (\`-o clock-tree=on\`) and block-RAM re-placement on (\`-o bram-place=on\`) |
| Pof → Eof | at once with Pon | both off (as every earlier package) |

Both use seed 1, so the difference is the model. Routes use 2 threads each. Bring back \`results-$TAG.tgz\` when both
routes have ended (or one has routed with all clocks passing, if the other drags).

Any job that routes with all clocks passing is enough: \`./collect.sh\` and bring back \`results-$TAG.tgz\`
(the others may be stopped then).

\`\`\`bash
sha256sum -c $TAG.tgz.sha256
tar xzf $TAG.tgz && cd $TAG
STALL_ROUTE_MIN=1440 ./run.sh      # screen session cp-$TAG; or NO_SCREEN=1 ...
tail -f run.log
./collect.sh                       # during routing, and at the end, and at the end
\`\`\`

Peak RSS: placement ~1.3 GB, router ~2.3 GB. The binary keeps its debug
info; keep \`bin/\` unchanged during the run. Clock targets: clk_core 71.43, clk_px 148.5, b.tx1 148.5,
clk_sys 125, FCLK0 90.91 MHz (83.33 acceptable). Bring back \`results-$TAG.tgz\` into \`build/handoff/\` on the VM.
EOT
CHIPDB=${CHIPDB:-build/chipdb/chipdb-xc7z020clg400-1-dspsdf-bufr.bin} \
	PLACER_ARGS="" ROUTE_ARGS="-o carry-trim=on --timing-allow-fail" FREQ=90.91 FLOW=reload STALL_MIN=300 PARALLEL=$PAR GROUP_PARALLEL="$GP" \
	VARIANTS_FILE="$T/variants" GATES="$T/gates" README_EXTRA="$T/readme.md" \
	$H/make_package.sh $TAG $N/top.json $N/top.xdc "$BIN"
P=build/handoff/$TAG
echo 1 > $P/SKIP_PLACE   # no job P: every placement is a variant
(cd $P && sha256sum inputs/* chipdb/* bin/nextpnr-himbaechel tools/*.py tools/db/zynq7/xc7z020/tilegrid.json > SHA256SUMS)
tar czf build/handoff/$TAG.tgz -C build/handoff $TAG
(cd build/handoff && sha256sum $TAG.tgz > $TAG.tgz.sha256); ls -la build/handoff/$TAG.tgz
