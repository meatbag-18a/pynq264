#!/bin/bash
# index.sh [placed.json] [out.pkl]: stream a placed JSON into a pickle (congestion/pnr_index.py), alone under the
# heavy-job lock and only with >= 2 GB available (VM rules). Defaults: cp25 P0 -> build/floorplan/p0.pkl.
cd /home/user/projects/fpga-video-mirror
J=${1:-build/results-cp25-0833/out/P0/placed.json}; O=${2:-build/floorplan/p0.pkl}; mkdir -p "$(dirname "$O")"
exec flock build/todo_heavy.lock bash -c '
while [ $(awk "/MemAvailable/{print int(\$2/1024)}" /proc/meminfo) -lt 2048 ]; do timeout 30 tail -f /dev/null; done
nice -n 19 python3 rtl/h264/eval/congestion/pnr_index.py '"$J"' '"$O"
