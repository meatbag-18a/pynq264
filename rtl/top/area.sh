#!/usr/bin/env bash
# Area of the mode A draft top (mode_a_draft_top.v: hdmi_capture_top + h264_core on its own
# 71.67 MHz MMCM clock): yosys, then nextpnr --pack-only (no placement) with one or more
# nextpnr binaries, and rtl/h264/eval/lut_sites.py on each packed netlist.
#
#   rtl/top/area.sh                  synth + pack with the variants below -> build/mode_a_draft/
#   STAGE=synth|pack                 only one of the two (default both)
#   REV=<git rev>                    rtl/h264 as of that revision (default HEAD: git archive, so
#                                    uncommitted core edits stay out); rtl/hdmi, rtl/ps7 and
#                                    rtl/top from the working tree
#   VARIANTS="name=binary[:nextpnr args] ..."  default:
#     orig=pynq/opt/bin/nextpnr-himbaechel.orig  (openXC7 12b4fb4)
#     new=pynq/opt/bin/nextpnr-himbaechel        (the fork, vendor/nextpnr.md)
#     fit=pynq/opt/bin/nextpnr-himbaechel:-o carry-di-bypass=fit
#   FE_STANDIN=0|1                   mode_a_draft_top FE_STANDIN: 1 adds the Phase 7 front-end area
#                                    stand-in (rtl/top/fe_standin.v; closure plan A5). Default 0
#   STATUS_GP0=0|1                   mode_a_draft_top STATUS_GP0: the bring-up status words on GP0.
#                                    Default 1 (0 = the netlist before A5)
#   OUT=<dir>                        default build/mode_a_draft (use one directory per variant, e.g.
#                                    OUT=build/mode_a_fe1 FE_STANDIN=1)
#   TOP=mode_a_top                   the real mode A top (mode_a_top.v: hdmi_rx_board + fe_video +
#                                    enc_top + ps7_mode_a; rtl/fe and rtl/enc from the working tree)
#                                    instead of the draft; FE_STANDIN / STATUS_GP0 do not apply; default
#                                    OUT=build/mode_a_top. Default TOP=mode_a_draft_top
#   DIAG=0|1                         mode_a_top only: the hdmi_diag counters (BSCANE2 USER3). Default 0;
#                                    1 for diagnostic images (cp33d). Recorded in synth.rev
#   FE_ROOT=<dir>                    rtl/fe from <dir>/rtl/fe (default: the working tree)
#   MMCM_BW=LOW|HIGH|OPTIMIZED       TOP=mode_a_top only: the RX/TX MMCM BANDWIDTH (hdmi_rx_board
#                                    MMCM_BW, docs/phases/data/tx-A.md); recorded in synth.rev.
#                                    Default unset = the RTL default (OPTIMIZED)
#   CORE_DEFS="-DSAD_DSP"            defines for rtl/h264 (SAD_DSP: s1_sad64's DSP48E1 variant); recorded
#                                    in synth.rev. Default none
# Needs `source pynq/env.sh` and build/chipdb/chipdb-xc7z020clg400-1.bin (rtl/h264/eval/pnr.sh).
# Everything runs under nice -n 19; one nextpnr at a time; each heavy step waits for 1.5 GB of
# MemAvailable (yosys peaks at ~1.3 GB, nextpnr pack ~1 GB, lut_sites.py ~1.5 GB).
# Results: $B/summary.txt (per variant: the utilisation, nextpnr's LUT position line, lut_sites.py).
# yosys's abc9 and gcc's LTO use $TMPDIR (default /tmp, a 1 GB tmpfs on the dev VM).
set -euo pipefail
cd "$(dirname "$0")/../.."
R=$PWD
TOP=${TOP:-mode_a_draft_top}
if [[ $TOP == mode_a_top ]]; then B=${OUT:-build/mode_a_top}; else B=${OUT:-build/mode_a_draft}; fi
DB=$R/build/chipdb/chipdb-xc7z020clg400-1.bin
mkdir -p "$B"

wait_mem() {
	local av
	while av=$(free -m | awk '/Mem:/{print $7}'); ((av < 1500)); do
		echo "waiting: MemAvailable $av MB" >&2; sleep 30
	done
}

if [[ ${STAGE:-all} != pack ]]; then
	REV=$(git rev-parse --short "${REV:-HEAD}")
	H=$B/rev_$REV/rtl/h264
	if [[ ! -d $H ]]; then
		mkdir -p "$B/rev_$REV"
		git archive "$REV" rtl/h264 | tar -x -C "$B/rev_$REV"
	fi
	H=$(readlink -f "$H")
	HF=""
	for f in s1/s1_sad64.v s1/s1_intra.v \
		s2/s2_fifo.v s2/s2_qarb.v s2/s2_fwd.v s2/s2_quant.v s2/s2_ldc.v s2/s2_cdc.v s2/s2_inv.v \
		s2/s2_xform.v s2/s2_ipred.v \
		p/p_mvpred.v p/p_me.v p/p_coarse.v p/p_pdec.v p/p_mc.v p/p_s1.v p/p_refwin.v p/p_recwr.v \
		h264_coefbuf.v h264_slicehdr.v h264_mbwriter.v h264_coef_feed.v h264_cavlc.v \
		h264_pack_arb.v h264_packer.v h264_core.v; do HF="$HF $H/$f"; done
	[[ -f $H/s1/s1_sad_dsp.v ]] && HF="$HF $H/s1/s1_sad_dsp.v"	# (revisions before SAD_DSP lack it)
	CF=""
	for f in rtl/hdmi/*.v rtl/hdmi/xil/*.v rtl/ps7/*.v rtl/hdmi/top/hdmi_rx_board.v; do CF="$CF $R/$f"; done
	cp rtl/hdmi/*.hex "$B/"	# $readmemh paths are relative to yosys' cwd
	FE=${FE_STANDIN:-0}; SG=${STATUS_GP0:-1}
	FER=$(realpath "${FE_ROOT:-$R}")	# rtl/fe from there (e.g. a git archive snapshot)
	# hierarchy -chparam fixes the top's parameters (and renames nothing: -top is the base name)
	if [[ $TOP == mode_a_top ]]; then
		TF=""
		for f in "$FER"/rtl/fe/*.v; do TF="$TF $f"; done
		for f in rtl/enc/*.v rtl/top/mode_a_top.v; do TF="$TF $R/$f"; done
		HIER="hierarchy -top mode_a_top -chparam DIAG ${DIAG:-0}"
		# hierarchy -chparam cannot take a string; chparam -set can
		if [[ -n ${MMCM_BW:-} ]]; then HIER="chparam -set MMCM_BW \"$MMCM_BW\" mode_a_top
$HIER"; fi
		FE=-; SG=1
	else
		TF="$R/rtl/top/fe_standin.v $R/rtl/top/mode_a_draft_top.v"
		HIER="hierarchy -top mode_a_draft_top -chparam FE_STANDIN $FE -chparam STATUS_GP0 $SG"
	fi
	cat >"$B/synth.ys" <<EOT
read_verilog -sv -I$R/rtl/hdmi $CF
read_verilog ${CORE_DEFS:-} -I$H $HF
read_verilog -sv -I$FER/rtl/fe $TF
$HIER
delete t:\$assert
synth_xilinx -flatten -abc9 -arch xc7 -top $TOP
check
tee -o synth.stat stat
write_json top.json
EOT
	echo "$TOP, rtl/h264 from $REV, FE_STANDIN=$FE STATUS_GP0=$SG, CORE_DEFS='${CORE_DEFS:-}'$([[ $TOP == mode_a_top ]] && echo " DIAG=${DIAG:-0} MMCM_BW=${MMCM_BW:-default}")" >"$B/synth.rev"
	wait_mem
	t0=$(date +%s)
	(cd "$B" && nice -n 19 yosys -q -l synth.log -s synth.ys)
	echo "$(date -Is) synth ($TOP, rtl/h264 $REV, FE_STANDIN=$FE STATUS_GP0=$SG): wall $(($(date +%s) - t0)) s" | tee -a "$B/runs.txt"
fi
[[ ${STAGE:-all} == synth ]] && exit 0

if [[ $TOP == mode_a_top ]]; then
	cat constraints/pynq_z1_hdmi.xdc rtl/top/pynq_z1_mode_a.xdc >"$B/top.xdc"
else
	cat constraints/pynq_z1_hdmi.xdc rtl/top/pynq_z1_mode_a_draft.xdc >"$B/top.xdc"
fi
VARIANTS=${VARIANTS:-"orig=pynq/opt/bin/nextpnr-himbaechel.orig new=pynq/opt/bin/nextpnr-himbaechel fit=pynq/opt/bin/nextpnr-himbaechel:-o carry-di-bypass=fit"}
# split on the spaces between variants only: "name=bin:args" may hold spaces in args
IFS=$'\n' read -r -d '' -a VS < <(sed -E 's/ ([A-Za-z0-9_]+=)/\n\1/g' <<<"$VARIANTS" && printf '\0')
: >"$B/summary.txt"
for v in "${VS[@]}"; do
	name=${v%%=*}; rest=${v#*=}; bin=${rest%%:*}; args=""
	[[ $rest == *:* ]] && args=${rest#*:}
	bin=$(readlink -f "$bin")
	while ps -eo comm= | grep -q '^nextpnr'; do echo "waiting: another nextpnr runs" >&2; sleep 30; done
	wait_mem
	t0=$(date +%s)
	st=0
	# shellcheck disable=SC2086
	NEXTPNR_HIMBAECHEL_BIN=$bin nice -n 19 nextpnr-xilinx --chipdb "$DB" --xdc "$B/top.xdc" \
		--json "$B/top.json" --pack-only --write "$B/packed_$name.json" $args >"$B/pack_$name.log" 2>&1 || st=$?
	echo "$(date -Is) pack $name ($bin sha256 $(sha256sum "$bin" | cut -c1-16)…, args '$args'): exit $st, wall $(($(date +%s) - t0)) s" |
		tee -a "$B/runs.txt"
	wait_mem
	nice -n 19 python3 rtl/h264/eval/lut_sites.py "$B/packed_$name.json" >"$B/lut_sites_$name.txt" || true
	{
		echo "== $name: $bin $args (exit $st)"
		grep -E "LUT positions|Fed .* bypass|ERROR" "$B/pack_$name.log" || true
		grep -A80 "Device utilisation" "$B/pack_$name.log" | grep -E "^Info:\s+(SLICE_LUTX|SLICE_FFX|CARRY4|RAMB..E1|DSP48E1|MMCME2_ADV|BUFGCTRL|PS7):" || true
		grep -iE "sites|bound" "$B/lut_sites_$name.txt" || true
	} | tee -a "$B/summary.txt"
	rm -f "$B/packed_$name.json"	# ~100 MB each; rerun with STAGE=pack to remake
done
