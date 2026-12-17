#!/usr/bin/env bash
# Closure plan steps 1 and 2 (docs/phases/06b-results.md, Run 4 diagnosis).
#   FLOW=reload (default): place once in window P (or the package ships
#                      out/P/placed.json), then route every variant from it
#                      (--no-pack --no-place). Needs a binary from fork 68242b5 on,
#                      which builds the measured delay matrix on a reloaded design:
#                      after router iteration 1 the core alone then has 72,066
#                      overused wires against the full flow's 72,014, the combined
#                      design 86,367 against 86,849. The openXC7 binary skips the
#                      matrix (98.7k instead of 72.0k), and the fork binaries before
#                      68242b5 refuse a reloaded design: use FLOW=full with those.
#   FLOW=full:         every variant runs the whole flow (pack, place, route)
#                      in its own window. Same netlist, seed and binary, so the
#                      same placement (checked against EXPECT per variant). Window
#                      P also places once and writes placed.json for LUT density.
#                      Needed for a variant with its own placer args or clock.
#                      A variant's optional 7th column names the placement it routes
#                      (out/<name>/placed.json, default P), for packages that ship several.
#   A package can set its own defaults: file FLOW (full|reload), file SKIP_PLACE (the
#   package ships out/P/placed.json, see make_package.sh PLACED=). The environment wins.
#   Packages made before this default changed carry their own run.sh and are unaffected.
#   window ctl:        the controller (starts P, then the variants, PARALLEL at a time)
# Everything runs in a detached GNU screen session named cp-<tag>:
#   ./run.sh                     start (prints how to attach)
#   screen -r cp-<tag>           watch; Ctrl-a " lists windows, Ctrl-a d detaches
#   VARIANTS="A B" ./run.sh      a subset;  PARALLEL=n concurrent jobs (placements and routers;
#                                default: the package's PARALLEL file, else from cores and RAM)
#   SKIP_PLACE=1 ./run.sh        reuse an existing out/P/placed.json
#   NO_SCREEN=1 ./run.sh         no screen: everything in the background, logs only
#   STALL_MIN=n                  kill a job whose log has not grown for n minutes while packing/placing
#                                (default: the package's STALL_MIN file, else 25);
#                                STALL_ROUTE_MIN (default 180) once routing
# A variant with stop rule "place" is a placement-only job whatever FLOW says (pack and
# place with its own placer args, --no-route, out/<v>/placed.json). When it ends, run.log gets its post-placement
# Fmax per clock, against the package's GATES file ("<clock name part> <MHz>" per line)
# where it has one, and the LUT positions occupied. With only such variants there is no job P.
# When run.log says "all jobs done": ./collect.sh -> results-<tag>.tgz (the one file to bring back)
set -uo pipefail
cd "$(dirname "$0")"
TAG=$(cat TAG); SES=cp-$TAG; export NICE=${NICE:-10}
export FLOW=${FLOW:-$(cat FLOW 2>/dev/null || echo reload)}
export SKIP_PLACE=${SKIP_PLACE-$(cat SKIP_PLACE 2>/dev/null)}
export LD_LIBRARY_PATH=$PWD/bin/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
NP=$PWD/bin/nextpnr-himbaechel
period() { awk '/create_clock/{for(i=1;i<=NF;i++) if($i=="-period") print $(i+1)}' "$1"; }
# --freq: the FREQ file if the package has one (designs with several XDC clocks, where
# --freq times the clocks the XDC does not, e.g. FCLK0), else the XDC's single create_clock.
if [[ -f FREQ ]]; then FREQ=$(cat FREQ)
else FREQ=$(awk -v p="$(period inputs/clock.xdc)" 'BEGIN{printf "%.3f", 1000/p}'); fi
DEV=(--chipdb chipdb/chipdb-xc7z020clg400-1.bin --device xc7z020clg400-1 --seed 1)
log() { echo "$(date -Is) $*" | tee -a run.log; }
use_screen() { [[ -z ${NO_SCREEN:-} ]] && command -v screen >/dev/null; }

# run.log line for router iteration 1 of the job in <dir>: its overused wires, and against
# EXP1 if set: PASS within 2 %, else DIFFERS.
it1_report() {
	log "$(basename "$1"): $(grep -aoE "iter=1 wires=[0-9]+ overused=[0-9]+" "$1/pnr.log" | head -1 | sed -E 's/.*overused=//' | awk -v e="${EXP1:-}" '{
		if (e == "") {print "iteration 1: " $1 " overused wires"; exit}
		d = 100 * ($1 - e) / e; ok = (d <= 2 && d >= -2)
		printf "iteration 1: %d overused wires, expected %d (%+.1f %%): %s\n", $1, e, d, ok ? "PASS" : "DIFFERS"}')"
}

# run nextpnr in the foreground of this window: <dir> <stoprule none|stopN|rule> <args...>
# stopN kills it once iteration N has printed its overuse. EXP1 (set by do_route from the
# variant's 6th column) is the expected overused-wire count after iteration 1.
run_np() {
	local O=$1 rule=$2; shift 2; mkdir -p "$O"; rm -f "$O/exit"
	echo "nextpnr-himbaechel $*" > "$O/cmd"
	local t0=$SECONDS
	nice -n "$NICE" "$NP" "$@" > >(tee "$O/pnr.log") 2>&1 &
	local p=$! vals r
	local last_size=0 last_change=$SECONDS size it1_done=""
	while kill -0 "$p" 2>/dev/null; do
		awk '/VmHWM/{print int($2/1024)}' /proc/"$p"/status 2>/dev/null >"$O/rss.tmp" && mv -f "$O/rss.tmp" "$O/peak_rss_mb"
		# stall watchdog: a log that has not grown for STALL_MIN minutes (e.g. HeAP legalisation
		# that never finishes an iteration on an over-dense design) kills the job
		size=$(stat -c %s "$O/pnr.log" 2>/dev/null || echo 0)
		if (( size != last_size )); then last_size=$size; last_change=$SECONDS
		else
			# a router iteration on a dense design can run silent for a long time: once the
			# router has started, the limit is STALL_ROUTE_MIN (default 180), not STALL_MIN
			local lim=${STALL_MIN:-$(cat STALL_MIN 2>/dev/null || echo 25)}
			grep -aq 'Running main router loop' "$O/pnr.log" && lim=${STALL_ROUTE_MIN:-180}
			if (( SECONDS - last_change > lim * 60 )); then
			log "$(basename "$O"): stop: no log output for $lim min (stalled: $(tail -1 "$O/pnr.log" | cut -c1-80))"
			kill "$p"; last_change=$SECONDS
			fi
		fi
		if [[ $rule != none ]]; then
			vals=$(grep -oE "iter=[0-9]+ wires=[0-9]+ overused=[0-9]+" "$O/pnr.log" | sed -E 's/iter=([0-9]+).*overused=([0-9]+)/\1 \2/')
			if [[ -n $vals ]]; then
				[[ -z $it1_done ]] && { it1_done=1; it1_report "$O"; }
				if [[ $rule == stop[0-9]* ]]; then
					r=$(echo "$vals" | awk -v n="${rule#stop}" '$1>=n{print "stop: iteration " n " reached (heatmaps written)"; exit}')
				else
					# rule "slow" (cp37): for slow present-cost growth (0.25-0.35), which converges late
					# (cp31 SC: 97 iterations): 16 rising iterations, min < 500 by 80, cap 250
					local nup=8 nmin=40 ncap=150; [[ $rule == slow ]] && { nup=16; nmin=80; ncap=250; }
					r=$(echo "$vals" | awk -v nup=$nup -v nmin=$nmin -v ncap=$ncap '{it=$1; ov=$2; if (NR>1 && ov>prev) up++; else up=0; prev=ov; if (ov<min||NR==1) min=ov}
					END {if (it>=nmin && min>=500) print "stop: iteration " it ", minimum overuse " min " (not < 500)";
					     else if (up>=nup) print "stop: overuse rising " up " iterations in a row, at iteration " it " (" ov ")";
					     else if (it>=ncap) print "stop: iteration cap " ncap " (overuse " ov ")"}')
				fi
				[[ -n $r ]] && { log "$(basename "$O"): $r"; kill "$p"; }
			fi
		fi
		sleep 10
	done
	wait "$p"; local st=$?; sleep 1
	# a short job can end between two polls
	[[ $rule != none && -z $it1_done ]] && grep -aq "iter=1 wires=" "$O/pnr.log" && it1_report "$O"
	log "$(basename "$O") end: exit $st, $((SECONDS - t0)) s, peak RSS $(cat "$O/peak_rss_mb" 2>/dev/null) MB"
	# (a placement-only variant gets every clock from place_report instead)
	[[ -n ${NO_FMAX_LINE:-} ]] || grep -E "Max frequency" "$O/pnr.log" | tail -1 | sed "s/^/  $(basename "$O"): /" | tee -a run.log
	echo "$st" > "$O/exit"
}

# place_report <dir>: what a placement ended with, one line each: Fmax of every clock (the
# last "Max frequency" block of the log) with PASS/FAIL against GATES, LUT positions,
# soft regions, HeAP and SA time.
place_report() {
	local O=$1 v; v=$(basename "$1")
	[[ -f $O/pnr.log ]] || return 0
	grep -a "Max frequency for clock" "$O/pnr.log" | awk -v v="$v" -v gates="$([[ -f GATES ]] && cat GATES)" '
		BEGIN { n = split(gates, g, "\n"); for (i = 1; i <= n; i++) { split(g[i], f, " "); if (f[1] != "") want[f[1]] = f[2] } }
		{ match($0, /\047[^\047]+\047/); c = substr($0, RSTART + 1, RLENGTH - 2); match($0, /: [0-9.]+ MHz/); m = substr($0, RSTART + 2, RLENGTH - 6)
		  if (c in seen) { delete seen; k = 0 }   # a later block replaces the earlier one
		  seen[c] = 1; name[++k] = c; mhz[k] = m }
		END { for (i = 1; i <= k; i++) { gate = ""
			for (w in want) if (index(name[i], w)) gate = sprintf(" (gate %s): %s", want[w], (mhz[i] + 0 >= want[w] + 0) ? "PASS" : "FAIL")
			printf "  %s: after placement %-18s %8.2f MHz%s\n", v, name[i], mhz[i], gate } }'
	grep -aE "LUT positions after placement|Soft region .* after placement|constrained cells were placed outside|HeAP Placer Time|SA placement time" "$O/pnr.log" |
		sed -E "s/^(Info|Warning): /  $v: /"
}

do_place() {
	log "P start (placement, ~10-20 min)"
	run_np out/P none --json inputs/top.json "${DEV[@]}" -o xdc=inputs/clock.xdc --freq "$FREQ" $(cat PLACER_ARGS) \
		$(cat ROUTE_ARGS 2>/dev/null) \
		-o place-metrics=out/P/place_metrics.txt -o place-metrics-paths=200 \
		-o place-metrics-hops=out/P/place_hops.txt -o place-metrics-hops-paths=40 \
		--no-route --write out/P/placed.json
	if [[ -f EXPECT ]]; then e=$(cat EXPECT)
		if cat out/P/pnr.log out/P/place_metrics.txt 2>/dev/null | grep -qF "$e"; then log "P: placement matches the reference ($e)"
		else log "P: WARNING: placement differs from the reference ($e not in the log)"; fi
	fi
}

do_route() {
	local v=$1 line freq stop args xdc
	line=$(grep -P "^$v\t" ROUTE_VARIANTS); freq=$(cut -f2 <<<"$line"); stop=$(cut -f3 <<<"$line"); args=$(cut -f4 <<<"$line")
	[[ $args == - ]] && args=""
	local placer; placer=$(cut -s -f5 <<<"$line")   # optional 5th column: placer args instead of PLACER_ARGS
	[[ $FLOW != full && $stop != place && -n $placer && $placer != - ]] && log "$v: WARNING: placer args '$placer' ignored, the $FLOW flow routes out/P/placed.json"
	[[ -z $placer || $placer == - ]] && placer=$(cat PLACER_ARGS)
	EXP1=$(cut -s -f6 <<<"$line"); [[ $EXP1 == - ]] && EXP1=""   # optional 6th column: expected overuse after iteration 1
	mkdir -p out/$v; xdc=inputs/clock.xdc
	# optional 7th column: the placement this variant routes in the reload flow, a directory
	# under out/ (default P). A package can ship several (make_package.sh PLACED="A=... B=...").
	local src; src=$(cut -s -f7 <<<"$line"); [[ -z $src || $src == - ]] && src=P
	local placed=out/$src/placed.json
	if [[ $freq != - ]]; then
		# A reloaded design skips packing, where the XDC clock reaches the clock
		# net; the router then times against the JSON's target_freq setting.
		# So a clock override gets its own copy with target_freq rewritten.
		xdc=out/$v/clock.xdc
		sed -E "s/-period [0-9.]+/-period $(awk -v f="$freq" 'BEGIN{printf "%.3f", 1000/f}')/" inputs/clock.xdc > "$xdc"
		placed=out/$v/placed.json
		[[ $FLOW == full ]] || sed -E "s/\"target_freq\": \"[0-9.]+\"/\"target_freq\": \"$(awk -v f="$freq" 'BEGIN{printf "%.6f", f*1e6}')\"/" "out/$src/placed.json" > "$placed"
	else freq=$FREQ; fi
	local extra=(--router2-heatmap out/$v/hm)
	[[ $stop != stop[0-9]* ]] && extra+=(--write out/$v/routed.json -o fasm=out/$v/top.fasm)
	if [[ $stop == place ]]; then
		# a placement-only variant's 7th column may name another netlist shipped as inputs/<name>.json
		local inj=inputs/top.json; [[ $src != P && -f inputs/$src.json ]] && inj=inputs/$src.json
		log "$v start (placement only, $inj): placer '$placer', clock $freq MHz"
		NO_FMAX_LINE=1 run_np out/$v none --json "$inj" "${DEV[@]}" -o xdc="$xdc" --freq "$freq" $placer \
			$(cat ROUTE_ARGS 2>/dev/null) \
			-o place-metrics=out/$v/place_metrics.txt -o place-metrics-paths=200 \
			-o place-metrics-hops=out/$v/place_hops.txt -o place-metrics-hops-paths=40 \
			--no-route --write out/$v/placed.json
		place_report out/$v | tee -a run.log
		return
	fi
	if [[ $FLOW != full && ! -f out/$src/exit && $(grep -P "^$src\t" ROUTE_VARIANTS | cut -f3) == place ]]; then
		log "$v: waiting for placement $src"   # a placement-only variant of this package makes it
		while [[ ! -f out/$src/exit ]]; do sleep 20; done
		[[ $(cat out/$src/exit) == 0 && -f $placed ]] || { log "$v: skipped, placement $src failed"; echo 1 > out/$v/exit; return; }
	fi
	[[ $FLOW == full ]] || placer="(reloaded placement out/$src)"
	log "$v start ($FLOW flow): placer '$placer', router '$args', clock $freq MHz, stop rule $stop"
	if [[ $FLOW == full ]]; then
		run_np out/$v "$stop" --json inputs/top.json "${DEV[@]}" -o xdc="$xdc" --freq "$freq" $placer \
			-o place-metrics=out/$v/place_metrics.txt -o place-metrics-paths=200 \
			$(cat ROUTE_ARGS 2>/dev/null) $args "${extra[@]}"
		if [[ -f EXPECT && $placed == out/P/placed.json && $placer == "$(cat PLACER_ARGS)" ]]; then e=$(cat EXPECT)
			if cat out/$v/pnr.log out/$v/place_metrics.txt 2>/dev/null | grep -qF "$e"; then log "$v: placement matches the reference ($e)"
			else log "$v: WARNING: placement differs from the reference ($e not in the log)"; fi
		fi
	else
		run_np out/$v "$stop" --json "$placed" "${DEV[@]}" -o xdc="$xdc" --freq "$freq" \
			--no-pack --no-place $(cat ROUTE_ARGS 2>/dev/null) $args "${extra[@]}"
	fi
}

# start <name> <subcommand...>: a screen window (kept open afterwards) or a background job
start() {
	local name=$1; shift
	if use_screen; then
		screen -S "$SES" -X screen -t "$name" bash -c "./run.sh $*; echo; echo '[$name finished: Ctrl-a k closes this window]'; exec bash"
	else
		nohup ./run.sh "$@" > "out/$name.console" 2>&1 &
	fi
}
wait_exit() { while [[ ! -f $1/exit ]]; do sleep 5; done; }

# have_placements <variants...>: every placement the variants route (7th column, default P) exists,
# or is made by a placement-only variant of this package (the router job then waits for it)
have_placements() {
	local v src
	for v in "$@"; do
		[[ $(grep -P "^$v\t" ROUTE_VARIANTS | cut -f3) == place ]] && continue   # routes nothing
		src=$(grep -P "^$v\t" ROUTE_VARIANTS | cut -s -f7); [[ -z $src || $src == - ]] && src=P
		[[ -f out/$src/placed.json || $(grep -P "^$src\t" ROUTE_VARIANTS | cut -f3) == place ]] || return 1
	done
}

controller() {
	mapfile -t ALL < <(grep -vE '^\s*(#|$)' ROUTE_VARIANTS | cut -f1)
	local vs=(${VARIANTS:-${ALL[*]}}) par=${PARALLEL:-$(cat PARALLEL 2>/dev/null)}
	if [[ -z $par ]]; then
		local cores avail; cores=$(nproc); avail=$(awk '/MemAvailable/{print int($2/1048576)}' /proc/meminfo)
		par=$(( cores < avail / 3 ? cores : avail / 3 )); (( par > ${#vs[@]} + 1 )) && par=$(( ${#vs[@]} + 1 )); (( par < 1 )) && par=1
	fi
	log "tag $TAG, netlist clock ${FREQ} MHz, variants: ${vs[*]}, $par at a time, $(use_screen && echo "screen session $SES" || echo "no screen")"
	mkdir -p out
	local queue=("${vs[@]}") active=() v
	# no job P if every variant is a placement itself (stop rule "place")
	local only_placements=1
	for v in "${vs[@]}"; do [[ $(grep -P "^$v\t" ROUTE_VARIANTS | cut -f3) == place ]] || only_placements=""; done
	if [[ -n $only_placements ]]; then :
	elif [[ $FLOW == full ]]; then
		[[ -n ${SKIP_PLACE:-} ]] || queue+=(P)   # placed.json for LUT density, alongside the variants
	elif [[ -n ${SKIP_PLACE:-} ]] && have_placements "${vs[@]}"; then log "reusing the shipped placement(s): $(ls out/*/placed.json | tr '\n' ' ')"
	else rm -f out/P/exit; start P _place; wait_exit out/P
		[[ $(cat out/P/exit) == 0 && -f out/P/placed.json ]] || { log "placement failed, see out/P/pnr.log"; exit 1; }
	fi
	while (( ${#queue[@]} + ${#active[@]} > 0 )); do
		local still=(); for v in "${active[@]}"; do [[ -f out/$v/exit ]] || still+=("$v"); done; active=("${still[@]}")
		# Start the first queued job that is ready: a router job only once its placement (7th
		# column) has ended, and never before a queued job of a lower group (8th column, default 1;
		# e.g. a control placement in group 2 starts only after every group-1 job has started).
		# PARALLEL (environment or the package's PARALLEL file) caps all jobs, waiting ones included.
		# GROUP_PARALLEL (package file, lines "<group> <cap>"): while a job of the lowest group still
		# queued or running has its own cap, that cap replaces PARALLEL (e.g. "0 1": the first
		# attempt runs alone until it has finished, then the rest PARALLEL at a time).
		local pcap=$par ga gq=999999
		for v in "${active[@]}" "${queue[@]}"; do [[ -z $v || $v == P ]] && continue; ga=$(grep -P "^$v\t" ROUTE_VARIANTS | cut -s -f8); ga=${ga:-1}; [[ $ga == - ]] && ga=1; (( ga < gq )) && gq=$ga; done
		if [[ -f GROUP_PARALLEL ]] && (( gq < 999999 )); then
			local c; c=$(awk -v g="$gq" '$1 == g {print $2}' GROUP_PARALLEL); [[ -n $c ]] && pcap=$c
		fi
		while (( ${#active[@]} < pcap && ${#queue[@]} > 0 )); do
			local i pick=-1 g gmin=999999
			for v in "${queue[@]}"; do g=$(grep -P "^$v\t" ROUTE_VARIANTS | cut -s -f8); g=${g:-1}; [[ $g == - ]] && g=1; (( g < gmin )) && gmin=$g; done
			for i in "${!queue[@]}"; do
				v=${queue[$i]}; [[ $v == P ]] && { pick=$i; break; }
				local line src; line=$(grep -P "^$v\t" ROUTE_VARIANTS); g=$(cut -s -f8 <<<"$line"); g=${g:-1}; [[ $g == - ]] && g=1
				(( g > gmin )) && continue
				src=$(cut -s -f7 <<<"$line"); [[ -z $src || $src == - ]] && src=P
				if [[ $(cut -f3 <<<"$line") != place && $FLOW != full && $(grep -P "^$src\t" ROUTE_VARIANTS | cut -f3) == place && ! -f out/$src/exit ]]; then continue; fi
				pick=$i; break
			done
			(( pick < 0 )) && break
			v=${queue[$pick]}; queue=("${queue[@]:0:$pick}" "${queue[@]:$((pick+1))}"); rm -f out/$v/exit
			if [[ $v == P ]]; then start P _place; else start "$v" _route "$v"; fi; active+=("$v")
		done
		sleep 10
	done
	log "all jobs done; now run ./collect.sh"
}

case ${1:-} in
	_place) do_place ;;
	_route) do_route "$2" ;;
	_ctl) controller ;;
	_report) place_report "$2" ;;
	*)
		sha256sum -c --quiet SHA256SUMS || { echo "checksum mismatch: package damaged" >&2; exit 1; }
		"$NP" --version >/dev/null 2>&1 || { echo "the binary does not start (glibc too old? see README)" >&2; exit 1; }
		if use_screen; then
			screen -ls "$SES" >/dev/null 2>&1 && { echo "screen session $SES already exists (screen -r $SES)" >&2; exit 1; }
			screen -dmS "$SES" -t ctl bash -c "./run.sh _ctl; echo '[controller finished]'; exec bash"
			echo "started in screen session $SES: attach with  screen -r $SES   (Ctrl-a \" lists windows, Ctrl-a d detaches)"
			echo "progress: tail -f run.log"
		else
			controller
		fi ;;
esac
