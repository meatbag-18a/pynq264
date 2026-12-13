#!/usr/bin/env bash
# Synthesise + place and route an H.264 core for the XC7Z020-1 (PYNQ-Z1)
# with yosys + nextpnr-xilinx, to report resources and Fmax. Needs
# `source pynq/env.sh`. Generates the chip database on first use.
#
#   rtl/h264/eval/pnr.sh              Phase 6: the old h264_intra_core (hardh264),
#                                     h264_timing_top.v, 125 MHz. Needs the RTLIL
#                                     from rtl/h264/import_hardh264.sh. -> build/h264/pnr/
#   TOP=core rtl/h264/eval/pnr.sh     Phase 6b: the mode A core h264_core (I + P),
#                                     h264_core_timing_top.v, 100 MHz. -> build/h264/pnr_core/
#
# Env for TOP=core:
#   REV=<git rev>   synthesise rtl/h264 as of that revision (git archive into
#                   $B/rev_<REV>/), e.g. REV=HEAD to leave out uncommitted edits.
#                   The harness and XDC always come from the working tree.
#   STAGE=synth|pack|pnr|all (default all; pack: nextpnr --pack-only, writes
#   $B/packed.json and runs lut_sites.py on it); OUT=<dir> (default build/h264/pnr_core);
#   FREQ (MHz, default 100): the clock target. The XDC's create_clock wins over
#   nextpnr's --freq, so for FREQ != 100 a copy of pynq_z1_core_timing.xdc with
#   the period 1000/FREQ ns is written to $B/clock.xdc and used. SEED (default 1).
#   PNR_ARGS: extra nextpnr arguments (e.g. -o place-metrics=...).
#   NEXTPNR_HIMBAECHEL_BIN: the nextpnr binary (read by the nextpnr-xilinx shim).
#   MIN_AVAIL_MB (default 500): kill the step if MemAvailable drops below it.
# Each TOP=core step runs under nice -n 19 and logs wall time and peak RSS to
# $B/runs.txt. It refuses to start while another nextpnr runs.
set -euo pipefail
cd "$(dirname "$0")/../../.."
DB=build/chipdb/chipdb-xc7z020clg400-1.bin
mkdir -p build/chipdb
if [[ ! -f $DB ]]; then
	python3 "$NEXTPNR_XILINX_DIR/share/nextpnr/himbaechel/uarch/xilinx/gen/xilinx_gen.py" \
		--xray "$PRJXRAY_DB_DIR/zynq7" --device xc7z020 --bba build/chipdb/xc7z020.bba
	bbasm -l build/chipdb/xc7z020.bba "$DB"
	rm -f build/chipdb/xc7z020.bba
fi

if [[ ${TOP:-intra} != core ]]; then
B=build/h264/pnr
mkdir -p "$B"
yosys -q -l "$B/synth.log" -s rtl/h264/hardh264.ys -p "read_verilog rtl/h264/eval/h264_timing_top.v; \
	hierarchy -top h264_timing_top; delete t:\$assert; \
	synth_xilinx -flatten -abc9 -arch xc7 -top h264_timing_top; check; stat; write_json $B/top.json"
nextpnr-xilinx --chipdb "$DB" --xdc rtl/h264/eval/pynq_z1_timing.xdc --json "$B/top.json" \
	--fasm "$B/top.fasm" --freq "${FREQ:-125}" --seed "${SEED:-1}" >"$B/pnr.log" 2>&1 || true
grep -E "Max frequency" "$B/pnr.log" | tail -1
grep -A40 "Device utilisation" "$B/pnr.log" | grep -vE ":\s+0/" | sed -n 2,12p
exit 0
fi

# ---------------------------------------------------------------- TOP=core
B=${OUT:-build/h264/pnr_core}
mkdir -p "$B"
RTL=rtl/h264
if [[ -n ${REV:-} ]]; then
	R=$(git rev-parse --short "$REV")
	RTL=$B/rev_$R/rtl/h264
	if [[ ! -d $RTL ]]; then
		mkdir -p "$B/rev_$R"
		git archive "$R" rtl/h264 | tar -x -C "$B/rev_$R"
	fi
	echo "RTL from $R ($RTL)"
fi
# the files of sim/h264/verilator/build_core.sh, without the SIM-only checkers
SRC="s1/s1_sad64.v s1/s1_intra.v
	s2/s2_fifo.v s2/s2_qarb.v s2/s2_fwd.v s2/s2_quant.v s2/s2_ldc.v s2/s2_cdc.v s2/s2_inv.v
	s2/s2_xform.v s2/s2_ipred.v
	p/p_mvpred.v p/p_me.v p/p_coarse.v p/p_pdec.v p/p_mc.v p/p_s1.v p/p_refwin.v p/p_recwr.v
	h264_coefbuf.v h264_slicehdr.v h264_mbwriter.v h264_coef_feed.v h264_cavlc.v
	h264_pack_arb.v h264_packer.v h264_core.v"
FILES=""
for f in $SRC; do FILES="$FILES $RTL/$f"; done

# run CMD... niced; sample RSS and MemAvailable every 5 s; kill below MIN_AVAIL_MB
run() {
	local tag=$1; shift
	if ps -eo comm= | grep -q '^nextpnr'; then
		echo "$tag: another nextpnr is running, not starting" >&2; exit 1
	fi
	local t0 peak=0 rss av killed=0 st=0
	t0=$(date +%s)
	nice -n 19 "$@" &
	local p=$!
	while kill -0 $p 2>/dev/null; do
		rss=$( (ps -o rss= --ppid $p -p $p 2>/dev/null || true) | awk '{s+=$1} END {print s+0}')
		if ((rss > peak)); then peak=$rss; fi
		av=$(free -m | awk '/Mem:/{print $7}')
		if ((av < ${MIN_AVAIL_MB:-500})); then
			pkill -P $p 2>/dev/null || true; kill $p 2>/dev/null || true
			killed=1; echo "$tag: killed, MemAvailable $av MB (RSS $((rss / 1024)) MB)" >&2
		fi
		sleep 5
	done
	wait $p || st=$?
	local line
	line="$(date -Is) $tag: exit $st, wall $(($(date +%s) - t0)) s, peak RSS $((peak / 1024)) MB"
	((killed == 0)) || line="$line, KILLED (low memory)"
	echo "$line" | tee -a "$B/runs.txt"
	((killed == 0)) || exit 1
	return $st
}

if [[ ${STAGE:-all} != pnr && ${STAGE:-all} != pack ]]; then
	# the Xilinx cell library first: the core instantiates FDRE (p_refwin_rep)
	cat >"$B/synth.ys" <<EOT
read_verilog -lib -specify +/xilinx/cells_sim.v
read_verilog -I$RTL $FILES
read_verilog rtl/h264/eval/h264_core_timing_top.v
hierarchy -check -top h264_core_timing_top
delete t:\$assert
synth_xilinx -flatten -abc9 -arch xc7 -top h264_core_timing_top
check
tee -o $B/synth.stat stat
write_json $B/top.json
EOT
	run synth yosys -q -l "$B/synth.log" -s "$B/synth.ys"
fi
if [[ ${STAGE:-all} == pack ]]; then
	run pack nextpnr-xilinx --chipdb "$DB" --xdc rtl/h264/eval/pynq_z1_core_timing.xdc \
		--json "$B/top.json" --pack-only --write "$B/packed.json" >"$B/pack.log" 2>&1
	nice -n 19 python3 rtl/h264/eval/lut_sites.py "$B/packed.json" | tee "$B/lut_sites.txt"
	exit 0
fi
if [[ ${STAGE:-all} != synth ]]; then
	NP=$(readlink -f "${NEXTPNR_HIMBAECHEL_BIN:-$(command -v nextpnr-himbaechel)}")
	XDC=rtl/h264/eval/pynq_z1_core_timing.xdc
	if [[ ${FREQ:-100} != 100 ]]; then
		PER=$(python3 -c "print(f'{1000 / ${FREQ}:.3f}')")
		sed "s/-period 10.00/-period $PER/" "$XDC" >"$B/clock.xdc"
		XDC=$B/clock.xdc
	fi
	echo "$(date -Is) nextpnr binary $NP sha256 $(sha256sum "$NP" | cut -c1-64); FREQ ${FREQ:-100} ($XDC)" | tee -a "$B/runs.txt"
	# shellcheck disable=SC2086
	run pnr nextpnr-xilinx --chipdb "$DB" --xdc "$XDC" \
		--json "$B/top.json" --fasm "$B/top.fasm" --freq "${FREQ:-100}" --seed "${SEED:-1}" \
		--write "$B/routed.json" ${PNR_ARGS:-} >"$B/pnr.log" 2>&1 || true
	grep -E "Max frequency" "$B/pnr.log" | tail -1
	grep -A40 "Device utilisation" "$B/pnr.log" | grep -vE ":\s+0/" | sed -n 2,14p
fi
