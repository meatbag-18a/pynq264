#!/usr/bin/env bash
# Reproducers for docs/vendor-bugs.md. Each case prints
#   <ID> BUG PRESENT: <what was observed>    or    <ID> ok: <expected behaviour seen>
# Needs `source pynq/env.sh` and sim/hardh264/build.sh (Verilator model and
# GHDL library of hardh264 from the vendor/hardh264 submodule, whose fork
# already carries the GH-1 workaround).
# Usage: sim/hardh264/bugs/repro.sh [ID...]     (default: all)
set -uo pipefail
cd "$(dirname "$0")/../../.."
ROOT=$PWD
W=build/h264/bugs
mkdir -p "$W"
V=vendor/hardh264/src
VL=build/h264/vl/tb
G=(--std=08 -frelaxed -fsynopsys --workdir=build/h264/ghdl)
want=("$@")
run() { [[ ${#want[@]} == 0 ]] || [[ " ${want[*]} " == *" $1 "* ]]; }

# encode W H QP in.yuv -> sets ENC_RC, writes $W/$tag.{264,rec.yuv}; check conformance
conform() {	# tag w h qp in.yuv
	local tag=$1 w=$2 h=$3 qp=$4 in=$5
	timeout 120 "$VL" "$w" "$h" 1 "$qp" 0 "$in" "$W/$tag.264" "$W/$tag.rec.yuv" >"$W/$tag.log" 2>&1
	ENC_RC=$?
	[[ $ENC_RC == 0 ]] || return 2
	{ python3 -I sim/hardh264/h264hdr.py "$w" "$h"; cat "$W/$tag.264"; } >"$W/$tag.full.264"
	ffmpeg -v error -xerror -skip_loop_filter all -f h264 -i "$W/$tag.full.264" -f rawvideo -y "$W/$tag.dec.yuv" 2>"$W/$tag.ffmpeg.log" || return 3
	cmp -s "$W/$tag.dec.yuv" "$W/$tag.rec.yuv" || return 1
	return 0
}

if run HH-1; then
	# (a) unit level: three blocks back to back
	B1="-1 0 0 0 0 0 0 0 0 0 0 0 0 -1 0 -1"; B2="1 21 -7 -47"; B3="7 68 -57 -116"
	ghdl -a "${G[@]}" sim/hardh264/bugs/cavlc_unit_tb.vhd 2>/dev/null
	rb=$(ghdl --elab-run "${G[@]}" cavlc_unit_tb "-gBLOCKS=$B1;$B2;$B3" -gGAP=2 --ieee-asserts=disable 2>/dev/null | sed -n 4p)
	alone=$(ghdl --elab-run "${G[@]}" cavlc_unit_tb "-gBLOCKS=$B1" -gGAP=2 --ieee-asserts=disable 2>/dev/null | sed -n 4p)
	if [[ $rb == 0000000010 ]]; then echo "HH-1 ok: run_before of block 1 = 0000000010 with blocks back to back"
	else echo "HH-1 BUG PRESENT: run_before of block 1 = $rb back to back (alone: $alone; expected 0000000010)"; fi
	# (b) whole encoder: 64x64 crop of testsrc2 at QP 20
	ffmpeg -v error -y -f lavfi -i testsrc2=size=1920x1080:rate=30 -frames:v 1 \
		-vf crop=64:64:1568:720,format=yuv420p -f rawvideo "$W/hh1.yuv"
	conform hh1 64 64 20 "$W/hh1.yuv"
	case $? in
		0) echo "HH-1 ok: 64x64 crop QP 20 conformant (decoder == encoder reconstruction)";;
		1) echo "HH-1 BUG PRESENT: 64x64 crop QP 20: decoder output != encoder reconstruction ($(cmp -l "$W/hh1.dec.yuv" "$W/hh1.rec.yuv" | wc -l) bytes differ)";;
		*) echo "HH-1 ?: encode/decode failed (see $W/hh1.*.log)";;
	esac
fi

if run HH-2; then
	ffmpeg -v error -y -f lavfi -i "testsrc2=size=64x32:rate=1,noise=alls=60:allf=t" -frames:v 1 \
		-pix_fmt yuv420p -f rawvideo "$W/hh2.yuv"
	conform hh2 64 32 18 "$W/hh2.yuv"
	rc=$?
	if [[ $rc == 2 ]]; then
		echo "HH-2 BUG PRESENT: encoder hung at QP 18 ($(grep -o 'WATCHDOG.*' "$W/hh2.log" | cut -c1-60)...)"
		a=$(timeout 300 ghdl --elab-run "${G[@]}" h264enc_tb -gIMGWIDTH=64 -gIMGHEIGHT=32 -gNFRAMES=1 -gINITQP=18 \
			-gFEEDDELAY=0 "-gINFILE=$W/hh2.yuv" "-gOUTFILE=$W/hh2g.264" "-gRECFILE=$W/hh2g.yuv" \
			--ieee-asserts=disable --stop-time=1ms 2>&1 | grep -m1 -o 'assertion failure.*')
		echo "HH-2        GHDL behavioural model: ${a:-no assertion}"
	elif [[ $rc == 0 ]]; then echo "HH-2 ok: 64x32 noise QP 18 encodes and is conformant"
	else echo "HH-2 ?: encoded but not conformant (rc $rc)"; fi
fi

if run HH-3; then
	ffmpeg -v error -y -f lavfi -i testsrc2=size=352x288:rate=30 -frames:v 1 -pix_fmt yuv420p -f rawvideo "$W/hh3.yuv"
	for qp in 29 30; do
		conform hh3_$qp 352 288 $qp "$W/hh3.yuv"
		case $? in
			0) echo "HH-3 ok: QP $qp conformant";;
			1) echo "HH-3 BUG PRESENT: QP $qp: decoder output != encoder reconstruction (chroma)";;
			*) echo "HH-3 ?: QP $qp encode/decode failed";;
		esac
	done
fi

if run HH-7; then
	[[ -f $W/hh3.yuv ]] || ffmpeg -v error -y -f lavfi -i testsrc2=size=352x288:rate=30 -frames:v 1 -pix_fmt yuv420p -f rawvideo "$W/hh3.yuv"
	for qp in 47 48 51; do
		conform hh7_$qp 352 288 $qp "$W/hh3.yuv"
		case $? in
			0) echo "HH-7 ok: QP $qp conformant";;
			1) echo "HH-7 BUG PRESENT: QP $qp: decoder output != encoder reconstruction (luma)";;
			*) echo "HH-7 ?: QP $qp encode/decode failed";;
		esac
	done
fi

if run HH-8; then
	for b in dctransform0 dctransform1; do
		out=$(python3 sim/hardh264/cocotb/run.py $b 2>&1)
		if grep -q "TESTS=3 PASS=3 FAIL=0" <<<"$out"; then echo "HH-8 ok: $b (TOGETHER=${b: -1}) passes: model, READYO/burst rules, two 2x2s in flight, reset"
		else echo "HH-8 BUG PRESENT: $b: $(grep -m1 -oE '(AssertionError|assertion failure).*' <<<"$out" | cut -c1-120)"; fi
	done
fi

if run HH-4; then
	# drive the fork's h264topskeleton (ALIGN_VALID pulsed at the end of the slice)
	# and compare its NAL with the Verilator model of our glue
	ffmpeg -v error -y -f lavfi -i "testsrc2=size=64x64:rate=1,noise=alls=30:allf=t" -frames:v 1 \
		-pix_fmt yuv420p -f rawvideo "$W/hh4.yuv"
	mkdir -p "$W/hh4"
	ghdl -a "${G[@]/--workdir=*/--workdir=$W/hh4}" $V/misc.vhd $V/h264components.vhd \
		$(ls $V/h264*.vhd | grep -v components) sim/hardh264/bugs/skeleton_tb.vhd >"$W/hh4.log" 2>&1
	timeout 300 ghdl --elab-run "${G[@]/--workdir=*/--workdir=$W/hh4}" skeleton_tb -gIMGWIDTH=64 -gIMGHEIGHT=64 \
		-gINITQP=24 "-gINFILE=$W/hh4.yuv" "-gOUTFILE=$W/hh4_skel.264" --ieee-asserts=disable >>"$W/hh4.log" 2>&1
	timeout 120 "$VL" 64 64 1 24 0 "$W/hh4.yuv" "$W/hh4_vl.264" "$W/hh4_vl.rec.yuv" >/dev/null 2>&1
	if grep -q "^FRAME n=0" "$W/hh4.log" && cmp -s "$W/hh4_skel.264" "$W/hh4_vl.264"; then
		echo "HH-4 ok: h264topskeleton finishes the slice; NAL identical to the model"
	else echo "HH-4 BUG PRESENT: h264topskeleton did not finish the slice or its NAL differs (see $W/hh4.log)"; fi
fi

if run HH-5; then
	mkdir -p "$W/hh5"
	if ghdl -a --std=08 -frelaxed -fsynopsys --workdir="$W/hh5" $V/misc.vhd $V/h264components.vhd \
		vendor/hardh264/tests/h264topsim.vhd >"$W/hh5.log" 2>&1; then echo "HH-5 ok: h264topsim analyses"
	else echo "HH-5 BUG PRESENT: h264topsim does not analyse: $(grep -m1 -o "can't resolve overload.*" "$W/hh5.log")"; fi
fi

if run HH-6; then
	out=$(yosys -m ghdl -q -p "ghdl --std=08 -frelaxed -fsynopsys $V/misc.vhd $V/h264intra8x8cc.vhd -e h264intra8x8cc" 2>&1)
	if grep -q 'port "CMODEO" is never assigned' <<<"$out"; then
		echo "HH-6 BUG PRESENT: h264intra8x8cc output CMODEO is never assigned"
	else echo "HH-6 ok: CMODEO assigned"; fi
fi

if run GH-1; then
	mkdir -p "$W/gh1s" "$W/gh1n"
	GG=(--std=08 -frelaxed -fsynopsys)
	ghdl -a "${GG[@]}" --workdir="$W/gh1s" sim/hardh264/bugs/ghdl_signed_eq.vhd sim/hardh264/bugs/ghdl_signed_eq_tb.vhd
	sim=$(ghdl --elab-run "${GG[@]}" --workdir="$W/gh1s" signed_eq_tb 2>/dev/null | grep -c '^zig=')
	ghdl --synth "${GG[@]}" --workdir="$W/gh1s" --out=vhdl signed_eq 2>/dev/null \
		| sed -E '/use IEEE\.std_logic_(arith|signed|unsigned)\.all;/Id' >"$W/gh1_synth.vhd"
	ghdl -a "${GG[@]}" --workdir="$W/gh1n" "$W/gh1_synth.vhd" sim/hardh264/bugs/ghdl_signed_eq_tb.vhd
	syn=$(ghdl --elab-run "${GG[@]}" --workdir="$W/gh1n" signed_eq_tb 2>/dev/null | grep -c '^zig=')
	if [[ $sim == "$syn" ]]; then echo "GH-1 ok: simulation and synthesis agree ($sim matches)"
	else echo "GH-1 BUG PRESENT: zig = 3/11/15 matches $sim values in simulation but $syn in the synthesised netlist"; fi
fi

if run GH-2; then
	out=$(yosys -m ghdl -q -p "ghdl --std=08 -frelaxed -fsynopsys -gTOGETHER=1 $V/misc.vhd $V/h264dctransform.vhd $V/h264quantise.vhd -e h264dctransform; ghdl --std=08 -frelaxed -fsynopsys h264quantise" 2>&1)
	if grep -q 'no generic' <<<"$out"; then echo "GH-2 BUG PRESENT: $(grep -m1 -o 'no generic.*' <<<"$out") (on the second, generic-free entity)"
	else echo "GH-2 ok: -g applies to one elaboration only"; fi
fi

if run GH-3; then
	# unmodified upstream entities (the fork changed h264dctransform, which hides case a)
	U=docs/bug-reports/gh3/hardh264
	RD="ghdl -read --std=08 -frelaxed -fsynopsys $U/h264dctransform.vhd $U/h264quantise.vhd"
	for top in ghdl_read_wrap ghdl_read_default; do
		out=$(yosys -m ghdl -q -p "$RD; read_verilog sim/hardh264/bugs/$top.v; hierarchy -top $top" 2>&1)
		if e=$(grep -m1 -oE 'raised [A-Z_.]+ ?:.*' <<<"$out"); then echo "GH-3 BUG PRESENT: ghdl -read + $top.v: $e"
		else echo "GH-3 ok: ghdl -read + $top.v elaborates"; fi
	done
fi
