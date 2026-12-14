#!/usr/bin/env bash
# Build the Verilator model of the new core (rtl/h264/h264_core.v, intra + P)
# with sim/h264/verilator/tb_core.cpp, straight from the RTL (no yosys
# netlist, unlike sim/hardh264/build.sh), with the SIM checkers compiled in.
# Run from anywhere, after `source pynq/env.sh`:
#   sim/h264/verilator/build_core.sh            -> build/h264/vl_core/tb_core (the defaults: ODD_MV=1 ME_RING=2 ME_COARSE=1)
#   OUT=build/h264/vl_core_x sim/h264/verilator/build_core.sh
#   VFLAGS=-DSAD_DSP EXTRA_SRC=<DSP48E1 model> OUT=... sim/h264/verilator/build_core.sh   (s1_sad64's DSP
#                         variant; the model: the DSP48E1 module of yosys share/xilinx/cells_sim.v)
#   VL_ARGS="-GODD_MV=0 -GME_COARSE=0" OUT=... sim/h264/verilator/build_core.sh    (top-level parameters; this one = master's v1 search)
#
# Memory-friendly on the shared VM: one compile job, -O1 for the C++, the
# Verilator output split into small files, low priority. Expect a few
# minutes and well under 1 GB.
set -euo pipefail
cd "$(dirname "$0")/../../.."
command -v verilator >/dev/null && [[ -n ${PYNQ_TOOLS:-} ]] || { echo "source pynq/env.sh first" >&2; exit 1; }
B=${OUT:-build/h264/vl_core}
mkdir -p "$B"
SRC=(
	rtl/h264/sim/vr_check.v rtl/h264/sim/port_owner_check.v rtl/h264/sim/liveness_check.v
	rtl/h264/s1/s1_sad64.v rtl/h264/s1/s1_sad_dsp.v rtl/h264/s1/s1_intra.v
	rtl/h264/s2/s2_fifo.v rtl/h264/s2/s2_qarb.v rtl/h264/s2/s2_fwd.v rtl/h264/s2/s2_quant.v
	rtl/h264/s2/s2_ldc.v rtl/h264/s2/s2_cdc.v rtl/h264/s2/s2_inv.v rtl/h264/s2/s2_xform.v
	rtl/h264/s2/s2_ipred.v
	rtl/h264/p/p_mvpred.v rtl/h264/p/p_me.v rtl/h264/p/p_coarse.v rtl/h264/p/p_pdec.v rtl/h264/p/p_mc.v rtl/h264/p/p_s1.v
	rtl/h264/p/p_refwin.v rtl/h264/p/p_recwr.v
	rtl/h264/h264_coefbuf.v
	rtl/h264/h264_slicehdr.v rtl/h264/h264_mbwriter.v rtl/h264/h264_coef_feed.v rtl/h264/h264_cavlc.v
	rtl/h264/h264_pack_arb.v rtl/h264/h264_packer.v
	rtl/h264/h264_core.v
)
nice -n 19 verilator --cc --exe --build -j 1 -O1 \
	-DSIM -Irtl/h264 --no-timing \
	--x-assign unique --x-initial unique \
	--output-split 20000 --output-split-cfuncs 2000 \
	-Wno-fatal -Wno-lint -Wno-style -Wno-UNOPTFLAT -Wno-MULTIDRIVEN \
	${VL_ARGS:-} ${VFLAGS:-} --top-module h264_core -Mdir "$B" -o tb_core \
	"${SRC[@]}" ${EXTRA_SRC:-} sim/h264/verilator/tb_core.cpp \
	-CFLAGS "-O1 -pipe" -MAKEFLAGS "-j 1" >"$B/build.log" 2>&1 \
	|| { tail -30 "$B/build.log"; exit 1; }
echo "built $B/tb_core"
