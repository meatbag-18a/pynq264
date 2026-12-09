#!/usr/bin/env bash
# Import the vendored hardh264 VHDL entities (unmodified) into RTLIL, one
# yosys process per entity / generic set, so rtl/h264/hardh264.ys can read
# them next to the Verilog glue.
#
# Why separate processes: with ghdl-yosys-plugin c21051d6 + GHDL 6.1.0,
# "-g" generic overrides persist across ghdl commands in one yosys session,
# so a second entity elaborated after "-gTOGETHER=1" fails with
# 'no generic "together" for -g'.
#
# Usage (from the repository root, after `source pynq/env.sh`):
#   rtl/h264/import_hardh264.sh [OUTDIR]      default OUTDIR: build/h264/il
set -euo pipefail
cd "$(dirname "$0")/../.."
out=${1:-build/h264/il}
mkdir -p "$out"
V=${HARDH264_SRC:-build/h264/src}   # patched copy from rtl/h264/prepare_src.sh
G=(--std=08 -frelaxed -fsynopsys)
FILES=("$V/misc.vhd" "$V/h264components.vhd" "$V/h264intra4x4.vhd" "$V/h264intra8x8cc.vhd"
       "$V/h264coretransform.vhd" "$V/h264invtransform.vhd" "$V/h264dctransform.vhd"
       "$V/h264quantise.vhd" "$V/h264dequantise.vhd" "$V/h264recon.vhd" "$V/h264buffer.vhd"
       "$V/h264cavlc.vhd" "$V/h264header.vhd" "$V/h264tobytes.vhd")

# name  entity  [generic...]
imp() {
	local name=$1 ent=$2; shift 2
	local gen=("$@")
	yosys -m ghdl -q -l "$out/$name.log" -p \
		"ghdl ${G[*]} ${gen[*]} ${FILES[*]} -e $ent; rename $ent $name; write_rtlil $out/$name.il" \
		>/dev/null
	echo "imported $name"
}

pids=()
for e in h264intra4x4 h264intra8x8cc h264coretransform h264invtransform h264dctransform \
         h264quantise h264recon h264buffer h264cavlc h264header h264tobytes; do
	imp "$e" "$e" & pids+=($!)
done
imp h264dctransform_together h264dctransform -gTOGETHER=1 & pids+=($!)
imp h264dequantise_la2 h264dequantise -gLASTADVANCE=2 & pids+=($!)
fail=0
for p in "${pids[@]}"; do wait "$p" || fail=1; done
if [[ $fail != 0 ]]; then
	echo "import failed: see $out/*.log" >&2
	exit 1
fi
ls "$out"/*.il | wc -l | xargs -I{} echo "{} RTLIL modules in $out"
