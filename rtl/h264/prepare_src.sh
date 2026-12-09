#!/usr/bin/env bash
# Copy the vendored hardh264 sources to OUTDIR (default build/h264/src) and
# apply rtl/h264/patches/*.patch. Simulation and synthesis both use the
# patched copy; the vendor/hardh264 submodule checkout is left untouched.
set -euo pipefail
cd "$(dirname "$0")/../.."
out=${1:-build/h264/src}
rm -rf "$out"
mkdir -p "$out"
cp vendor/hardh264/src/*.vhd "$out/"
for p in rtl/h264/patches/*.patch; do
	patch -s -p2 --binary -d "$out" < "$p"
	echo "applied $(basename "$p")"
done
