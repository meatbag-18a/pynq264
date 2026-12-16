#!/bin/bash
# Phase 5 F2/F3 board test, fully scripted from the PC wired to the board (192.168.2.100/24 on
# that NIC; UDP 5004 must be open inbound, control replies to UDP 5000 come back as
# "established"). Board in JTAG boot mode, USB on PROG/UART; no bitstream needed (the
# synthetic audio source runs in pump, sw/pump/synth.c).
#
#   tools/p5_board_test.sh [OUT_DIR]          (default build/p5board)
#
# Steps: build and load pump over JTAG, log the UART, wait for the link, then record with
# tools/pumpctl.py (synthetic source):
#   1 ts   48 kHz, 4 Mb/s TS, 20 s
#   2 rtx  48 kHz, 4 Mb/s TS, 20 s
#   3 rtx  48 kHz, 4 Mb/s, 20 s, 1 % of datagrams dropped on purpose by the receiver
#          (exercises NACK + zero-copy re-send on the real GEM)
#   4 rtx  44.1 kHz, 40 Mb/s TS, 10 s, 2 % dropped
#   5 keepalive timeout: `start` alone, the board must stop within ~5 s
# Each file is checked by sw/pump/test/check_ts.py (TS structure, CC, PCR interval and
# constant rate, PTS - PCR, 302M decode bit-exact against the synthetic PCM, ffprobe and the
# ffmpeg decode), and decoded to a 24-bit WAV for listening (white noise at -24 dBFS: keep
# the volume low). Ends with a PASS/FAIL table; logs and files stay in OUT_DIR.
set -u
cd "$(dirname "$0")/.."
OUT=${1:-build/p5board}
BOARD=192.168.2.254
mkdir -p "$OUT"
# shellcheck disable=SC1091
source pynq/env.sh >/dev/null 2>&1 || true
declare -a RESULTS
res() { RESULTS+=("$1: $2"); echo "== $1: $2"; }
PCTL="python3 tools/pumpctl.py --board $BOARD"

echo "== build and load pump"
make pump > "$OUT/build.log" 2>&1 || { echo "make pump failed (see $OUT/build.log)"; exit 1; }
python3 tools/serialsh.py watch 400 > "$OUT/uart.log" 2>&1 &
UART_PID=$!
sleep 1
if ! jtag/bringup.sh pump > "$OUT/jtag.log" 2>&1; then
	echo "jtag/bringup.sh pump failed (see $OUT/jtag.log)"
	kill $UART_PID 2>/dev/null
	exit 1
fi

echo "== waiting for the link"
up=0
for _ in $(seq 1 30); do
	if $PCTL status 2>/dev/null | grep -q "link=up"; then up=1; break; fi
	sleep 1
done
if [ $up = 0 ]; then
	echo "no status reply with link=up after 30 s (see $OUT/uart.log)"
	kill $UART_PID 2>/dev/null
	exit 1
fi
$PCTL status | tee "$OUT/status0.txt"
ping -c 3 -q $BOARD > "$OUT/ping.txt" 2>&1 && res ping PASS || res ping FAIL

record() {   # name format seconds drop rate check-args... ; settings in $SET
	local name=$1 fmt=$2 sec=$3 drop=$4 rate=$5
	shift 5
	echo "== $name: $fmt, $SET, $sec s, receiver drop $drop"
	# shellcheck disable=SC2086
	$PCTL run --format "$fmt" --seconds "$sec" --drop "$drop" --out "$OUT/$name.ts" \
		--set $SET > "$OUT/$name.pc.log" 2>&1
	local rc=$?
	grep -E "^(ts|rtx):|^ok status" "$OUT/$name.pc.log" | sed 's/^/   /'
	python3 sw/pump/test/check_ts.py "$OUT/$name.ts" --rate "$rate" --ffmpeg \
		--min-seconds $((sec - 3)) "$@" > "$OUT/$name.check.txt" 2>&1
	local crc=$?
	sed 's/^/   /' "$OUT/$name.check.txt"
	ffmpeg -v error -y -i "$OUT/$name.ts" -c:a pcm_s24le "$OUT/$name.wav" 2> "$OUT/$name.ffmpeg.txt"
	ffprobe -v error -show_streams "$OUT/$name.ts" > "$OUT/$name.ffprobe.txt" 2>&1
	if [ $rc = 0 ] && [ $crc = 0 ]; then res "$name" PASS; else res "$name" "FAIL (run $rc, check $crc)"; fi
}

SET="source=synth synth_fs=48000 ts_rate=4000000"
record ts48 ts 20 0 4000000
record rtx48 rtx 20 0 4000000
record rtx48_drop1 rtx 20 0.01 4000000
SET="source=synth synth_fs=44100 ts_rate=40000000"
record rtx44_drop2 rtx 10 0.02 40000000
$PCTL set synth_fs=48000 ts_rate=4000000 > /dev/null

echo "== keepalive timeout"
$PCTL send "start 5004 ts" | tee "$OUT/timeout.txt"
sleep 2
s1=$($PCTL status | grep -o "streaming=[0-9]" | head -1)
sleep 6
s2=$($PCTL status | grep -o "streaming=[0-9]" | head -1)
echo "   after 2 s: $s1, after 8 s: $s2" | tee -a "$OUT/timeout.txt"
[ "$s1" = streaming=1 ] && [ "$s2" = streaming=0 ] && res keepalive-timeout PASS \
	|| res keepalive-timeout FAIL

$PCTL status > "$OUT/status1.txt"
sleep 1
kill $UART_PID 2>/dev/null
wait $UART_PID 2>/dev/null
echo
echo "== UART (stream lines)"
grep -aE "ts stream|stopped|ts:|    cap_" "$OUT/uart.log" | sed 's/^/   /' | tail -40
echo
echo "== summary ($OUT)"
for r in "${RESULTS[@]}"; do echo "   $r"; done
printf '%s\n' "${RESULTS[@]}" > "$OUT/summary.txt"
grep -q FAIL "$OUT/summary.txt" && exit 1
exit 0
