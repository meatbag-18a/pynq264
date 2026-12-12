#!/bin/sh
# mirrorctl end to end against the host build of the board side (sw/pump/test/pumphost.c,
# as in sw/pump/test/loopback.sh): pumphost on 127.0.0.1 with injected loss of stream
# datagrams (first sends and re-sends) and of NACKs, `mirrorctl record` (MKV + --ts), then
#   - sw/pump/test/check_ts.py --strict-end on the saved TS: complete, PSI/PCR/PES valid, audio
#     bit-exact against the synthetic PCM, ffmpeg's decode = the checker's; the recording ends
#     on a PES boundary (mirrorctl trims a PES the stop cut into), so ffmpeg decodes it with
#     no error, and mirrorctl's own ffmpeg (MKV) logged none either;
#   - tests/check_mkv.py: FLAC, 2 ch, the source's rate (relabelled, not resampled), 24 bit,
#     decoded PCM = the TS's decode (hence bit-exact to the synthetic source), duration right.
# Cases: rtx 48 kHz 4 Mb/s 2 % loss; rtx 44.1 kHz 40 Mb/s 2 % loss; rtx 32 kHz 1 % loss;
# ts 48 kHz and ts 44.1 kHz without loss; rtx stopped by SIGINT.
# Usage (from anywhere): mirrorctl/tests/loopback.sh [BUILD_DIR]   (default build/mirrorctl)
set -e
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
B=${1:-$ROOT/build/mirrorctl}
mkdir -p "$B"
B=$(cd "$B" && pwd)
cd "$ROOT"
CP=15100
SP=15104

echo "== build"
(cd mirrorctl && cargo build --release --quiet)
M=$ROOT/mirrorctl/target/release/mirrorctl
python3 sw/pump/test/gen_vectors.py "$B/vectors.h" > /dev/null
cc -std=c11 -O2 -Wall -Wextra -Werror -DPUMP_HOST -Isw/pump -I"$B" -o "$B/pumphost" \
	sw/pump/test/pumphost.c sw/pump/fmt.c sw/pump/clk.c sw/pump/util.c sw/pump/inet.c \
	sw/pump/mii.c sw/pump/ctrl.c sw/pump/ts.c sw/pump/s302m.c sw/pump/mux.c sw/pump/rtx.c \
	sw/pump/tss.c sw/pump/synth.c sw/pump/capture.c sw/pump/h264hdr.c sw/pump/rc.c sw/pump/venc.c

FAIL=0
# case name format hz ts_rate seconds loss nack_loss [sigint_after]
case_() {
	name=$1; fmt=$2; hz=$3; rate=$4; sec=$5; loss=$6; nloss=$7; intr=${8:-}
	rm -f "$B/$name.mkv" "$B/$name.ts"
	"$B/pumphost" udp --ctrl-port $CP --loss "$loss" --nack-loss "$nloss" --seed 11 --once \
		2> "$B/$name.board.log" &
	ph=$!
	sleep 0.3
	rc=0
	if [ -n "$intr" ]; then
		"$M" --board 127.0.0.1 --port $CP --bind 127.0.0.1 record "$B/$name.mkv" --port $SP \
			--format "$fmt" --ts "$B/$name.ts" --set ts_rate="$rate" --set synth_fs="$hz" \
			--quiet > "$B/$name.pc.log" 2>&1 &
		mc=$!
		sleep "$intr"
		kill -INT $mc
		wait $mc || rc=$?
	else
		"$M" --board 127.0.0.1 --port $CP --bind 127.0.0.1 record "$B/$name.mkv" --port $SP \
			--format "$fmt" --seconds "$sec" --ts "$B/$name.ts" --set ts_rate="$rate" \
			--set synth_fs="$hz" --quiet > "$B/$name.pc.log" 2>&1 || rc=$?
	fi
	wait $ph || true
	echo "== $name: $fmt, $hz Hz, $rate b/s, loss $loss, NACK loss $nloss${intr:+, SIGINT after ${intr} s} (mirrorctl exit $rc)"
	grep -E '^(stopped|stream|end|rtx|ts|audio|wrote|ffmpeg)' "$B/$name.pc.log" | sed 's/^/  /'
	grep stopped "$B/$name.board.log" | sed 's/^/  board: /'
	min=$(awk "BEGIN { print $sec - 0.5 }")
	if ! python3 sw/pump/test/check_ts.py "$B/$name.ts" --rate "$rate" --min-seconds "$min" \
			--ffmpeg --strict-end > "$B/$name.check_ts.txt"; then
		FAIL=1
	fi
	if grep -E 's302m|Invalid data' "$B/$name.pc.log" > "$B/$name.ffmpeg_err.txt"; then
		sed 's/^/  mirrorctl ffmpeg: /' "$B/$name.ffmpeg_err.txt"
		echo "  mirrorctl's ffmpeg reported decode errors: FAIL"
		FAIL=1
	fi
	grep -E 'synthetic|ffmpeg decode|ffmpeg said|ERROR|RESULT' "$B/$name.check_ts.txt" | sed 's/^/  check_ts: /'
	if ! python3 mirrorctl/tests/check_mkv.py "$B/$name.mkv" "$B/$name.ts" "$hz" \
			> "$B/$name.check_mkv.txt"; then
		FAIL=1
	fi
	sed 's/^/  check_mkv: /' "$B/$name.check_mkv.txt"
	if [ "$rc" != 0 ]; then
		echo "  mirrorctl exit $rc: FAIL"
		FAIL=1
	fi
}

case_ rtx48 rtx 48000 4000000 8 0.02 0.01
case_ rtx44 rtx 44100 40000000 6 0.02 0.01
case_ rtx32 rtx 32000 4000000 5 0.01 0.01
case_ ts48 ts 48000 4000000 5 0 0
case_ ts44 ts 44100 20000000 5 0 0
case_ rtx48int rtx 48000 4000000 3.5 0.02 0.01 4

if [ $FAIL = 0 ]; then echo "mirrorctl loopback: PASS"; else echo "mirrorctl loopback: FAIL"; exit 1; fi
