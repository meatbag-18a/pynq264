#!/bin/sh
# UDP loopback test of pump's stream side (make pump-test): pumphost (the board code built
# for the host) on 127.0.0.1, the PC tools against it, with injected loss.
#   rtx, 1 % of datagrams and 1 % of NACKs lost, 4 Mb/s: the file must be complete
#   rtx, 2 % lost, 40 Mb/s of TS: complete
#   ts,  1 % lost: plain TS, the audio decodes with gaps (no retransmission)
#   mode A (H.264 from the encoder model, test/data/core_320x192_q32.264), rtx, 1 % lost:
#     complete, the video decodes bit-exact
# Usage: loopback.sh BUILD_DIR
set -e
B=${1:-build/pump}
T=$(dirname "$0")
CP=15000
SP=15004
run() {   # name loss nack_loss format seconds check-args... (set pairs come from $SET)
	name=$1; loss=$2; nloss=$3; fmt=$4; sec=$5; shift 5
	"$B/pumphost" udp --ctrl-port $CP --loss "$loss" --nack-loss "$nloss" --seed 7 --once $HOSTOPT \
		2> "$B/lb_$name.board.log" &
	pid=$!
	sleep 0.3
	python3 tools/pumpctl.py --board 127.0.0.1 --ctrl-port $CP run --format "$fmt" \
		--port $SP --seconds "$sec" --out "$B/lb_$name.ts" --set $SET > "$B/lb_$name.pc.log" || rc=$?
	wait $pid || true
	echo "loopback $name: $(grep -E '^(rtx|ts):' "$B/lb_$name.pc.log")"
	sed 's/^/  board: /' "$B/lb_$name.board.log" | grep stopped || true
	python3 "$T/check_ts.py" "$B/lb_$name.ts" "$@" | sed 's/^/  /'
	if [ "${rc:-0}" != 0 ] || ! python3 "$T/check_ts.py" "$B/lb_$name.ts" "$@" > /dev/null; then
		echo "loopback $name: FAIL"; exit 1
	fi
}
SET="ts_rate=4000000 synth_fs=48000"
run rtx1 0.01 0.01 rtx 8 --rate 4000000 --min-seconds 7.5 --ffmpeg
SET="ts_rate=40000000 synth_fs=44100"
run rtx2 0.02 0.0 rtx 6 --rate 40000000 --min-seconds 5.5
SET="ts_rate=4000000 synth_fs=48000"
run ts1 0.01 0.0 ts 6 --allow-gaps --min-seconds 4
HOSTOPT="--video $T/data/core_320x192_q32.264 --width 320 --height 180"
SET="mode=a bitrate=2000000 synth_fs=48000"
run va1 0.01 0.01 rtx 6 --rate 5535478 --min-seconds 5 --ffmpeg --video \
	--video-md5 "$T/data/core_320x192_q32.md5" --min-video-frames 150
echo "loopback: PASS"
