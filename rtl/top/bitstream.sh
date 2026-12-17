#!/usr/bin/env bash
# Bitstream from a host package's routed job: checks that routing finished and every clock meets its
# target, then fasm2frames -> xc7frames2bit (as rtl/hdmi/build.sh).
#   rtl/top/bitstream.sh <unpacked results dir> <job, e.g. E0> [out dir]
#   e.g. rtl/top/bitstream.sh /path/results-cp23 E0
# Needs `source pynq/env.sh` (PRJXRAY_DB_DIR, fasm2frames, xc7frames2bit).
# clk_core: passes at 71.43 MHz (msys on the bank-35 PLL, TX_BUFIO = 1: 1000 / 14; was 71.67 = 1080p60 + 10 %); down to 63.31 MHz (1080p60 with no margin, after the
# s2_quant stages) with a warning (user 2026-12-15, PLAN §13).
# FCLK0 (aclk): passes at 90.91 MHz; below that, down to 71.43 MHz (IO PLL 1000 MHz / 14), with a warning
# naming the divider to use (sw/pump clk.h FCLK0_DIV0 / FCLK0_HZ; no new place and route; PLAN §13, user
# 2026-12-15: a lower FCLK0 is fine while the DDR bandwidth suffices, 2.6x margin at / 14).
# FORCE=1 writes the bitstream despite a failure.
set -euo pipefail
R=$1; J=$2
O=${3:-build/bit/$(basename "$R")-$J}
L=$R/out/$J/pnr.log
F=$R/out/$J/top.fasm
PART=xc7z020clg400-1
[[ -f $L ]] || { echo "no $L" >&2; exit 1; }
fail=0
last=$(grep -E 'iter=[0-9]+ ' "$L" | tail -1 || true)
echo "router: ${last:-no iterations}"
if ! grep -q 'overused=0 ' <<<"$last"; then echo "FAIL: routing did not finish with 0 overused wires"; fail=1; fi
[[ -f $F ]] || { echo "FAIL: no $F"; fail=1; }
# clock targets (MHz); aclk has a fallback
# tx-B renamed the RX clock buffer tclk_g -> tclk_buf; tx-D (BUFIO/BUFR) adds b.tx1, the HDMI OUT parallel clock
declare -A T=([b.clk_core]=71.43 [b.aud.a.clk_px]=148.5 [b.rxp.tclk_buf]=148.5 [b.tx1]=148.5 [b.aud.a.clk_sys]=125 [aclk]=90.91)
fmax=$(grep -E "Max frequency for clock" "$L" | tail -10)
echo "$fmax"
for c in "${!T[@]}"; do
	f=$(grep -F "'$c'" <<<"$fmax" | tail -1 | sed -E 's/.*: ([0-9.]+) MHz.*/\1/' || true)
	[[ -n $f ]] || { echo "FAIL: no Fmax line for $c"; fail=1; continue; }
	if awk -v f="$f" -v t="${T[$c]}" 'BEGIN{exit !(f>=t)}'; then echo "ok   $c $f >= ${T[$c]}"
	elif [[ $c == b.clk_core ]] && awk -v f="$f" 'BEGIN{exit !(f>=63.31)}'; then
		echo "WARN $c $f: below 71.43 (the clk_core target), at least 63.31 (1080p60 with no margin)"
	elif [[ $c == aclk ]] && n=$(awk -v f="$f" 'BEGIN{for (n = 12; n <= 14; n++) if (1000 / n <= f) {print n; exit}; exit 1}'); then
		echo "WARN $c $f: below 90.91; ok at $(awk -v n="$n" 'BEGIN{printf "%.2f", 1000 / n}') MHz -> sw/pump clk.h FCLK0_DIV0 $n, FCLK0_HZ $(awk -v n="$n" 'BEGIN{printf "%d", 1e9 / n + 0.5}')"
	else echo "FAIL $c $f < ${T[$c]}"; fail=1; fi
done
if (( fail )) && [[ ${FORCE:-0} != 1 ]]; then echo "not writing a bitstream (FORCE=1 overrides)"; exit 1; fi
mkdir -p "$O"
fasm2frames --part "$PART" --db-root "$PRJXRAY_DB_DIR/zynq7" "$F" "$O/top.frames"
xc7frames2bit --part_file "$PRJXRAY_DB_DIR/zynq7/$PART/part.yaml" --part_name "$PART" \
	--frm_file "$O/top.frames" --output_file "$O/mode_a_top.bit"
(cd "$O" && sha256sum mode_a_top.bit > mode_a_top.bit.sha256)
ls -l "$O/mode_a_top.bit"; cat "$O/mode_a_top.bit.sha256"
