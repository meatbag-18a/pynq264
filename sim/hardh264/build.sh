#!/usr/bin/env bash
# Build the hardh264 simulation models (run from anywhere, after
# `source pynq/env.sh`):
#   build/h264/src/         patched VHDL (rtl/h264/prepare_src.sh)
#   build/h264/il/          per-entity RTLIL (rtl/h264/import_hardh264.sh)
#   build/h264/yosys/       flattened netlist of rtl/h264/h264_intra_core.v
#   build/h264/vl/tb        Verilator model + sim/hardh264/verilator/tb.cpp
#   build/h264/ghdl/        GHDL work library with sim/hardh264/h264enc_tb.vhd
#                           (behavioural reference; slow: ~4k CLK2/s)
set -euo pipefail
cd "$(dirname "$0")/../.."
command -v yosys >/dev/null && [[ -n ${PYNQ_TOOLS:-} ]] || { echo "source pynq/env.sh first" >&2; exit 1; }
B=build/h264
rtl/h264/prepare_src.sh "$B/src"
rtl/h264/import_hardh264.sh "$B/il" >/dev/null
mkdir -p "$B/yosys" "$B/vl"
yosys -q -l "$B/yosys/simnet.log" -s rtl/h264/hardh264.ys \
	-p "proc; flatten; opt -full; write_verilog -noattr $B/yosys/h264_intra_core_sim.v"
verilator --cc --exe --build -j "$(nproc)" -O3 --x-assign fast --x-initial fast \
	-Wno-fatal -Wno-lint -Wno-style -Wno-UNOPTFLAT \
	--top-module h264_intra_core -Mdir "$B/vl" -o tb \
	"$B/yosys/h264_intra_core_sim.v" sim/hardh264/verilator/tb.cpp -CFLAGS -O2 >"$B/vl/build.log" 2>&1 \
	|| { tail -20 "$B/vl/build.log"; exit 1; }
echo "built $B/vl/tb"
rm -rf "$B/ghdl" && mkdir -p "$B/ghdl"
G=(--std=08 -frelaxed -fsynopsys --workdir="$B/ghdl")
for f in misc h264components h264intra4x4 h264intra8x8cc h264coretransform h264invtransform \
         h264dctransform h264quantise h264dequantise h264recon h264buffer h264cavlc h264header h264tobytes; do
	ghdl -a "${G[@]}" "$B/src/$f.vhd" 2>/dev/null
done
ghdl -a "${G[@]}" sim/hardh264/h264enc_tb.vhd 2>/dev/null
echo "built $B/ghdl (run: ghdl --elab-run ${G[*]} h264enc_tb -gIMGWIDTH=... )"
