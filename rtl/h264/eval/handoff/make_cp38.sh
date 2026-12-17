#!/usr/bin/env bash
# cp38, SECOND BUILD (user, 2026-12-17 ~01:15): "generate a new cp38.tgz with C25, C25t, and the new ready-signal-
# retimed netlist with R25's recipe all running in parallel, then the P77 -> E77". The first build (C25, C25t,
# P77/E77 only; sha256 ba8de4f4...) is kept as build/handoff/cp38a(.tgz). inputs/top.json is now the retimed netlist
# build/areafix/cp38r_dsp (docs/phases/data/cp38-ready-retime.md); cp36's netlist ships as inputs/cp36.json for P77
# (run.sh: a placement variant's 7th column names a second netlist). C25/C25t route cp36's Pof (shipped).
#   group 0, at once: C25, C25t, PR -> ER (retimed netlist, Pof's settings: D93j, lut-density 0.72, models off, seed 1,
#                     placed at the 76.92 target; routed with R25's 0.25 + box budget, rule slow)
#   group 1, when C25 or C25t has ended: P77 -> E77 (cp36's netlist, as in the first build)
# The first build's header follows.
# Package cp38 (user, 2026-12-17: "a quick cp38 for better margins on the core clock"; "set the core clock target at
# one divider higher than 71.43 MHz ... tell the tools we want it faster"). cp37's results (07-results "cp37"):
#   R25 (growth 0.25 on cp36 Pof) ROUTED at iteration 95: clk_core 73.17 (target 71.43, +2.4 %), clk_px 154.23,
#     clk_sys 125.99 (target 125), aclk 99.00, b.tx1 245.70; R35 diverged (min 173 at 60, 3,438 at 115);
#     E68 (lut-density 0.68) stalled at 41-47 overused wires to the 150-iteration cap.
#   R25's clk_core path: s2_ipred out_blk -> s2_xform in_ready (looks at in_blk) -> ... -> u_mc's lm BRAM address,
#     11 LUTs, 13.67 ns, 11.25 ns of it routing (hops between u_ip Y105+ and u_x/u_win Y46-92).
# cp38: the same netlist, binary and chipdb; clock.xdc gains `create_clock -period 13.000` on the msys PLL's core
# output b.mcore.ccore_u: clk_core is TIMED at 76.92 MHz (VCO 1000 / 13), the netlist PLL stays / 14 (71.43 MHz).
# Only clk_core moves (tested on the VM: clk_sys 125, clk_px 148.5, c200 200 unchanged). bitstream.sh judges Fmax
# against 71.43 as before. Second build: sysclk also timed at 7.500 ns (clk_sys 133.33 MHz; the board runs 125).
#   C25:  R25 again (0.25 + box budget on cp36 Pof, rule slow) at the 76.92 target
#   C25t: as C25 + --tmg-ripup (timing-driven rip-up)
#   P77 -> E77: Pof's placement settings (D93j, lut-density 0.72, models off, seed 1) placed at the 76.92 target,
#               routed as C25
set -euo pipefail
cd "$(dirname "$0")/../../../.."
H=rtl/h264/eval/handoff
BIN=${1:-build/nextpnr-cp35/obj/nextpnr-himbaechel}
N=${NETLIST:-build/areafix/cp38r_dsp}; N36=build/areafix/cp36_dsp; TAG=${TAG:-cp38}
# NO_RETIME=1 (user, 01:40: "just build the new cp38.tgz now"; the retimed netlist was not ready): cp36's netlist as
# inputs/top.json, no PR/ER; C25, C25t and P77 -> E77 at once. The retimed netlist then goes in a package of its own.
RETIME=1; [[ ${NO_RETIME:-0} == 1 ]] && { RETIME=0; N=$N36; }
PLAN=${PLAN:-D93j}   # the agent names D93k if the retimed netlist needed one
(( RETIME == 0 )) || grep -q "DIAG=2" "$N/synth.rev" && grep -q -- "-DSAD_DSP -DPACC_DSP" "$N/synth.rev" || { echo "make_cp38: $N/synth.rev lacks DIAG=2 or the CORE_DEFS" >&2; exit 1; }
(( RETIME == 0 )) || ! grep -q dirty "$N/synth.rev" || { echo "make_cp38: $N was synthesised from a dirty tree" >&2; exit 1; }
POF=${POF:-build/results-cp36/out/Pof/placed.json}
[[ -f $POF ]] || { echo "make_cp38: $POF missing (tar xzf build/handoff/results-cp36.tgz -C build/results-cp36)" >&2; exit 1; }
[[ $(sha256sum < "$N36/top.json") == $(sha256sum < build/handoff/cp36/inputs/top.json) ]] || { echo "make_cp38: $N36/top.json is not cp36's netlist" >&2; exit 1; }
[[ $(sha256sum < "$BIN") == $(sha256sum < build/handoff/cp36/bin/nextpnr-himbaechel) ]] || { echo "make_cp38: $BIN is not cp36's binary" >&2; exit 1; }
T=$(mktemp -d); trap 'rm -rf "${T:?}"' EXIT
PL='--placer-heap-beta 0.5 -o heap-patience=15'
H0='# name<TAB>clock MHz (-)<TAB>stop rule<TAB>router args (-)<TAB>placer args (-)<TAB>expected iteration-1 overuse (-)<TAB>placement<TAB>group'
SP='--router2-stale-skip pop --router2-partition-box pins --router2-partition-levels 2 --router2-spec-batch 8 --threads 2'
RD=$(python3 -I rtl/h264/eval/floorplan/plan.py --args-all D93j)
RDN=$(python3 -I rtl/h264/eval/floorplan/plan.py --args-all "$PLAN")
printf '%s\n' "$H0" \
	"C25"$'\t-\tslow\t'"--router2-cong-mult 0.25 --router2-bb-budget $SP -o clock-tree=off"$'\t-\t-\tPof\t0' \
	"C25t"$'\t-\tslow\t'"--router2-cong-mult 0.25 --router2-bb-budget --tmg-ripup $SP -o clock-tree=off"$'\t-\t-\tPof\t0' \
	"PR"$'\t-\tplace\t-\t'"$PL $RDN -o lut-density=0.72 -o clock-tree=off -o bram-place=off"$'\t-\t-\t0' \
	"ER"$'\t-\tslow\t'"--router2-cong-mult 0.25 --router2-bb-budget $SP -o clock-tree=off"$'\t-\t-\tPR\t0' \
	"P77"$'\t-\tplace\t-\t'"$PL $RD -o lut-density=0.72 -o clock-tree=off -o bram-place=off"$'\t-\tcp36\t1' \
	"E77"$'\t-\tslow\t'"--router2-cong-mult 0.25 --router2-bb-budget $SP -o clock-tree=off"$'\t-\t-\tP77\t1' > "$T/variants"
if (( RETIME == 0 )); then   # drop PR/ER; P77 places inputs/top.json (= cp36's) in group 0 with the rest
	grep -vP '^(PR|ER)\t' "$T/variants" | sed -E 's/\tcp36\t1$/\t-\t0/; s/\tP77\t1$/\tP77\t0/' > "$T/v2"; mv "$T/v2" "$T/variants"
fi
# clk_core timed one PLL divider faster than it runs (1000 / 13 instead of / 14)
# clk_sys (the board's 125 MHz sysclk) timed at 133.33 MHz (user, 01:30: "aim clk_sys 133"); the msys PLL's derived
# c200 follows (213 MHz, IDELAYCTRL reference: no logic); clk_core keeps its own 13.000 ns below
{ sed -E 's/-period 8\.00 (\[get_ports \{ sysclk \}\])/-period 7.500 \1/' "$N/top.xdc"; printf '\n# cp38: clk_core over-constrained to the next PLL divider (VCO 1000 / 13 = 76.92 MHz; the netlist PLL stays / 14 = 71.43)\ncreate_clock -period 13.000 [get_nets { b.mcore.ccore_u }]\n'; } > "$T/clock.xdc"
grep -q -- '-period 7.500 \[get_ports { sysclk }\]' "$T/clock.xdc" || { echo "make_cp38: sysclk period not rewritten" >&2; exit 1; }
GP=""; PAR=3
printf '%s\n' 'clk_px 155' 'clk_sys 130' 'clk_core 86' 'clk_rd 95' > "$T/gates"
cat > "$T/readme.md" <<EOT
# $TAG: the core clock asked for one PLL step faster, and the retimed netlist

**What it runs.** cp36's toolchain; netlists \`$(cat "$N/synth.rev" 2>/dev/null)\` (inputs/top.json, retimed) and
cp36's (inputs/cp36.json). cp37's R25 routed
(clk_core 73.17 MHz against 71.43). cp38 tells the tools to aim clk_core at **76.92 MHz** (the next PLL divider,
1000 / 13): \`inputs/clock.xdc\` has a \`create_clock -period 13.000\` on the core clock. The chip still runs it at
71.43; likewise clk_sys is timed at **133.33 MHz** (sysclk at 7.5 ns) and runs at 125. The reports show how far
above the real clocks the route gets (\`FAIL at 76.92\` with an Fmax above 71.43 is fine).

| job | what |
|---|---|
| C25 | cp37 R25 again (growth 0.25 + box budget on cp36's Pof, shipped), core timed at 76.92 |
| C25t | as C25, plus timing-driven rip-up (\`--tmg-ripup\`) |
| PR → ER | **the retimed netlist** (the s2_ipred → s2_xform ready path registered): placed with Pof's settings, routed as C25 |
| P77 → E77 | cp36's netlist (\`inputs/cp36.json\`), placed for 76.92, routed as C25; starts when C25 or C25t has ended |

C25, C25t and PR start at once (2 threads each; ER follows PR after ~40 min of placement). Stop rule \`slow\` (16 rising
iterations, < 500 by iteration 80, cap 250). cp37 R25 took 56 min; expect 1-2.5 hours.

Let all routes end if you can (the point is the best clk_core), then \`./collect.sh\` and bring back
\`results-$TAG.tgz\`.

\`\`\`bash
sha256sum -c $TAG.tgz.sha256
tar xzf $TAG.tgz && cd $TAG
STALL_ROUTE_MIN=1440 ./run.sh      # screen session cp-$TAG; or NO_SCREEN=1 ...
tail -f run.log
./collect.sh                       # during routing, and at the end
\`\`\`

Peak RSS: placement ~1.6 GB, router ~2.2 GB each (three jobs: ~6.5 GB). Keep \`bin/\` unchanged during the run.
Clock targets: clk_core 71.43 (timed at 76.92), clk_px 148.5, b.tx1 148.5, clk_sys 125 (timed at 133.33), FCLK0 90.91 MHz.
Bring back \`results-$TAG.tgz\` into \`build/handoff/\` on the VM.
EOT
if (( RETIME == 0 )); then   # the README without the retimed netlist
	python3 -I - "$T/readme.md" <<'PY'
import re, sys
p = sys.argv[1]; s = open(p).read()
s = s.replace(', and the retimed netlist', '')
s = re.sub(r"netlists (`[^`]*`) \(inputs/top\.json, retimed\) and\ncp36's \(inputs/cp36\.json\)\.",
           r"netlist \1 (cp36's, unchanged; the retimed netlist follows in a package of its own).", s)
s = re.sub(r"^\| PR → ER .*\n", "", s, flags=re.M)
s = s.replace("cp36's netlist (`inputs/cp36.json`), placed for 76.92, routed as C25; starts when C25 or C25t has ended",
              "a new placement with Pof's settings, placed for 76.92, then routed as C25")
s = s.replace("C25, C25t and PR start at once (2 threads each; ER follows PR after ~40 min of placement)",
              "All three start at once (2 threads each; E77 follows P77 after ~40 min of placement)")
open(p, 'w').write(s)
bad = [w for w in ('PR →', 'retimed)', 'inputs/cp36') if w in s]
sys.exit(f"make_cp38: README still names the retimed job: {bad}" if bad else 0)
PY
fi
CHIPDB=${CHIPDB:-build/chipdb/chipdb-xc7z020clg400-1-dspsdf-bufr.bin} \
	PLACED="Pof=$POF" PLACED_NOTE="cp36 Pof (plan D93j, lut-density 0.72, clock-tree/bram-place off, seed 1) from results-cp36.tgz" \
	PLACER_ARGS="" ROUTE_ARGS="-o carry-trim=on --timing-allow-fail" FREQ=90.91 FLOW=reload STALL_MIN=300 PARALLEL=$PAR GROUP_PARALLEL="$GP" \
	VARIANTS_FILE="$T/variants" GATES="$T/gates" README_EXTRA="$T/readme.md" \
	$H/make_package.sh $TAG $N/top.json "$T/clock.xdc" "$BIN"
P=build/handoff/$TAG
(( RETIME == 0 )) || cp "$N36/top.json" $P/inputs/cp36.json   # P77's netlist
echo 1 > $P/SKIP_PLACE   # no job P: every placement is a variant or shipped
(cd $P && sha256sum inputs/* chipdb/* out/Pof/placed.json bin/nextpnr-himbaechel tools/*.py tools/db/zynq7/xc7z020/tilegrid.json > SHA256SUMS)
tar czf build/handoff/$TAG.tgz -C build/handoff $TAG
(cd build/handoff && sha256sum $TAG.tgz > $TAG.tgz.sha256); ls -la build/handoff/$TAG.tgz
