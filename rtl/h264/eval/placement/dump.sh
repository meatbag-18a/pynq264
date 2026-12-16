#!/usr/bin/env bash
# dump.sh <package dir> <placed.json> <out prefix>: the bels of a placement, for -o place-from and edit.py.
#   <out>.place  cell<TAB>tile<TAB>bel index   (what -o place-from reads)
#   <out>.bels   cell<TAB>X<x>Y<y>/<site>.<bel> (the same cells by bel name, from the JSON)
# A reload run (--no-pack --no-place --no-route) under gdb, stopped in write_json_file, where the bels are bound;
# needs the package's binary with debug info (host packages keep it). ~2 min, ~1.5 GB: under the heavy lock.
set -euo pipefail
PKG=$(realpath "$1"); PJ=$(realpath "$2"); OUT=$(realpath -m "$3"); H=$(dirname "$(realpath "$0")")
mkdir -p "$(dirname "$OUT")"
awk -f "$H/cells.awk" "$PJ" | sed 's/\\\\/\\/g' > "$OUT.bels"
cat > "$OUT.gdb" <<G
set pagination off
break jsonwrite.cc:240
run
source $H/dump_place_gdb.py
kill
quit
G
cd "$PKG"
DUMP_OUT="$OUT.place" TMPDIR=$(dirname "$OUT") flock "$H/../../../../build/todo_heavy.lock" nice -n 19 \
	gdb -batch -x "$OUT.gdb" --args bin/nextpnr-himbaechel --json "$PJ" --chipdb chipdb/chipdb-xc7z020clg400-1.bin \
	--device xc7z020clg400-1 -o xdc=inputs/clock.xdc --freq 90.91 --no-pack --no-place --no-route --timing-allow-fail \
	--write "$OUT.dummy.json" > "$OUT.gdb.log" 2>&1 || true
rm -f "$OUT.dummy.json"
grep -q "cells placed" "$OUT.gdb.log" || { echo "dump.sh: no dump, see $OUT.gdb.log" >&2; exit 1; }
grep "cells placed" "$OUT.gdb.log"; wc -l < "$OUT.bels" | sed 's/^/bels (from the JSON): /'
