#!/usr/bin/env bash
# Package cp24: cp23's netlist (bb30642, SAD_DSP + PACC_DSP) placed and routed with the fork branch
# lut-density-on-fast (density limit in HeAP's legaliser and refinement + parallel-nextpnr's router2 speed-ups),
# routers with --router2-stale-skip pop. Derived from make_cp22.sh.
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
	dsp)  N=${NETLIST:-build/areafix/cp23_dsp};  TAG=${TAG:-cp24} ;;
	*) echo "cp24 has only VARIANT=dsp" >&2; exit 1 ;;
esac
# cp22 must be the all-DSP build: refuse a netlist without both defines.
for d in SAD_DSP PACC_DSP; do
	grep -q -- "-D$d" "$N/synth.rev" || { echo "make_cp24: $N/synth.rev lacks -D$d (CORE_DEFS='-DSAD_DSP -DPACC_DSP')" >&2; exit 1; }
done
T=$(mktemp -d); trap 'rm -rf "${T:?}"' EXIT
PL='--placer-heap-beta 0.5 -o heap-patience=15'
RG='-o region=b.:110,0,183,103 -o region=fe.:110,0,183,103'
RG119='-o region=b.:119,0,183,103 -o region=fe.:119,0,183,103'   # P0 only: between cp19's x 128 and cp20-cp21's x 110
E='--router2-cong-mult 0.5 --router2-bb-budget'
H0='# name<TAB>clock MHz (-)<TAB>stop rule<TAB>router args (-)<TAB>placer args (-)<TAB>expected iteration-1 overuse (-)<TAB>placement<TAB>group'
if [[ $VARIANT == dsp ]]; then
	SP='--router2-stale-skip pop --threads 3'
	printf '%s\n' "$H0" \
		"P0"$'\t-\tplace\t-\t'"$PL $RG119 -o lut-density=0.72"$'\t-\t-\t0' \
		"E0"$'\t-\trule\t'"$E $SP"$'\t-\t-\tP0\t0' \
		"A0"$'\t-\trule\t'"$SP"$'\t-\t-\tP0\t1' > "$T/variants"
	GP="0 1"; PAR=1
else
	printf '%s\n' "$H0" \
		"P0"$'\t-\tplace\t-\t'"$PL $RG"$'\t-\t-\t0' \
		"E0"$'\t-\trule\t'"$E"$'\t-\t-\tP0\t0' > "$T/variants"
	GP="0 1"; PAR=1
fi
printf '%s\n' 'clk_px 155' 'clk_sys 130' 'clk_core 86' 'clk_rd 95' > "$T/gates"
cat > "$T/readme.md" <<EOT
# $TAG: place and route the real mode A design with the density legaliser and the faster router

**What it runs.** cp23's netlist (\`$(cat "$N/synth.rev" 2>/dev/null)\`), placed and routed with the
fork branch \`lut-density-on-fast\`: \`-o lut-density\` now limits HeAP's legaliser and refinement too
(single LUT cells; cp23's placer only steered its spreader), merged with parallel-nextpnr's router2
speed-ups. Routers run with \`--router2-stale-skip pop --threads 3\`.

| job | group | what |
|---|---|---|
| P0, E0 | first, alone | capture region from x 119, \`-o lut-density=0.72\`; box-budget router (as cp23 E0) |
| A0 | after E0 | the default router on P0's placement |

**Run it with a long router watchdog** (cp23's E0 was stopped by the default 180 min one):

\`\`\`bash
sha256sum -c $TAG.tgz.sha256
tar xzf $TAG.tgz && cd $TAG
STALL_ROUTE_MIN=1440 ./run.sh      # or NO_SCREEN=1 STALL_ROUTE_MIN=1440 ./run.sh
tail -f run.log
./collect.sh                       # after P0, during routing, and at the end
\`\`\`

**Keep for a later checkpoint migration** (parallel-nextpnr's \`bench/checkpoint/launch.py <router-PID>
<new-binary> --kill-old\` moves the running router onto a newer binary without a restart):
- this package's \`bin/nextpnr-himbaechel\` unchanged for the whole run (it has debug info; gdb reads the
  live router through it);
- ~3 GB free disk for the core file;
- tracing rights: with \`kernel.yama.ptrace_scope\` ≥ 1, run launch.py with sudo at migration time;
- the router's PID: \`pgrep -af 'nextpnr-himbaechel.*out/E0'\`.

Clock targets: clk_core 71.67, clk_px 148.5, tclk_g 148.5, clk_sys 125, FCLK0 (aclk) 90.91 MHz
(83.33 MHz is acceptable: the pump sets FCLK0 at boot). Bring back \`results-$TAG.tgz\` into
\`build/handoff/\` on the VM.
EOT
CHIPDB=${CHIPDB:-build/chipdb/chipdb-xc7z020clg400-1-dspcal.bin} \
	PLACER_ARGS="" ROUTE_ARGS="-o carry-trim=on --timing-allow-fail" FREQ=90.91 FLOW=reload STALL_MIN=300 PARALLEL=$PAR GROUP_PARALLEL="$GP" \
	VARIANTS_FILE="$T/variants" GATES="$T/gates" README_EXTRA="$T/readme.md" \
	$H/make_package.sh $TAG $N/top.json $N/top.xdc "$BIN"
P=build/handoff/$TAG
echo 1 > $P/SKIP_PLACE   # no job P: every placement is a variant
(cd $P && sha256sum inputs/* chipdb/* bin/nextpnr-himbaechel tools/*.py tools/db/zynq7/xc7z020/tilegrid.json > SHA256SUMS)
tar czf build/handoff/$TAG.tgz -C build/handoff $TAG
(cd build/handoff && sha256sum $TAG.tgz > $TAG.tgz.sha256); ls -la build/handoff/$TAG.tgz
