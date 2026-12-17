#!/bin/bash
# check.sh <plan> [cp26_dsp|cp25_dsp]: nextpnr up to region matching (prePlace), stopped before HeAP. Writes build/floorplan/chk_<plan>_<netlist>/
cd /home/user/projects/fpga-video-mirror
P=$1; N=${2:-cp26_dsp}; O=build/floorplan/chk_${P}_$N; mkdir -p $O
[ -f build/floorplan/clock.xdc ] || cp build/handoff/cp25/inputs/clock.xdc build/floorplan/clock.xdc  # cp25 P0 clocks
ARGS=$(python3 rtl/h264/eval/floorplan/plan.py --args-all $P)   # the capture regions too (D93f has its own)
source pynq/env.sh >/dev/null 2>&1
BIN=${BIN:-build/nextpnr-cp25/obj/nextpnr-himbaechel}; DB=${DB:-build/chipdb/chipdb-xc7z020clg400-1-dspsdf.bin}   # cp35+: BIN=build/nextpnr-cp35/obj/nextpnr-himbaechel DB=...-dspsdf-bufr.bin
exec build/heavy.sh bash -c '
while [ $(awk "/MemAvailable/{print int(\$2/1024)}" /proc/meminfo) -lt 2048 ]; do timeout 30 tail -f /dev/null; done
rm -f '$O'/labels.tsv
nice -n 19 '"$BIN"' --json build/areafix/'$N'/top.json \
  --chipdb '"$DB"' --device xc7z020clg400-1 --seed 1 \
  -o xdc=build/floorplan/clock.xdc --freq 90.91 --placer-heap-beta 0.5 -o heap-patience=15 \
  '"$ARGS"' -o lut-density=0.72 -o carry-trim=on \
  --timing-allow-fail -o region-labels='$O'/labels.tsv --no-route > '$O'/pnr.log 2>&1 &
pid=$!; last=-1; same=0
while kill -0 $pid 2>/dev/null; do
  timeout 2 tail -f /dev/null
  if [ -s '$O'/labels.tsv ]; then s=$(stat -c %s '$O'/labels.tsv); if [ "$s" = "$last" ]; then same=$((same+1)); else same=0; fi; last=$s
    if [ $same -ge 2 ]; then kill $pid; echo "stopped after region matching" >> '$O'/pnr.log; break; fi; fi
done
wait $pid; echo "exit $?" >> '$O'/pnr.log'
