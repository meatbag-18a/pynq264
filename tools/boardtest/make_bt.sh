#!/usr/bin/env bash
# Package the mode A board test for the host: build/handoff/<tag>.tgz (default bt29).
#   tools/boardtest/make_bt.sh [tag] [bitstream] [pump.bin]
set -euo pipefail
cd "$(dirname "$0")/../.."
TAG=${1:-bt35}; BIT=${2:-build/bit/results-cp29-E5/mode_a_top.bit}; PUMP=${3:-build/pump/pump.bin}
P=build/handoff/$TAG
[[ -f build/jtag/ps7_init.tcl ]] || python3 tools/ps7_init_tcl.py >/dev/null
rm -rf "${P:?}"; mkdir -p "$P"/{bit,pump,jtag,bin,lib,tools}
cp "$BIT" "$P/bit/mode_a_top.bit"; cp "$PUMP" "$P/pump/pump.bin"
cp jtag/pynq-z1.cfg tools/boardtest/modea.tcl "$P/jtag/"
for f in jtag/regs.tcl jtag/spl.tcl build/jtag/ps7_init.tcl; do   # quiet: OpenOCD prints a script's last result
	{ cat "$f"; printf '\nset _quiet {}\n'; } > "$P/jtag/$(basename "$f")"; done
# openFPGALoader (Debian 13's, pynq/debs.txt) with the libraries a host may lack
cp "$(command -v openFPGALoader)" "$P/bin/"
for l in libftdi1.so.2 libgpiod.so.3 libhidapi-libusb.so.0 libusb-1.0.so.0; do cp -L "/usr/lib/x86_64-linux-gnu/$l" "$P/lib/"; done
cp mirrorctl/target/release/mirrorctl "$P/bin/"
cp sw/pump/test/check_ts.py tools/boardtest/pattern.py tools/boardtest/avsync.py "$P/tools/"
python3 tools/boardtest/pattern.py gen "$P/tools/pattern.png"
[[ -f build/avsync/sync60.mkv ]] || { mkdir -p build/avsync; nice python3 tools/boardtest/avsync.py gen build/avsync/sync60.mkv --seconds 60; }
cp build/avsync/sync60.mkv "$P/tools/sync.mkv"
cp tools/boardtest/run.sh tools/boardtest/exit.sh tools/boardtest/collect.sh "$P/"
mkdir -p "$P/jtag_sw" && cp sw/jtag/hdmi_status.py sw/jtag/audcap.py sw/jtag/pynq_z1.cfg "$P/jtag_sw/"   # HDMI status / drop-out counters (--diag) over JTAG
sed "s/bt35/$TAG/g" tools/boardtest/README.md > "$P/README.md"   # the README's examples name the package
echo "$TAG" > "$P/TAG"
{ echo "bitstream $(sha256sum "$BIT" | cut -c1-64) $BIT"; echo "pump $(sha256sum "$PUMP" | cut -c1-64) $PUMP";
  echo "repo $(git rev-parse --short HEAD)"; } > "$P/MANIFEST"
(cd "$P" && sha256sum bit/* pump/* jtag/* jtag_sw/* bin/* lib/* tools/* run.sh exit.sh collect.sh > SHA256SUMS)
tar czf "build/handoff/$TAG.tgz" -C build/handoff "$TAG"
(cd build/handoff && sha256sum "$TAG.tgz" > "$TAG.tgz.sha256"); ls -l "build/handoff/$TAG.tgz"; cat "build/handoff/$TAG.tgz.sha256"
