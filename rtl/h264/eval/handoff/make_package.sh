#!/usr/bin/env bash
# Build a self-contained P&R hand-off package (closure plan steps 1 and 2,
# docs/phases/06b-results.md) for running on a faster host.
#   rtl/h264/eval/handoff/make_package.sh <tag> <top.json> <clock.xdc> <nextpnr binary> [lib dir]
# Env: PLACER_ARGS (default "--placer-heap-beta 0.5"),
#      ROUTER_B_ARGS (default "--router2-cong-mult 0.5 --router2-bb-expand-max 3").
# Writes build/handoff/<tag>/ and build/handoff/<tag>.tgz (+ .sha256).
# Needs `source pynq/env.sh` (PRJXRAY_DB_DIR) and build/chipdb/.
set -euo pipefail
cd "$(dirname "$0")/../../../.."
TAG=$1 JSON=$2 XDC=$3 BIN=$4 LIB=${5:-build/handoff/run4/bin/lib}
H=rtl/h264/eval/handoff P=build/handoff/$TAG
rm -rf "${P:?}"; mkdir -p "$P"/{bin/lib,inputs,chipdb,tools/db/zynq7/xc7z020}
cp "$BIN" "$P/bin/nextpnr-himbaechel"; cp -a "$LIB"/. "$P/bin/lib/"
cp "$JSON" "$P/inputs/top.json"; cp "$XDC" "$P/inputs/clock.xdc"
cp build/chipdb/chipdb-xc7z020clg400-1.bin "$P/chipdb/"
cp rtl/h264/eval/congestion/{heatmap.py,lut_density.py,pnr_index.py} rtl/h264/eval/lut_sites.py "$P/tools/"
cp "$PRJXRAY_DB_DIR/zynq7/xc7z020/tilegrid.json" "$P/tools/db/zynq7/xc7z020/"
cp $H/run.sh $H/collect.sh $H/README.md "$P/"
echo "$TAG" > "$P/TAG"
echo "${PLACER_ARGS---placer-heap-beta 0.5}" > "$P/PLACER_ARGS"
echo "${ROUTER_B_ARGS---router2-cong-mult 0.5 --router2-bb-expand-max 3}" > "$P/ROUTER_B_ARGS"
{ echo "tag $TAG, made $(date -Is) from $(git rev-parse --short HEAD)"; echo "netlist $JSON"; echo "binary $BIN"
  echo "placer: $(cat "$P/PLACER_ARGS")"; echo "router B: $(cat "$P/ROUTER_B_ARGS")"; } > "$P/MANIFEST"
(cd "$P" && sha256sum inputs/* chipdb/* bin/nextpnr-himbaechel tools/*.py tools/db/zynq7/xc7z020/tilegrid.json > SHA256SUMS)
tar czf "build/handoff/$TAG.tgz" -C build/handoff "$TAG"
(cd build/handoff && sha256sum "$TAG.tgz" > "$TAG.tgz.sha256")
ls -la "build/handoff/$TAG.tgz"; cat "build/handoff/$TAG.tgz.sha256"
