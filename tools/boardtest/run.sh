#!/usr/bin/env bash
# Mode A board test on the PYNQ-Z1 from this host (JTAG over the board's micro-USB, Ethernet
# straight to the board). See README.md. Usage:
#   ./run.sh [--seconds S] [--bitrate R] [--frames all|half] [--qp-min N] [--pattern]
#            [--in-range auto|full|limited]
#            (defaults: 60 s, 100M, all = 1080p60, qp_min 10 = the board's default)
#   --pattern: show tools/pattern.png full screen on this host (the HDMI source) during the
#   recording (mpv, feh or ffplay; this host's desktop session) and check the recorded colours;
#   --screen N: the display (0, 1, ...) that feeds the board, if this host has more than one
#   --in-range: input range override (pump in_range, FE_CFG[3:2]); auto (default) follows the
#   source's AVI InfoFrame, full / limited force it (a PC sending full-range RGB unlabelled)
# Steps: checks -> load (ps7_init, bitstream, pump) -> wait for the board on the network ->
# status -> record mode A (H.264 + audio) -> check -> ./collect.sh
set -uo pipefail
cd "$(dirname "$0")"
SECS=60; RATE=100M; FRAMES=all; QPMIN=""; PATTERN=0; SCREEN=""; INRANGE=auto
while [[ $# -gt 0 ]]; do case $1 in
	--seconds) SECS=$2; shift 2 ;;
	--bitrate) RATE=$2; shift 2 ;;
	--frames) FRAMES=$2; shift 2 ;;
	--qp-min) QPMIN=$2; shift 2 ;;
	--pattern) PATTERN=1; shift ;;
	--screen) SCREEN=$2; shift 2 ;;
	--in-range) INRANGE=$2; shift 2
		case $INRANGE in auto|full|limited) ;; *) echo "--in-range: auto, full or limited" >&2; exit 2 ;; esac ;;
	*) echo "unknown option $1" >&2; exit 2 ;;
esac; done
mkdir -p out; exec > >(tee -a out/run.log) 2>&1
log() { echo "$(date '+%F %T') $*"; }
SUDO=${SUDO-sudo}
BOARD=192.168.2.254
OCD=($SUDO openocd -f jtag/pynq-z1.cfg -f jtag/ps7_init.tcl -f jtag/regs.tcl -f jtag/spl.tcl -f jtag/modea.tcl)
ocd() { "${OCD[@]}" -c "$1" 2>&1 | grep -a -vE '^(Info|Licensed|For bug|\s+http|Open On)'; return "${PIPESTATUS[0]}"; }

log "=== boardtest $(cat TAG): ${SECS} s at ${RATE}, frames=${FRAMES} (all = every frame of a 60 fps source)"
sha256sum -c --quiet SHA256SUMS || { log "checksum mismatch: package damaged"; exit 1; }
export LD_LIBRARY_PATH=$PWD/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
OFL=($SUDO env LD_LIBRARY_PATH="$LD_LIBRARY_PATH" "$PWD/bin/openFPGALoader")   # bundled, with its libraries in lib/
"${OFL[@]}" --help >/dev/null 2>&1 || { log "the bundled openFPGALoader does not start on this host (lib/)"; exit 1; }
miss=""
for t in openocd ffmpeg ffprobe python3 ping ip; do command -v $t >/dev/null || miss="$miss $t"; done
[[ -z $miss ]] || { log "missing on this host:$miss"; exit 1; }

# --- network: the board is 192.168.2.254/24 (compiled into pump, PLAN.md); this host's 192.168.2.x
# address on that port (192.168.2.100). Nothing on the host is changed.
HOSTIP=$(ip -o -4 addr show | awk '{split($4,a,"/"); if (a[1] ~ /^192\.168\.2\./ && a[1] != "192.168.2.254") {print a[1]; exit}}')
[[ -n $HOSTIP ]] || { log "this host has no 192.168.2.x address (expected 192.168.2.100 on the board's Ethernet port)"; exit 1; }
log "host address for the board: $HOSTIP"
RMEM=$(cat /proc/sys/net/core/rmem_max 2>/dev/null || echo 0)
if (( RMEM < 33554432 )); then
	log "WARNING: net.core.rmem_max is $RMEM: at ${RATE} the socket buffer may overflow (rtx recovers some). To raise it:"
	log "  sudo sysctl -w net.core.rmem_max=33554432"
fi
MC=(bin/mirrorctl --board $BOARD --bind "$HOSTIP")

# --- UART0 log (optional): /dev/ttyUSB1, 115200 8N1
UPID=""
if [[ -e /dev/ttyUSB1 ]]; then
	$SUDO stty -F /dev/ttyUSB1 115200 raw -echo 2>/dev/null && { $SUDO cat /dev/ttyUSB1 > out/uart.log 2>/dev/null & UPID=$!; }
	log "UART0 -> out/uart.log"
fi
cleanup() { [[ -n $UPID ]] && $SUDO kill $UPID 2>/dev/null; [[ -n ${VPID:-} ]] && kill $VPID 2>/dev/null; }
trap cleanup EXIT

# --- load: ps7_init with DDR (PL fenced), the bitstream, then post_config + pump
log "ps7_init (DDR), PL fenced"
ocd "init; modea_pre; shutdown" || { log "ps7_init failed (board in JTAG boot mode, JP4? powered?)"; exit 1; }
log "bitstream bit/mode_a_top.bit"
"${OFL[@]}" -c digilent bit/mode_a_top.bit 2>&1 | tr -d '\000' | tail -3
[[ ${PIPESTATUS[0]} == 0 ]] || { log "openFPGALoader failed"; exit 1; }
log "post_config + pump"
ocd "init; modea_run $PWD/pump/pump.bin; shutdown" || { log "pump load failed"; exit 1; }

# --- wait for the board on the network (PHY autonegotiation takes a few seconds)
up=0
for i in $(seq 1 60); do ping -c1 -W1 -I "$HOSTIP" $BOARD >/dev/null 2>&1 && { up=1; break; }; sleep 1; done
[[ $up == 1 ]] || { log "board does not answer ping at $BOARD (see out/uart.log); collecting"; ./collect.sh; exit 1; }
log "board answers ping"
sleep 3
log "HDMI status words (before)"; ocd "init; hdmi_st 0; shutdown" | tee out/hdmist_before.txt
"${MC[@]}" status > out/status_before.txt 2>&1; cat out/status_before.txt

# --- optional colour pattern on this host's screen (the HDMI source)
VPID=""
if [[ $PATTERN == 1 ]]; then
	[[ -n ${DISPLAY:-}${WAYLAND_DISPLAY:-} ]] || { log "--pattern: no DISPLAY/WAYLAND_DISPLAY: run this from a terminal on the desktop that feeds the board (not over ssh, not with sudo)"; exit 1; }
	if command -v mpv >/dev/null; then
		mpv --fs --ontop --no-osc --no-input-default-bindings --image-display-duration=inf ${SCREEN:+--screen=$SCREEN --fs-screen=$SCREEN} tools/pattern.png > out/viewer.log 2>&1 & VPID=$!
	elif command -v ffplay >/dev/null; then
		ffplay -hide_banner -fs -alwaysontop -loop 0 tools/pattern.png > out/viewer.log 2>&1 & VPID=$!
	elif command -v feh >/dev/null; then
		feh -F tools/pattern.png > out/viewer.log 2>&1 & VPID=$!
	else log "--pattern: no mpv, ffplay or feh on this host (e.g. sudo apt install mpv)"; exit 1; fi
	sleep 2
	kill -0 $VPID 2>/dev/null || { log "--pattern: the viewer exited at once; its output:"; cat out/viewer.log; exit 1; }
	log "pattern shown full screen (pid $VPID${SCREEN:+, screen $SCREEN}); check that the TV shows it"
	sleep 2
fi

# --- record mode A: H.264 + audio from the PL, ${SECS} s
log "recording ${SECS} s: mode=a source=pl bitrate=${RATE} frames=${FRAMES}${QPMIN:+ qp_min=$QPMIN} in_range=${INRANGE}"
"${MC[@]}" record out/rec.mkv --seconds "$SECS" --ts out/rec.ts \
	--set mode=a --set source=pl --set bitrate="$RATE" --set frames="$FRAMES" ${QPMIN:+--set qp_min=$QPMIN} --set in_range="$INRANGE" 2>&1 | tee out/record.log
rc=${PIPESTATUS[0]}
log "mirrorctl record exit $rc"
[[ -n $VPID ]] && kill $VPID 2>/dev/null
"${MC[@]}" status > out/status_after.txt 2>&1; cat out/status_after.txt
log "HDMI status words (after)"; ocd "init; hdmi_st 0; shutdown" | tee out/hdmist_after.txt

# --- checks
if [[ -s out/rec.ts ]]; then
	python3 tools/check_ts.py out/rec.ts --no-synth --video --ffmpeg --allow-gaps --min-seconds $((SECS / 2)) \
		--wav out/rec.wav > out/check.txt 2>&1; log "check_ts exit $?"; tail -20 out/check.txt
	grep -q "^0 PES, 0 samples" out/check.txt && log "NOTE: no audio in the stream: the source sent no HDMI audio (check_ts fails on that alone)"
	ffprobe -hide_banner -show_streams -show_format out/rec.mkv > out/ffprobe.txt 2>&1
	ffprobe -hide_banner -v error -select_streams v -show_entries frame=pts_time,pict_type,pkt_size -of csv=p=0 out/rec.ts > out/frames.csv 2>&1
	log "video frames: $(grep -c . out/frames.csv) ($(awk -F, 'NR==2{a=$1} {b=$1} END{if (b>a) printf "%.2f fps", (NR-1)/(b-a)}' out/frames.csv))"
	for t in 5 $((SECS / 2)) $((SECS - 5)); do
		ffmpeg -hide_banner -loglevel error -y -ss $t -i out/rec.ts -map 0:v -frames:v 1 out/frame_${t}s.png
	done
	ffmpeg -hide_banner -loglevel error -y -i out/rec.ts -t 10 -c copy out/clip10s.ts
	if [[ $PATTERN == 1 ]]; then
		python3 tools/pattern.py check out/rec.ts --at $((SECS / 2)) > out/pattern_check.txt 2>&1
		log "colour check: $(tail -1 out/pattern_check.txt)"
	fi
	grep -oE "fe_in=[a-z]+ fe_in_range=[a-z]+" out/status_after.txt | head -1 | sed 's/^/front end input: /' 
	log "frames: out/frame_*.png; 10 s clip: out/clip10s.ts"
else
	log "no stream recorded (see out/record.log, out/status_after.txt, out/uart.log)"
fi
./collect.sh
