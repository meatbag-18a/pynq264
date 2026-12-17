#!/usr/bin/env bash
# Build a self-contained P&R hand-off package (closure plan steps 1 and 2,
# docs/phases/06b-results.md) for running on a faster host.
#   rtl/h264/eval/handoff/make_package.sh <tag> <top.json> <clock.xdc> <nextpnr binary> [lib dir]
# Env: PLACER_ARGS (default "--placer-heap-beta 0.5");
#      VARIANTS_FILE (default rtl/h264/eval/handoff/ROUTE_VARIANTS.template): the
#      router variants, all routed from one placement;
#      ROUTE_ARGS: extra nextpnr args for every variant (with FLOW=full they apply to
#      pack and place too, e.g. "-o carry-trim=on").
#      FREQ: --freq in MHz, for a design whose XDC has several create_clocks
#      (the clocks the XDC does not constrain, e.g. FCLK0, are timed at it);
#      clock-override variants are then not supported.
#      EXPECT: a string the placement log or place_metrics.txt must contain to
#      confirm the placement reproduced, e.g. the place-metrics header
#      "worst setup slack -3.472 ns; estimated Fmax 69.15 MHz". (nextpnr's
#      "Checksum" lines also cover option-dependent attributes, so they only
#      match runs with identical options.)
#      PLACED: an existing placed.json (written by --write after placement, for this
#      netlist, with these ROUTE_ARGS). It is shipped as out/P/placed.json and the
#      package defaults to FLOW=reload with SKIP_PLACE=1: every variant routes it with
#      --no-pack --no-place and nothing is placed. Needs a binary that builds the delay
#      matrix on a reloaded design (fork 68242b5 or later, vendor/nextpnr.md).
#      PLACED may also be several "NAME=path" words: each is shipped as out/NAME/placed.json,
#      and a variant picks one with its 7th column (default P).
#      PLACED_NOTE: one line for the MANIFEST saying where the placement came from.
#      FLOW: full|reload, this package's default flow (run.sh's own default is reload;
#      a package whose variants carry their own placer args or clocks wants full).
#      README_EXTRA: a markdown file put at the top of the package's README.md.
#      GATES: a file of "<clock name part> <MHz>" lines: the post-placement Fmax wanted per
#      clock, printed with PASS/FAIL for every placement-only variant (stop rule "place").
#      STALL_MIN: this package's default for run.sh's STALL_MIN (minutes without log output
#      while packing/placing before a job is killed; run.sh's own default is 25).
#      PARALLEL: this package's cap on concurrent jobs (placements and routers together).
#      GROUP_PARALLEL: lines "<group> <cap>": while jobs of the lowest unfinished group remain,
#      its cap applies instead of PARALLEL (e.g. "0 1": a first attempt that runs alone).
#      Variants file: stop rule stopN stops after iteration N; an optional 6th column
#      gives the expected overused wires after iteration 1 (run.log prints PASS/DIFFERS);
#      an optional 7th column names the shipped placement the variant routes (default P); for a
#      placement-only variant (stop rule "place") it may name a second netlist, inputs/<name>.json;
#      an optional 8th column is the job's group (default 1): no job starts while a job of a
#      lower group is still queued.
# Writes build/handoff/<tag>/ and build/handoff/<tag>.tgz (+ .sha256).
# Needs `source pynq/env.sh` (PRJXRAY_DB_DIR) and build/chipdb/.
set -euo pipefail
cd "$(dirname "$0")/../../../.."
TAG=$1 JSON=$2 XDC=$3 BIN=$4 LIB=${5:-build/handoff/run4/bin/lib}
H=rtl/h264/eval/handoff P=build/handoff/$TAG
rm -rf "${P:?}"; mkdir -p "$P"/{bin/lib,inputs,chipdb,tools/db/zynq7/xc7z020}
cp "$BIN" "$P/bin/nextpnr-himbaechel"; cp -a "$LIB"/. "$P/bin/lib/"
cp "$JSON" "$P/inputs/top.json"; cp "$XDC" "$P/inputs/clock.xdc"
cp "${CHIPDB:-build/chipdb/chipdb-xc7z020clg400-1.bin}" "$P/chipdb/chipdb-xc7z020clg400-1.bin"   # CHIPDB: e.g. the DSP-timed -dspcal.bin
cp rtl/h264/eval/congestion/{heatmap.py,lut_density.py,pnr_index.py} rtl/h264/eval/lut_sites.py "$P/tools/"
cp "$PRJXRAY_DB_DIR/zynq7/xc7z020/tilegrid.json" "$P/tools/db/zynq7/xc7z020/"
cp $H/run.sh $H/collect.sh "$P/"
if [[ -n ${README_EXTRA:-} ]]; then { cat "$README_EXTRA"; echo; echo "---"; echo; cat $H/README.md; } > "$P/README.md"
else cp $H/README.md "$P/"; fi
if [[ -n ${PLACED:-} ]]; then
	if [[ $PLACED == *=* ]]; then
		for w in $PLACED; do mkdir -p "$P/out/${w%%=*}"; cp "${w#*=}" "$P/out/${w%%=*}/placed.json"; done
	else mkdir -p "$P/out/P"; cp "$PLACED" "$P/out/P/placed.json"; fi
	echo reload > "$P/FLOW"; echo 1 > "$P/SKIP_PLACE"
elif [[ -n ${FLOW:-} ]]; then echo "$FLOW" > "$P/FLOW"
fi
echo "$TAG" > "$P/TAG"
echo "${PLACER_ARGS---placer-heap-beta 0.5}" > "$P/PLACER_ARGS"
cp "${VARIANTS_FILE:-$H/ROUTE_VARIANTS.template}" "$P/ROUTE_VARIANTS"
[[ -n ${EXPECT:-} ]] && echo "$EXPECT" > "$P/EXPECT"
[[ -n ${FREQ:-} ]] && echo "$FREQ" > "$P/FREQ"
[[ -n ${GATES:-} ]] && cp "$GATES" "$P/GATES"
[[ -n ${STALL_MIN:-} ]] && echo "$STALL_MIN" > "$P/STALL_MIN"
[[ -n ${PARALLEL:-} ]] && echo "$PARALLEL" > "$P/PARALLEL"   # cap on concurrent jobs
[[ -n ${GROUP_PARALLEL:-} ]] && printf '%s\n' "$GROUP_PARALLEL" > "$P/GROUP_PARALLEL"   # per-group caps, "<group> <cap>" per line
[[ -n ${ROUTE_ARGS:-} ]] && echo "$ROUTE_ARGS" > "$P/ROUTE_ARGS"   # extra args on every variant (e.g. -o carry-trim=on)   # --freq for designs with several XDC clocks
{ echo "tag $TAG, made $(date -Is) from $(git rev-parse --short HEAD)"; echo "netlist $JSON"; echo "binary $BIN"
  echo "placer: $(cat "$P/PLACER_ARGS")"; echo "every variant: $(cat "$P/ROUTE_ARGS" 2>/dev/null)"; [[ -f $P/FREQ ]] && echo "--freq $(cat "$P/FREQ")"; [[ -f $P/STALL_MIN ]] && echo "STALL_MIN default $(cat "$P/STALL_MIN") min"; [[ -f $P/GATES ]] && { echo "post-placement gates (MHz):"; cat "$P/GATES"; }; [[ -n ${PLACED:-} ]] && echo "placement shipped (FLOW=reload, SKIP_PLACE=1): $PLACED${PLACED_NOTE:+ ($PLACED_NOTE)}"
  echo "router variants:"; grep -v '^#' "$P/ROUTE_VARIANTS"; } > "$P/MANIFEST"
(cd "$P" && sha256sum inputs/* chipdb/* bin/nextpnr-himbaechel tools/*.py tools/db/zynq7/xc7z020/tilegrid.json $(ls out/*/placed.json 2>/dev/null) > SHA256SUMS)
tar czf "build/handoff/$TAG.tgz" -C build/handoff "$TAG"
(cd build/handoff && sha256sum "$TAG.tgz" > "$TAG.tgz.sha256")
ls -la "build/handoff/$TAG.tgz"; cat "build/handoff/$TAG.tgz.sha256"
