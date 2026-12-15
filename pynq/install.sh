#!/usr/bin/env bash
# Reinstall the pinned toolchain for fpga-video-mirror.
#
# The AppVM's root filesystem is reset on every reboot, but /home persists. So:
#   - Debian packages (pynq/debs.txt) are reinstalled on every boot (`debs`);
#   - tools built from source go into pynq/opt (in /home) and are only rebuilt
#     when a pin changes (`build`).
#
# Usage:
#   pynq/install.sh                # debs, then sources + build only if the pins changed
#   pynq/install.sh debs [--update-pins]
#   pynq/install.sh sources        # fetch the pinned submodules (shallow)
#   pynq/install.sh build [--force]   # resumes at the first step whose pins changed or that failed
#   pynq/install.sh freeze         # record pip versions into python-constraints.lock
#   pynq/install.sh reclaim        # drop source checkouts once built (frees disk)
#
# Then:  source pynq/env.sh
set -eo pipefail

PYNQ_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$PYNQ_DIR/.." && pwd)"
SRC="$PYNQ_DIR/src"
export INSTALL_PREFIX="$PYNQ_DIR/opt"
STAMP="$INSTALL_PREFIX/.pins"
SUBMODULES=(toolchain-installer yosys nextpnr prjxray prjxray-db ghdl ghdl-yosys-plugin u-boot sby)
# Compiler and linker flags for yosys and nextpnr (see do_build); part of their step keys,
# so changing them rebuilds both.
TOOL_CFLAGS="-O3 -march=skylake -mtune=skylake"
TOOL_LDFLAGS="-Wl,--no-as-needed -ltcmalloc_minimal -Wl,--as-needed"
TOOL_FLAGS_KEY="flags:$(echo "$TOOL_CFLAGS $TOOL_LDFLAGS" | sha256sum | cut -c1-12)"
# Commit for the yosys tag the openXC7 builder pins (YOSYS_HASH=v0.71).
YOSYS_V071_COMMIT=b4c586fd37d0ec61bb38fc1a85fd6a2fde48fcd1
# nextpnr is our fork (vendor/nextpnr.md): branch carry-di-bypass of
# https://github.com/meatbag-18a/nextpnr, on top of the openXC7 commit that
# toolchain-installer pins. check_pins accepts the submodule pin when it is
# NEXTPNR_FORK_HASH and NEXTPNR_FORK_BASE is toolchain-installer's NEXTPNR_HASH,
# so the prjxray-db pin still matches the nextpnr it was made for. Moving to a
# new openXC7 nextpnr means rebasing the fork branch and updating both.
NEXTPNR_FORK_BASE=12b4fb47e13de471fe434ef957baebbf2c090545
NEXTPNR_FORK_HASH=b3f3ee59928154c2d157c5801cdfa3b2d7c4ecc2

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

pip_constraints() {
	if [[ -f "$PYNQ_DIR/python-constraints.lock" ]]; then
		echo "$PYNQ_DIR/python-constraints.lock"
	else
		echo "$PYNQ_DIR/python-constraints.txt"
	fi
}

# ---------------------------------------------------------------- debs
do_debs() {
	local update_pins=false
	[[ "${1:-}" == --update-pins ]] && update_pins=true
	local want=() missing=() line pkg ver have
	while IFS= read -r line; do
		line="${line%%#*}"; line="${line//[[:space:]]/}"
		[[ -z "$line" ]] && continue
		want+=("$line")
		pkg="${line%%=*}"; ver="${line#*=}"
		have="$(dpkg-query -W -f='${Status} ${Version}' "$pkg" 2>/dev/null || true)"
		[[ "$have" == "install ok installed $ver" ]] || missing+=("$line")
	done < "$PYNQ_DIR/debs.txt"

	if [[ ${#missing[@]} == 0 ]]; then
		log "debs: all ${#want[@]} pinned packages already installed"
		return
	fi
	log "debs: installing ${#missing[@]} package(s)"
	sudo apt-get update
	if sudo apt-get install -y --no-install-recommends "${missing[@]}"; then
		return
	fi
	if [[ "$update_pins" != true ]]; then
		die "pinned versions not installable (probably superseded by a Debian update).
Re-run with: pynq/install.sh debs --update-pins"
	fi
	log "debs: installing current candidates and updating pins"
	local names=()
	for line in "${missing[@]}"; do names+=("${line%%=*}"); done
	sudo apt-get install -y --no-install-recommends "${names[@]}"
	for pkg in "${names[@]}"; do
		ver="$(dpkg-query -W -f='${Version}' "$pkg")"
		sed -i -E "s|^${pkg}=.*$|${pkg}=${ver}|" "$PYNQ_DIR/debs.txt"
		echo "  pinned $pkg=$ver"
	done
	echo "debs.txt updated; review and commit it."
}

# ------------------------------------------------------------- sources
do_sources() {
	log "sources: fetching pinned submodules (shallow)"
	local m
	for m in "${SUBMODULES[@]}"; do
		git -C "$REPO_DIR" submodule update --init --depth 1 "pynq/src/$m"
	done
	# Nested submodules that the builds need.
	for m in nextpnr prjxray; do
		git -C "$SRC/$m" submodule update --init --recursive --depth 1 --recommend-shallow
	done
	git -C "$SRC/yosys" submodule update --init --recursive --depth 1 --recommend-shallow
}

# Load openXC7's build functions (build_yosys, build_prjxray, build_nextpnr,
# ...) and its pinned hashes, without running its main().
load_builder() {
	local b="$SRC/toolchain-installer/toolchain-sources-builder.sh"
	[[ -f "$b" ]] || die "toolchain-installer not checked out; run: pynq/install.sh sources"
	# shellcheck source=/dev/null
	source "$b"
}

# Commit a submodule is pinned to, as recorded in git (works without a checkout).
pin() { git -C "$REPO_DIR" ls-files -s -- "pynq/src/$1" | awk '{print $2}'; }

fetch_src() {
	local m=$1
	git -C "$REPO_DIR" submodule update --init --depth 1 "pynq/src/$m"
	if [[ "${2:-}" == nested ]]; then
		git -C "$SRC/$m" submodule update --init --recursive --depth 1 --recommend-shallow
	fi
}

check_pins() {
	local name want got
	[[ "$NEXTPNR_FORK_BASE" == "$NEXTPNR_HASH" ]] || die "the nextpnr fork is based on $NEXTPNR_FORK_BASE but toolchain-installer pins $NEXTPNR_HASH.
Rebase the fork branch (vendor/nextpnr.md) and update NEXTPNR_FORK_BASE and NEXTPNR_FORK_HASH."
	for pair in "yosys:$YOSYS_V071_COMMIT" "nextpnr:$NEXTPNR_FORK_HASH" \
	            "prjxray:$PRJXRAY_HASH" "prjxray-db:$PRJXRAY_DB_HASH"; do
		name="${pair%%:*}"; want="${pair#*:}"
		got="$(pin "$name")"
		[[ "$got" == "$want" ]] || die "$name is pinned to $got but toolchain-installer pins $want.
Update the submodule pin so both agree (the prjxray-db pin must match nextpnr)."
	done
}

# What the built tools depend on: the submodule pins as recorded in git and
# the top-level pip pins. Debian security updates (debs.txt) don't trigger a
# rebuild; use 'build --force' if a library's ABI ever changes.
pins_fingerprint() {
	{
		git -C "$REPO_DIR" ls-files -s -- "pynq/src"
		sha256sum < "$PYNQ_DIR/python-constraints.txt"
	} | sha256sum | cut -d' ' -f1
}

# Each build step records the pins it was built from in opt/.steps/<step>,
# so a failed or interrupted build resumes at the step that failed, and a
# changed pin rebuilds only the steps that depend on it.
FORCE=false
step() {
	local name=$1 key=$2; shift 2
	local stamp="$INSTALL_PREFIX/.steps/$name"
	if [[ "$FORCE" != true && -f "$stamp" && "$(cat "$stamp")" == "$key" ]]; then
		log "build: $name: up to date, skipping"
		return
	fi
	log "build: $name"
	"$@"
	mkdir -p "$INSTALL_PREFIX/.steps"
	echo "$key" > "$stamp"
}

build_step_yosys()   { fetch_src yosys nested; clean_repo "$SRC/yosys"; build_yosys "$SRC/yosys"; }
build_step_prjxray() {
	fetch_src prjxray nested; fetch_src prjxray-db
	clean_repo "$SRC/prjxray"; build_prjxray "$SRC/prjxray"
	build_prjxray_db "$SRC/prjxray-db"
}
build_step_nextpnr() {
	fetch_src nextpnr nested; fetch_src prjxray-db
	clean_repo "$SRC/nextpnr"; build_nextpnr "$SRC/nextpnr" "$SRC/prjxray-db"
}
# GHDL from source: Debian trixie's 5.0.1 lacks the libghdl API that current
# ghdl-yosys-plugin needs, and plugin versions old enough for 5.0.1 don't
# compile against yosys 0.71. mcode backend (x86_64), built with Debian's GNAT.
build_step_ghdl() {
	fetch_src ghdl
	rm -rf "$SRC/ghdl/build"
	mkdir -p "$SRC/ghdl/build"
	( cd "$SRC/ghdl/build" && ../configure --prefix="$INSTALL_PREFIX" && make -j"$(get_nproc)" && make install )
}
build_step_plugin() {
	fetch_src ghdl-yosys-plugin
	make -C "$SRC/ghdl-yosys-plugin" clean >/dev/null 2>&1 || true
	make -C "$SRC/ghdl-yosys-plugin" GHDL="$INSTALL_PREFIX/bin/ghdl" YOSYS_CONFIG="$INSTALL_PREFIX/bin/yosys-config"
	install -D -m644 "$SRC/ghdl-yosys-plugin/ghdl.so" "$INSTALL_PREFIX/share/yosys/plugins/ghdl.so"
	"$INSTALL_PREFIX/bin/yosys" -q -m ghdl -p 'help ghdl' >/dev/null
}
# SymbiYosys (formal/): pure Python, installed into opt/ next to the pinned
# yosys, whose yosys-smtbmc it drives. Debian trixie has no symbiyosys package
# (and a Debian one would bring Debian's yosys), so it is a submodule pinned to
# the sby tag that matches the yosys pin (v0.71). Its only non-stdlib Python
# dependency is click, pinned here and installed into the toolchain venv,
# whose python3 runs sby. The SMT solver (z3) comes from debs.txt.
SBY_CLICK_VERSION=8.5.1
build_step_sby() {
	fetch_src sby
	"$INSTALL_PREFIX/venv/bin/python3" -m pip install "click==$SBY_CLICK_VERSION"
	make -C "$SRC/sby" install PREFIX="$INSTALL_PREFIX"
	PATH="$INSTALL_PREFIX/venv/bin:$INSTALL_PREFIX/bin:$PATH" "$INSTALL_PREFIX/bin/sby" --help >/dev/null
}
build_step_pypkgs() { "$INSTALL_PREFIX/venv/bin/python3" -m pip install cocotb pytest; }

# --------------------------------------------------------------- build
do_build() {
	[[ "${1:-}" == --force ]] && FORCE=true
	if [[ "$FORCE" != true && -f "$STAMP" && "$(cat "$STAMP")" == "$(pins_fingerprint)" ]]; then
		log "build: pynq/opt is up to date with the pins"
		return
	fi
	fetch_src toolchain-installer
	local avail_kb
	avail_kb="$(df -Pk "$PYNQ_DIR" | awk 'NR==2{print $4}')"
	(( avail_kb > 3 * 1024 * 1024 )) || echo "warning: only $((avail_kb / 1024)) MiB free."

	load_builder
	check_pins
	export PIP_CONSTRAINT
	PIP_CONSTRAINT="$(pip_constraints)"
	export CMAKE_BUILD_PARALLEL_LEVEL
	CMAKE_BUILD_PARALLEL_LEVEL="$(get_nproc)"
	mkdir -p "$INSTALL_PREFIX/lib/python"
	CMAKE_OPTS=("-DCMAKE_INSTALL_PREFIX=$INSTALL_PREFIX")
	# Code generation for this machine and the user's P&R host, both Kaby Lake (Skylake ISA),
	# and TCMalloc (libgoogle-perftools-dev in debs.txt) for yosys and nextpnr (2026-12-13).
	CMAKE_OPTS+=("-DCMAKE_C_FLAGS=$TOOL_CFLAGS" "-DCMAKE_CXX_FLAGS=$TOOL_CFLAGS"
		"-DCMAKE_EXE_LINKER_FLAGS=$TOOL_LDFLAGS")

	local pyc
	pyc="$(sha256sum < "$PYNQ_DIR/python-constraints.txt" | cut -c1-16)"
	log "build: python venv"
	prepare_python

	step yosys   "$(pin yosys) $TOOL_FLAGS_KEY"                  build_step_yosys
	step prjxray "$(pin prjxray) $(pin prjxray-db) $pyc"          build_step_prjxray
	step nextpnr "$(pin nextpnr) $(pin prjxray-db) $TOOL_FLAGS_KEY" build_step_nextpnr
	step ghdl    "$(pin ghdl)"                                   build_step_ghdl
	step plugin  "$(pin ghdl-yosys-plugin) $(pin yosys) $(pin ghdl)" build_step_plugin
	step pypkgs  "$pyc"                                          build_step_pypkgs
	step sby     "$(pin sby) $(pin yosys) $SBY_CLICK_VERSION"     build_step_sby

	write_environment
	pins_fingerprint > "$STAMP"
	log "build: done. Run: source pynq/env.sh"
}

do_freeze() {
	[[ -x "$INSTALL_PREFIX/venv/bin/python3" ]] || die "no venv yet; run the build first"
	{
		echo "# Generated by 'pynq/install.sh freeze' on $(date -u +%F)."
		"$INSTALL_PREFIX/venv/bin/python3" -m pip freeze --all --exclude-editable | grep -vE '^(fasm|prjxray|sdf.timing|python-sdf-timing)[=@ ]'
	} > "$PYNQ_DIR/python-constraints.lock"
	echo "wrote pynq/python-constraints.lock; commit it."
}

do_reclaim() {
	[[ -f "$STAMP" ]] || die "nothing built yet"
	log "reclaim: removing source checkouts (pins stay recorded in git)"
	local m
	for m in yosys nextpnr prjxray prjxray-db ghdl ghdl-yosys-plugin sby; do
		git -C "$REPO_DIR" submodule deinit -f "pynq/src/$m"
	done
}

case "${1:-all}" in
	all)     do_debs; do_build ;;
	debs)    shift; do_debs "$@" ;;
	sources) do_sources ;;
	build)   shift; do_build "$@" ;;
	freeze)  do_freeze ;;
	reclaim) do_reclaim ;;
	*) sed -n '2,20p' "$0"; exit 1 ;;
esac
