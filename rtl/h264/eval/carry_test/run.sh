#!/usr/bin/env bash
# T2 carry DI bypass: build and check the carry test design (carry_test_top.v).
#
#   rtl/h264/eval/carry_test/run.sh            -> build/carry_test/
#   OUT=<dir> NEXTPNR_HIMBAECHEL_BIN=<binary> rtl/h264/eval/carry_test/run.sh
#       e.g. the pre-T2 binary, to compare
#   NEXTPNR_ARGS="-o carry-trim=on" rtl/h264/eval/carry_test/run.sh   extra nextpnr options
#
# Needs `source pynq/env.sh` and the chip database (rtl/h264/eval/pnr.sh makes it).
# Steps: yosys -> check_ref_cones.py -> nextpnr (FASM, routed JSON) -> fasm2frames
# -> xc7frames2bit -> bit2fasm round trip (carry mux features, whole frames)
# -> check_carry_di.py (every CARRY4 DI and S on its yosys net, which CY0 leg
# the router used). Fmax is reported low on purpose (multicycle paths, see
# carry_test_top.v). The bitstream is
# $OUT/carry_test_top.bit; see docs/phases/06b-results.md (step 8, T2) for the
# board check.
set -euo pipefail
cd "$(dirname "$0")/../../../.."
D=rtl/h264/eval/carry_test
B=${OUT:-build/carry_test}
DB=build/chipdb/chipdb-xc7z020clg400-1.bin
PART=xc7z020clg400-1
mkdir -p "$B"
rm -f "$B/carry_test_top.bit" "$B/top.frames"
# ALONGSIDE=1 lets it run next to another nextpnr: it is small, but the router still peaks at
# ~1.1 GB RSS (its per-wire tables cover the whole device).
if [[ -z ${ALONGSIDE:-} ]] && ps -eo comm= | grep -q '^nextpnr'; then
	echo "another nextpnr is running, not starting" >&2; exit 1
fi
nice -n 19 yosys -q -l "$B/synth.log" -p "read_verilog $D/carry_test_top.v; \
	synth_xilinx -flatten -abc9 -arch xc7 -top carry_test_top; check -assert; \
	tee -q -o $B/synth.stat stat; write_json $B/top.json"
python3 "$D/check_ref_cones.py" "$B/top.json"
nice -n 19 nextpnr-xilinx --chipdb "$DB" --xdc "$D/pynq_z1_carry_test.xdc" --json "$B/top.json" \
	--write "$B/routed.json" --fasm "$B/top.fasm" --freq 125 --seed "${SEED:-1}" --timing-allow-fail ${NEXTPNR_ARGS:-} \
	>"$B/pnr.log" 2>&1 || { tail -30 "$B/pnr.log"; exit 1; }
fasm2frames --part "$PART" --db-root "$PRJXRAY_DB_DIR/zynq7" "$B/top.fasm" "$B/top.frames"
xc7frames2bit --part_file "$PRJXRAY_DB_DIR/zynq7/$PART/part.yaml" --part_name "$PART" \
	--frm_file "$B/top.frames" --output_file "$B/carry_test_top.bit"
bit2fasm --db-root "$PRJXRAY_DB_DIR/zynq7" --part "$PART" "$B/carry_test_top.bit" >"$B/roundtrip.fasm"
grep -E "carry|Fed .* bypass" "$B/pnr.log" || true
grep -E "Max frequency for clock" "$B/pnr.log" | tail -2
python3 "$D/check_carry_di.py" "$B/top.json" "$B/routed.json" >"$B/check.txt" || st=$?
cat "$B/check.txt"
# The bitstream must hold what the FASM asked for: compare the carry mux features.
# CARRY4.[A-D]CY0 set = DI from O5, clear = DI from the bypass pin [A-D]X. bit2fasm also
# prints PRECYINIT.C0, the all-zero default nextpnr leaves out.
for f in top.fasm roundtrip.fasm; do
	sed -E 's/\[[0-9:]+\]$//' "$B/$f" | grep -E 'CARRY4\.[A-D]CY0|PRECYINIT' | grep -v 'PRECYINIT\.C0$' |
		sort -u >"$B/$f.carry"
done
if diff -q "$B/top.fasm.carry" "$B/roundtrip.fasm.carry" >/dev/null; then
	echo "bit2fasm round trip: carry mux features identical ($(wc -l <"$B/top.fasm.carry") lines)"
else
	echo "bit2fasm round trip: carry mux features DIFFER"; diff "$B/top.fasm.carry" "$B/roundtrip.fasm.carry" | head; st=1
fi
# Whole-bitstream round trip: frames rebuilt from bit2fasm's FASM must equal nextpnr's.
fasm2frames --part "$PART" --db-root "$PRJXRAY_DB_DIR/zynq7" "$B/roundtrip.fasm" "$B/roundtrip.frames"
if cmp -s "$B/top.frames" "$B/roundtrip.frames"; then
	echo "bit2fasm round trip: frames identical"
else
	echo "bit2fasm round trip: frames DIFFER"; st=1
fi
ls -l "$B/carry_test_top.bit"
exit "${st:-0}"
