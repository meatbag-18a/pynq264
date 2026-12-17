#!/usr/bin/env bash
# Package cp39 (user, 2026-12-17 ~01:25: "just assume the bench will pass and get that cp39.tgz built"): the netlist
# with the s2_ipred -> s2_xform ready loop retimed (agent cp38-ready-retime, commit 9b265f7: s2_fwd's in_ready is a
# register computed one clock ahead, exact; the core drops the redundant slot test). Built BEFORE the agent's gates
# (targeted benches, 54-case regression, BUG variants) finished: the user accepted that risk. Netlist
# build/areafix/cp39_dsp (rtl/h264 9b265f7, DIAG = 2; -168 LUT, -47 FF vs cp36_dsp, DSP/BRAM equal); plan D93j
# (check.sh + audit.py: the same findings as cp36_dsp's, which routed). Clocks as cp38: clk_core timed at 76.92
# (create_clock 13.000 on b.mcore.ccore_u; the PLL stays / 14 = 71.43), clk_sys at 133.33 (sysclk 7.5 ns; runs 125).
#   PR  -> ER:  Pof's settings (D93j, lut-density 0.72, clock-tree/bram-place off, seed 1), routed as cp37 R25
#               (0.25 + box budget, rule slow)
#   PRr -> ERr: the same with a random seed (-r, logged): the retimed netlist is not Pof's, so seed 1 is no promise
set -euo pipefail
cd "$(dirname "$0")/../../../.."
H=rtl/h264/eval/handoff
BIN=${1:-build/nextpnr-cp35/obj/nextpnr-himbaechel}
N=${NETLIST:-build/areafix/cp39_dsp}; TAG=${TAG:-cp39}; PLAN=${PLAN:-D93j}
grep -q "rtl/h264 from 9b265f7" "$N/synth.rev" || { echo "make_cp39: $N/synth.rev is not rtl/h264 9b265f7" >&2; exit 1; }
grep -q "DIAG=2" "$N/synth.rev" && grep -q -- "-DSAD_DSP -DPACC_DSP" "$N/synth.rev" || { echo "make_cp39: $N/synth.rev lacks DIAG=2 or the CORE_DEFS" >&2; exit 1; }
! grep -q dirty "$N/synth.rev" || { echo "make_cp39: $N was synthesised from a dirty tree" >&2; exit 1; }
[[ $(sha256sum < "$BIN") == $(sha256sum < build/handoff/cp36/bin/nextpnr-himbaechel) ]] || { echo "make_cp39: $BIN is not cp36's binary" >&2; exit 1; }
T=$(mktemp -d); trap 'rm -rf "${T:?}"' EXIT
PL='--placer-heap-beta 0.5 -o heap-patience=15'
H0='# name<TAB>clock MHz (-)<TAB>stop rule<TAB>router args (-)<TAB>placer args (-)<TAB>expected iteration-1 overuse (-)<TAB>placement<TAB>group'
SP='--router2-stale-skip pop --router2-partition-box pins --router2-partition-levels 2 --router2-spec-batch 8 --threads 2'
RT="--router2-cong-mult 0.25 --router2-bb-budget $SP -o clock-tree=off"
RD=$(python3 -I rtl/h264/eval/floorplan/plan.py --args-all "$PLAN")
PA="$PL $RD -o lut-density=0.72 -o clock-tree=off -o bram-place=off"
printf '%s\n' "$H0" \
	"PR"$'\t-\tplace\t-\t'"$PA"$'\t-\t-\t0' \
	"ER"$'\t-\tslow\t'"$RT"$'\t-\t-\tPR\t0' \
	"PRr"$'\t-\tplace\t-\t'"$PA -r"$'\t-\t-\t0' \
	"ERr"$'\t-\tslow\t'"$RT"$'\t-\t-\tPRr\t0' > "$T/variants"
# clk_sys timed at 133.33 (sysclk 7.5 ns), clk_core at 76.92 (its own constraint wins over the derived 76.2)
{ sed -E 's/-period 8\.00 (\[get_ports \{ sysclk \}\])/-period 7.500 \1/' "$N/top.xdc"
  printf '\n# cp38/cp39: clk_core over-constrained to the next PLL divider (VCO 1000 / 13 = 76.92 MHz; the netlist PLL stays / 14 = 71.43)\ncreate_clock -period 13.000 [get_nets { b.mcore.ccore_u }]\n'; } > "$T/clock.xdc"
grep -q -- '-period 7.500 \[get_ports { sysclk }\]' "$T/clock.xdc" || { echo "make_cp39: sysclk period not rewritten" >&2; exit 1; }
printf '%s\n' 'clk_px 155' 'clk_sys 130' 'clk_core 86' 'clk_rd 95' > "$T/gates"
cat > "$T/readme.md" <<EOT
# $TAG: the retimed netlist (ready loop registered), core and sys clocks asked for more

**What it runs.** \`$(cat "$N/synth.rev")\`: cp36's design with the s2_ipred → s2_xform ready path registered
(cp37 R25's routed clk_core limit; 168 fewer LUTs). Toolchain as cp36-cp38 (fork 71f9a5cf, BUFR chipdb), plan D93j.
As cp38, the tools aim higher than the chip runs: clk_core is timed at **76.92 MHz** (runs 71.43) and clk_sys at
**133.33 MHz** (runs 125); \`FAIL at 76.92\` / \`FAIL at 133.33\` with an Fmax above 71.43 / 125 is fine.

| job | what |
|---|---|
| PR → ER | placed with cp36 Pof's settings (seed 1), routed as cp37 R25 (growth 0.25 + box budget) |
| PRr → ERr | the same with a random seed (logged) |

Both placements start at once (~40 min), each route follows its placement (2 threads each). Stop rule \`slow\` (16
rising iterations, < 500 by iteration 80, cap 250). Expect 1.5-3 hours. Can run alongside cp38 if the host has
the memory (cp39 alone: ~4.5 GB peak).

Let both routes end if you can, then \`./collect.sh\` and bring back \`results-$TAG.tgz\`.

\`\`\`bash
sha256sum -c $TAG.tgz.sha256
tar xzf $TAG.tgz && cd $TAG
STALL_ROUTE_MIN=1440 ./run.sh      # screen session cp-$TAG; or NO_SCREEN=1 ...
tail -f run.log
./collect.sh                       # during routing, and at the end
\`\`\`

Peak RSS: placement ~1.6 GB, router ~2.2 GB each. Keep \`bin/\` unchanged during the run. Clock targets: clk_core
71.43 (timed at 76.92), clk_px 148.5, b.tx1 148.5, clk_sys 125 (timed at 133.33), FCLK0 90.91 MHz. Bring back
\`results-$TAG.tgz\` into \`build/handoff/\` on the VM.
EOT
CHIPDB=${CHIPDB:-build/chipdb/chipdb-xc7z020clg400-1-dspsdf-bufr.bin} \
	PLACER_ARGS="" ROUTE_ARGS="-o carry-trim=on --timing-allow-fail" FREQ=90.91 FLOW=reload STALL_MIN=300 PARALLEL=2 \
	VARIANTS_FILE="$T/variants" GATES="$T/gates" README_EXTRA="$T/readme.md" \
	$H/make_package.sh $TAG $N/top.json "$T/clock.xdc" "$BIN"
P=build/handoff/$TAG
echo 1 > $P/SKIP_PLACE   # no job P: every placement is a variant
(cd $P && sha256sum inputs/* chipdb/* bin/nextpnr-himbaechel tools/*.py tools/db/zynq7/xc7z020/tilegrid.json > SHA256SUMS)
tar czf build/handoff/$TAG.tgz -C build/handoff $TAG
(cd build/handoff && sha256sum $TAG.tgz > $TAG.tgz.sha256); ls -la build/handoff/$TAG.tgz
