#!/bin/sh
# mirrorctl with H.264 video (Phase 7), end to end over 127.0.0.1, without the board:
# ffmpeg makes small synthetic TS files like the board's mode A stream (H.264 Baseline on PID
# 0x100 with the random-access indicator on IDRs, SPS/PPS before each IDR, IDR every 10
# frames; SMPTE 302M 24-bit audio on PID 0x101 from a seeded noise source; PMT on 0x1000),
# tests/fakeboard.py answers the control protocol and streams one (ts or rtx, NACKs
# honoured), `mirrorctl record` records it, tests/check_video.py checks the MKV:
#   copy: H.264 bit-exact (NAL units and decoded frame MD5s), starts with SPS + IDR, audio
#   sample-exact, A/V offset kept, Matroska Colour range/BT.709 tags right;
#   x265: HEVC with the same range/BT.709 in its VUI and the container, full-range luma kept.
# Cases:
#   copy_ts_midgop    ts, the stream joined mid-GOP: the file must start at the next IDR
#   copy_rtx_1080     1920x1080, rtx with 12 datagrams lost and recovered by NACK
#   copy_limited      a limited-range source: tagged tv
#   x265_crf          --video x265 --crf 28 --preset ultrafast
#   (squeezed         x265_crf.mkv with its luma squeezed to limited levels, still tagged
#                     full: check_video.py must FAIL, i.e. it catches level conversions)
#   x265_later        --video x265 --bitrate 2M --later: copy now, then the written script
#   x265_switch       x265 forced to fall behind (test trigger): automatic switch to copy at
#                     the next IDR, then the written join script; every frame once
#   x265_switch_broken  the same split at a non-IDR (test option): the check must FAIL
#   view              record --view with a stand-in player (gets a decodable TS), and view
#   broken            ts with one video TS packet removed: mirrorctl must report the CC
#                     error (exit 3) and check_video.py must FAIL (the test catches damage)
# Usage (from anywhere): mirrorctl/tests/loopback_video.sh [BUILD_DIR]   (default
# build/mirrorctl-video). Needs ffmpeg with libx264 (to make the sources) and libx265.
set -e
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
B=${1:-$ROOT/build/mirrorctl-video}
mkdir -p "$B"
B=$(cd "$B" && pwd)
cd "$ROOT"
T=mirrorctl/tests
CP=15300
SP=15304
NICE="nice -n 19"

echo "== build"
(cd mirrorctl && $NICE cargo build --release --quiet)
M=$ROOT/mirrorctl/target/release/mirrorctl

# src NAME SIZE SECONDS RANGE(pc|tv)
src() {
	if [ "$4" = pc ]; then pf=yuvj420p; fr=on; else pf=yuv420p; fr=off; fi
	$NICE ffmpeg -hide_banner -loglevel error -y \
		-f lavfi -i "testsrc2=size=$2:rate=30:duration=$3" \
		-f lavfi -i "anoisesrc=seed=7:amplitude=0.5:sample_rate=48000:duration=$3" \
		-c:v libx264 -profile:v baseline -preset ultrafast -pix_fmt $pf \
		-x264-params "keyint=10:min-keyint=10:scenecut=0:repeat-headers=1:fullrange=$fr:colorprim=bt709:transfer=bt709:colormatrix=bt709" \
		-ac 2 -c:a s302m -sample_fmt s32 -bits_per_raw_sample:a 24 -strict -2 \
		-f mpegts -mpegts_pmt_start_pid 0x1000 -mpegts_start_pid 0x100 "$B/$1.ts"
}
echo "== sources"
src full 640x360 3 pc
src lim 640x360 2 tv
src hd 1920x1080 1.5 pc
ls -l "$B"/full.ts "$B"/lim.ts "$B"/hd.ts | awk '{ print "  " $5 " " $NF }'

FAIL=0
# rec NAME SRC FORMAT "FAKEBOARD OPTS" "MIRRORCTL RECORD OPTS": runs one recording
rec() {
	name=$1; s=$2; fmt=$3
	rm -f "$B/$name".mkv "$B/$name".src.mkv "$B/$name".transcode.sh "$B/$name".part*.mkv "$B/$name".join.sh
	# shellcheck disable=SC2086
	$NICE python3 $T/fakeboard.py "$B/$s.ts" --ctrl-port $CP $4 > "$B/$name.board.log" 2>&1 &
	fb=$!
	sleep 0.3
	rc=0
	# shellcheck disable=SC2086
	$NICE "$M" --board 127.0.0.1 --port $CP --bind 127.0.0.1 record "$B/$name.mkv" --port $SP \
		--format "$fmt" --idle 1 --quiet $5 > "$B/$name.pc.log" 2>&1 || rc=$?
	wait $fb || true
	echo "== $name: $s.ts, $fmt, board [$4], record [$5] (mirrorctl exit $rc)"
	grep -E '^(stopped|stream|end|rtx|audio|video|wrote|ffmpeg|view)' "$B/$name.pc.log" | sed 's/^/  /'
	sed 's/^/  /' "$B/$name.board.log"
	if grep -E '[Ee]rror|nvalid|orrupt|FAIL' "$B/$name.pc.log" | grep -v -e 'CC errors' -e '^video:' > "$B/$name.ffmpeg_err.txt"; then
		sed 's/^/  mirrorctl log: /' "$B/$name.ffmpeg_err.txt"
		if [ "$name" != broken ]; then
			echo "  errors in mirrorctl's (or its ffmpeg's) messages: FAIL"
			FAIL=1
		fi
	fi
}
# check NAME MKV REC_EXIT_WANTED CHECK_VIDEO_ARGS
check() {
	if [ "$rc" != "$3" ]; then
		echo "  mirrorctl exit $rc, want $3: FAIL"
		FAIL=1
	fi
	# shellcheck disable=SC2086
	if ! $NICE python3 $T/check_video.py "$2" "$B/$s.ts" $4 > "$B/$1.check.txt" 2>&1; then
		FAIL=1
	fi
	sed 's/^/  check_video: /' "$B/$1.check.txt"
}

rec copy_ts_midgop full ts "--skip-packets 1500" ""
check copy_ts_midgop "$B/copy_ts_midgop.mkv" 0 "--range pc --min-frames 60"

rec copy_rtx_1080 hd rtx "--mbps 40 --drop-dgrams 3,4,5,100,101,500,777,1200,1201,1202,1500,1600" "--audio-rate 48000"
check copy_rtx_1080 "$B/copy_rtx_1080.mkv" 0 "--range pc --min-frames 40"
if ! grep -q 'recovered 12, UNRECOVERED 0' "$B/copy_rtx_1080.pc.log"; then
	echo "  want 12 datagrams recovered: FAIL"
	FAIL=1
fi

rec copy_limited lim ts "" ""
check copy_limited "$B/copy_limited.mkv" 0 "--range tv --min-frames 50"

rec x265_crf full rtx "" "--video x265 --crf 28 --preset ultrafast --audio-rate 48000"
check x265_crf "$B/x265_crf.mkv" 0 "--range pc --x265 --min-frames 80 --psnr 35"

# the checker must catch a level conversion: x265_crf.mkv squeezed to limited levels but
# still tagged full range
$NICE ffmpeg -hide_banner -loglevel error -y -i "$B/x265_crf.mkv" -map 0 -c:a copy \
	-vf "lutyuv=y=16+val*219/255" -c:v libx265 -preset ultrafast -crf 28 -x265-params log-level=error \
	-color_range pc -color_primaries bt709 -color_trc bt709 -colorspace bt709 "$B/squeezed.mkv"
if $NICE python3 $T/check_video.py "$B/squeezed.mkv" "$B/full.ts" --range pc --x265 --psnr 35 \
		> "$B/squeezed.check.txt" 2>&1; then
	echo "  check_video.py passed a level-converted x265 file: FAIL"
	FAIL=1
else
	grep -E 'luma|RESULT' "$B/squeezed.check.txt" | sed 's/^/  squeezed (expected to fail): /'
fi

rec x265_later full rtx "" "--video x265 --bitrate 2M --preset ultrafast --later --x265-params log-level=error"
check x265_later_copy "$B/x265_later.src.mkv" 0 "--range pc --min-frames 80"
if [ -x "$B/x265_later.transcode.sh" ]; then
	sed 's/^/  script: /' "$B/x265_later.transcode.sh"
	$NICE "$B/x265_later.transcode.sh" > "$B/x265_later.transcode.log" 2>&1 || rc=$?
	grep -v '^frame=' "$B/x265_later.transcode.log" | tr '\r' '\n' | grep -v '^frame=' | grep . | sed 's/^/  transcode: /' || true
	check x265_later "$B/x265_later.mkv" 0 "--range pc --x265 --min-frames 80 --psnr 35"
else
	echo "  no --later script written: FAIL"
	FAIL=1
fi

# automatic x265 -> copy switch, forced after 25 frames (test trigger): the switch waits for
# the IDR at frame 30; part1 = x265 frames 0-29, part2 = bit-exact copy from frame 30; the
# written join script transcodes part2 and joins: all 89 frames once, in order, continuous
# PTS, audio sample-exact, colour tags kept
rec x265_switch full rtx "" "--video x265 --crf 24 --preset ultrafast --x265-params log-level=error --audio-rate 48000 --test-switch-after-frames 25"
if grep -q 'switched to copy after 30 x265 frames' "$B/x265_switch.pc.log"; then
	echo "  switched at the IDR of frame 30: ok"
else
	echo "  no switch at frame 30: FAIL"
	FAIL=1
fi
check x265_switch_part2 "$B/x265_switch.part2.src.mkv" 0 "--range pc --min-frames 55"
if [ -x "$B/x265_switch.join.sh" ]; then
	sed 's/^/  script: /' "$B/x265_switch.join.sh"
	rm -f "$B/x265_switch.part2.mkv" "$B/x265_switch.mkv"
	$NICE "$B/x265_switch.join.sh" > "$B/x265_switch.join.log" 2>&1 || echo "  join script failed: FAIL"
	tr '\r' '\n' < "$B/x265_switch.join.log" | grep -E '^(wrote|duration|ffmpeg FAILED)' | sed 's/^/  join: /'
	check x265_switch "$B/x265_switch.mkv" 0 "--range pc --x265 --psnr 35 --all-frames 89"
else
	echo "  no join script written: FAIL"
	FAIL=1
fi

# broken on purpose: the same, but split at the next frame whether IDR or not (frame 26, a
# P frame): the copy part can't start there, so the joined file must FAIL the check
rec x265_switch_broken full rtx "" "--video x265 --crf 24 --preset ultrafast --x265-params log-level=error --audio-rate 48000 --test-switch-after-frames 25 --test-split-anywhere"
rm -f "$B/x265_switch_broken.part2.mkv" "$B/x265_switch_broken.mkv"
$NICE "$B/x265_switch_broken.join.sh" > "$B/x265_switch_broken.join.log" 2>&1 || true
if [ -f "$B/x265_switch_broken.mkv" ] && $NICE python3 $T/check_video.py "$B/x265_switch_broken.mkv" "$B/full.ts" \
		--range pc --x265 --psnr 35 --all-frames 89 > "$B/x265_switch_broken.check.txt" 2>&1; then
	sed 's/^/  check_video: /' "$B/x265_switch_broken.check.txt"
	echo "  check_video.py passed a join split at a non-IDR: FAIL"
	FAIL=1
else
	grep -E 'all frames|ERROR|RESULT' "$B/x265_switch_broken.check.txt" | sed 's/^/  check_video (expected to fail): /'
	echo "  the bad split was detected: ok"
fi

# view: a stand-in player that saves what it gets (args as for ffplay are ignored)
cat > "$B/fakeplayer" <<EOF
#!/bin/sh
exec cat > "$B/player.ts"
EOF
chmod +x "$B/fakeplayer"
rm -f "$B/player.ts"
rec view_record full ts "--mbps 10" "--view --player $B/fakeplayer --audio-rate 48000"
check view_record "$B/view_record.mkv" 0 "--range pc --min-frames 80"
if ffprobe -v error -show_entries stream=codec_name -of csv=p=0 "$B/player.ts" 2>/dev/null | tr '\n' ' ' | grep -q 'h264 s302m'; then
	echo "  player got $(wc -c < "$B/player.ts") bytes of TS with h264 + s302m: ok"
else
	echo "  the player got no usable TS: FAIL"
	FAIL=1
fi
rm -f "$B/player.ts"
$NICE python3 $T/fakeboard.py "$B/full.ts" --ctrl-port $CP --mbps 10 > "$B/view.board.log" 2>&1 &
fb=$!
sleep 0.3
rc=0
$NICE "$M" --board 127.0.0.1 --port $CP --bind 127.0.0.1 view --port $SP --format rtx --idle 1 \
	--audio-rate 48000 --player "$B/fakeplayer" --quiet > "$B/view.pc.log" 2>&1 || rc=$?
wait $fb || true
echo "== view: rtx, stand-in player (mirrorctl exit $rc)"
grep -E '^(stopped|view)' "$B/view.pc.log" | sed 's/^/  /'
if [ "$rc" = 0 ] && cmp -s "$B/player.ts" "$B/full.ts"; then
	echo "  the player got the source TS byte for byte (bar the last PES): ok"
elif [ "$rc" = 0 ] && [ "$(wc -c < "$B/player.ts")" -gt 1500000 ]; then
	echo "  player got $(wc -c < "$B/player.ts") bytes: ok"
else
	echo "  view failed: FAIL"
	FAIL=1
fi

# the broken variant: one video packet (not a PES start) in the middle removed
K=$(python3 -c "
d = open('$B/full.ts', 'rb').read()
for i in range(4000, len(d) // 188):
    p = d[i * 188:i * 188 + 188]
    if ((p[1] & 0x1f) << 8 | p[2]) == 0x100 and not p[1] & 0x40:
        print(i); break")
rec broken full ts "--drop-ts-packet $K" ""
if [ "$rc" = 3 ] && grep -q 'PID 0x0100: 1' "$B/broken.pc.log"; then
	echo "  mirrorctl reported the CC error on the video PID and exit 3: ok"
else
	echo "  mirrorctl did not report the lost packet (exit $rc): FAIL"
	FAIL=1
fi
if $NICE python3 $T/check_video.py "$B/broken.mkv" "$B/full.ts" --range pc > "$B/broken.check.txt" 2>&1; then
	sed 's/^/  check_video: /' "$B/broken.check.txt"
	echo "  check_video.py passed a damaged recording: FAIL"
	FAIL=1
else
	grep -E 'h264|decoded|ERROR|RESULT' "$B/broken.check.txt" | sed 's/^/  check_video (expected to fail): /'
	echo "  the damage was detected: ok"
fi

if [ $FAIL = 0 ]; then echo "mirrorctl video loopback: PASS"; else echo "mirrorctl video loopback: FAIL"; exit 1; fi
