#!/usr/bin/env bash
# s2_xform equivalence across the s2_qarb extraction (gold = before, gate = after).
#   ./run.sh                 checksums, then cut.ys (sanity, ~1 min), cut_broken.ys
#                            (negative control, ~1 min), then full.ys
#   CHECKS=full ./run.sh     only full.ys (CHECKS="cut cut_broken full" is the default)
# A check named *_broken compares against the deliberately broken gate
# (S2_BROKEN_ARB) and is expected to FAIL; it counts as OK when it does.
#   TIMEOUT=8h               per-check limit for coreutils timeout (default 12h)
#   NICE=10                  nice level (default 10)
#   STATUS_MIN=5             minutes between progress lines (default 5)
# Per check: out/<check>/equiv.log (full yosys log) and out/<check>/RESULT.
# Summary: RESULTS. Exit status 0 only if every check gave its expected result.
set -uo pipefail
cd "$(dirname "$0")"
PKG=$PWD
export LD_LIBRARY_PATH=$PKG/bin/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
Y=$PKG/bin/yosys
CHECKS=${CHECKS:-cut cut_broken full}; TIMEOUT=${TIMEOUT:-12h}; NICE=${NICE:-10}; STATUS_MIN=${STATUS_MIN:-5}
log() { echo "$(date -Is) $*" | tee -a "$PKG/run.log"; }

sha256sum --quiet -c SHA256SUMS || { echo "checksum mismatch: package damaged" >&2; exit 1; }
"$Y" -V >/dev/null 2>&1 || { echo "bin/yosys does not start (glibc < 2.38 or libstdc++ too old? see README)" >&2; exit 1; }
log "package $(cat TAG); $("$Y" -V); checks: $CHECKS; timeout $TIMEOUT; nice $NICE"

fail=0
for c in $CHECKS; do
	[[ -f scripts/$c.ys ]] || { log "$c: no scripts/$c.ys"; fail=1; continue; }
	W=$PKG/out/$c
	rm -rf "${W:?}"; mkdir -p "$W"; cp -a src/gold src/gate "$W/"
	log "$c: start"
	t0=$SECONDS
	( cd "$W" && exec timeout "$TIMEOUT" nice -n "$NICE" "$Y" -q -l equiv.log "$PKG/scripts/$c.ys" ) \
		> "$W/stdout.txt" 2>&1 &
	tp=$!; hwm=0; next=$((SECONDS + 60 * STATUS_MIN))
	while kill -0 "$tp" 2>/dev/null; do
		sleep 2
		# $tp is timeout (the subshell exec'd it); its child is nice, exec'd into yosys
		yp=$(pgrep -n -P "$tp" 2>/dev/null) || true
		[[ -n ${yp:-} && -r /proc/$yp/status ]] && \
			h=$(awk '/^VmHWM/{print int($2/1024)}' "/proc/$yp/status" 2>/dev/null) && \
			[[ -n $h && $h -gt $hwm ]] && hwm=$h
		if (( SECONDS >= next )); then
			next=$((SECONDS + 60 * STATUS_MIN))
			pass=$(grep -E '^[0-9]+\. Executing' "$W/equiv.log" 2>/dev/null | tail -1)
			tot=$(grep -E 'Found [0-9]+ unproven \$equiv cells' "$W/equiv.log" 2>/dev/null | tail -1)
			n=$(grep -c 'Trying to prove' "$W/equiv.log" 2>/dev/null)
			log "$c: $(( (SECONDS - t0) / 60 )) min, peak ${hwm} MB; ${pass:-starting}; ${tot:+$tot; }cells tried so far: ${n:-0}"
		fi
	done
	wait "$tp"; rc=$?; dt=$((SECONDS - t0))
	st=$(grep -E 'Of those cells' "$W/equiv.log" 2>/dev/null | tail -1 | sed 's/^ *//')
	if (( rc == 124 )); then r=TIMEOUT
	elif (( rc == 0 )) && grep -q 'Equivalence successfully proven' "$W/equiv.log"; then r=PASS
	elif grep -qE 'ERROR: Found [0-9]+ unproven' "$W/equiv.log" "$W/stdout.txt"; then r=FAIL
	else r="ERROR(rc=$rc)"; fi
	echo "$c $r ${dt}s peak_rss_mb=$hwm ${st}" | tee "$W/RESULT" >> "$PKG/RESULTS"
	log "$c: $r after ${dt}s, peak ${hwm} MB; ${st:-no equiv_status line}"
	if [[ $c == *_broken ]]; then [[ $r == FAIL ]] || fail=1; else [[ $r == PASS ]] || fail=1; fi
done
log "done; $( ((fail)) && echo 'NOT all as expected' || echo 'all as expected'). Send back RESULTS, run.log and out/*/equiv.log (gzip)."
exit "$fail"
