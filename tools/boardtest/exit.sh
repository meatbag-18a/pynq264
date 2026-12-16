#!/usr/bin/env bash
# Phase 7 exit runs (docs/phases/07-h264-1080p30.md "Exit criteria", PLAN.md §13 2026-12-15), one after
# the other with prompts, from a terminal on the desktop that feeds the board (the HDMI source):
#   1 colour      --pattern, in_range=full: the recorded test pattern must match "correct"
#   2 desktop     CBR on desktop content (move windows, scroll, type)
#   3 film        CBR on a film (full screen)
#   4 game        CBR on a game (or any fast-moving content); skippable
#   5 x265_crf    mirrorctl --video x265 --crf 18 (film), 30 s
#   6 x265_rate   mirrorctl --video x265 --bitrate 20M (film), 30 s
#   7 avsync      the sync clip (flash + beep every second) for 60 min, A/V offset over the hour
# All at 1080p30 (frames=half, the Phase 7 target), 20 Mb/s CBR, in_range=full (this PC sends
# full-range RGB unlabelled; 07-results "Colour"). The board is loaded once, by step 1.
#   ./exit.sh                    all steps
#   ./exit.sh --from 5           resume at step 5 (the board must still be running from before)
#   ./exit.sh --only 7           one step (loads the board unless --no-load)
#   ./exit.sh --avsync-min 10    a shorter A/V-sync step (default 60 minutes)
# Results: out_<step>/ per step, exit_summary.txt, and results-<tag>.tgz (no full recordings).
set -uo pipefail
cd "$(dirname "$0")"
FROM=1; ONLY=""; AVMIN=60; LOADFLAG=""
while [[ $# -gt 0 ]]; do case $1 in
	--from) FROM=$2; shift 2 ;;
	--only) ONLY=$2; shift 2 ;;
	--avsync-min) AVMIN=$2; shift 2 ;;
	--no-load) LOADFLAG=--no-load; shift ;;
	*) echo "unknown option $1" >&2; exit 2 ;;
esac; done
COMMON=(--frames half --bitrate 20M --in-range full --no-collect)
NAMES=(_ colour desktop film game x265_crf x265_rate avsync)

free_gb=$(df -BG --output=avail . | tail -1 | tr -dc 0-9)
need=$(( AVMIN * 20 * 60 * 2 / 8 / 1000 + 5 ))     # TS + MKV at 20 Mb/s, plus the short steps
(( free_gb >= need )) || { echo "only ${free_gb} GB free here; the A/V-sync step alone needs ~${need} GB"; exit 1; }

ask() {   # ask "prompt": Enter = go, s = skip, q = quit
	local a; echo; read -r -p "$1 [Enter = start, s = skip, q = quit] " a
	case $a in q) exit 0 ;; s) return 1 ;; *) return 0 ;; esac
}
run() {   # run N extra-args...: one step, loads the board on the first step that runs
	local n=$1; shift
	local load=--no-load; [[ $n == "${FIRST}" && -z $LOADFLAG ]] && load=""
	./run.sh --out "out_${NAMES[$n]}" $load "${COMMON[@]}" "$@" || echo "step $n (${NAMES[$n]}) exited with an error"
}
FIRST=$FROM; [[ -n $ONLY ]] && FIRST=$ONLY
want() { [[ -n $ONLY ]] && [[ $1 == "$ONLY" ]] && return 0; [[ -z $ONLY && $1 -ge $FROM ]]; }

if want 1; then
	[[ $FIRST == 1 && -z $LOADFLAG ]] && echo "Step 1 loads the board (sudo for JTAG), then shows the colour pattern full screen here."
	ask "Step 1: colour pattern, 20 s" && run 1 --pattern --seconds 20
fi
want 2 && ask "Step 2: CBR on desktop content, 60 s. Work on the desktop (move windows, scroll, type) during it." && run 2 --seconds 60
want 3 && ask "Step 3: CBR on a film, 60 s. Start a film full screen, then press Enter." && run 3 --seconds 60
want 4 && ask "Step 4: CBR on a game or other fast motion, 60 s. Start it, then press Enter." && run 4 --seconds 60
want 5 && ask "Step 5: x265 at CRF 18, 30 s. Keep the film playing." && run 5 --seconds 30 --x265-crf 18
want 6 && ask "Step 6: x265 at 20 Mb/s, 30 s. Keep the film playing." && run 6 --seconds 30 --x265-bitrate 20M
want 7 && ask "Step 7: A/V sync, ${AVMIN} min: the sync clip plays full screen WITH SOUND (unmute; the board needs HDMI audio). Stop the film first." \
	&& run 7 --sync --seconds $((AVMIN * 60))

{
	echo "Phase 7 exit runs, $(cat TAG), $(date '+%F %T')"
	for n in 1 2 3 4 5 6 7; do
		d=out_${NAMES[$n]}; [[ -d $d ]] || continue
		echo; echo "== step $n ${NAMES[$n]}"
		grep -hE "check_ts exit|colour check|wire rate per second|video frames|x265 recording|NOTE|RESULT|audio - video offset|flashes|offsets outside|front end input|rate control" "$d/run.log" "$d/avsync.txt" 2>/dev/null | sed 's/^[0-9-]* [0-9:]* //'
		grep -hE "^stream:|^rtx:" "$d/record.log" 2>/dev/null | cut -c1-200
	done
} | tee exit_summary.txt
D=$(ls -d out_* 2>/dev/null)
tar czf "results-$(cat TAG).tgz" --exclude='rec.mkv' --exclude='rec.ts' --exclude='rec.wav' --exclude='rec.src.mkv' $D exit_summary.txt TAG
ls -l "results-$(cat TAG).tgz"
