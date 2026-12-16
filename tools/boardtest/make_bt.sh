#!/usr/bin/env bash
# Package the mode A board test for the host: build/handoff/<tag>.tgz (default bt29).
#   tools/boardtest/make_bt.sh [tag] [bitstream] [pump.bin]
set -euo pipefail
cd "$(dirname "$0")/../.."
TAG=${1:-bt29}; BIT=${2:-build/bit/results-cp29-E5/mode_a_top.bit}; PUMP=${3:-build/pump/pump.bin}
P=build/handoff/$TAG
[[ -f build/jtag/ps7_init.tcl ]] || python3 tools/ps7_init_tcl.py >/dev/null
rm -rf "${P:?}"; mkdir -p "$P"/{bit,pump,jtag,bin,tools}
cp "$BIT" "$P/bit/mode_a_top.bit"; cp "$PUMP" "$P/pump/pump.bin"
cp jtag/pynq-z1.cfg jtag/regs.tcl jtag/spl.tcl build/jtag/ps7_init.tcl tools/boardtest/modea.tcl "$P/jtag/"
cp mirrorctl/target/release/mirrorctl "$P/bin/"
cp sw/pump/test/check_ts.py "$P/tools/"
cp tools/boardtest/run.sh tools/boardtest/collect.sh tools/boardtest/README.md "$P/"
echo "$TAG" > "$P/TAG"
{ echo "bitstream $(sha256sum "$BIT" | cut -c1-64) $BIT"; echo "pump $(sha256sum "$PUMP" | cut -c1-64) $PUMP";
  echo "repo $(git rev-parse --short HEAD)"; } > "$P/MANIFEST"
(cd "$P" && sha256sum bit/* pump/* jtag/* bin/* tools/* run.sh collect.sh > SHA256SUMS)
tar czf "build/handoff/$TAG.tgz" -C build/handoff "$TAG"
(cd build/handoff && sha256sum "$TAG.tgz" > "$TAG.tgz.sha256"); ls -l "build/handoff/$TAG.tgz"; cat "build/handoff/$TAG.tgz.sha256"
