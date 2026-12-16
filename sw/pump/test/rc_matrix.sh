#!/bin/sh
# Rate-control matrix (make pump-test): pumphost --trace closed loop at 20/50/100/240 Mb/s,
# 30 and 60 fps (frames=all), CBR and VBR, on the desktop clip of the first board recording
# and the mixed scenario. Every run must pass --check-cbr (rate per segment, no late AU, no
# overflow, no input drops) and --check-qp-jumps 4 (no QP step beyond RC_QP_STEP outside the
# first IDR period after the start or a scene cut). One line per run; exit 1 on a failure.
# usage: rc_matrix.sh PUMPHOST [OUTDIR]
PH=$1
OUT=${2:-build/pump/rc_matrix}
T=sw/pump/test/data/rc_trace_1080p.txt
MIX=crowd_run:10,static:5,old_town:10,minecraft:10,graphics:5,crowd_run:5
mkdir -p "$OUT"
bad=0
for scen in desktop mix; do
	if [ $scen = desktop ]; then S=desktop:45; else S=$MIX; fi
	for br in 20 50 100 240; do for fps in 30 60; do for rc in cbr vbr; do
		tol=3; [ $rc = vbr ] && tol=6
		f=$OUT/$scen-$br-$fps-$rc.txt
		if "$PH" file - --seconds 45 --trace $T --scenario $S --bitrate ${br}000000 --fps $fps \
		        --rc $rc --check-cbr $tol --check-qp-jumps 4 > "$f" 2>&1; then r=PASS; else r=FAIL; bad=1; fi
		printf '%-7s %3s Mb/s %2s fps %s: %s | %s\n' $scen $br $fps $rc $r \
		    "$(sed -n 's/^rcsim: \(QP [0-9]*\.\.[0-9]* mean [0-9.]*\).*/\1/p; s/^rcsim: QP steps: //p' "$f" | tr '\n' ' ')"
	done; done; done
done
[ $bad = 0 ] && echo "rc_matrix: all PASS" || { echo "rc_matrix: FAIL (logs in $OUT)"; exit 1; }
