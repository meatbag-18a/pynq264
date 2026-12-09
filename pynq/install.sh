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
#   pynq/install.sh build [--force]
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
SUBMODULES=(toolchain-installer yosys nextpnr prjxray prjxray-db ghdl-yosys-plugin u-boot)
# Commit for the yosys tag the openXC7 builder pins (YOSYS_HASH=v0.71).
YOSYS_V071_COMMIT=b4c586fd37d0ec61bb38fc1a85fd6a2fde48fcd1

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

check_pins() {
	local name want got
	for pair in "yosys:$YOSYS_V071_COMMIT" "nextpnr:$NEXTPNR_HASH" \
	            "prjxray:$PRJXRAY_HASH" "prjxray-db:$PRJXRAY_DB_HASH"; do
		name="${pair%%:*}"; want="${pair#*:}"
		got="$(git -C "$SRC/$name" rev-parse HEAD)"
		[[ "$got" == "$want" ]] || die "$name is at $got but toolchain-installer pins $want.
Update the submodule pin so both agree (the prjxray-db pin must match nextpnr)."
	done
}

# What the built tools depend on: the submodule pins as recorded in git (not
# whether they're checked out, so 'reclaim' doesn't force a rebuild) and the
# top-level pip pins. Debian security updates (debs.txt) don't trigger a
# rebuild; use 'build --force' if a library's ABI ever changes.
pins_fingerprint() {
	{
		git -C "$REPO_DIR" ls-files -s -- "pynq/src"
		sha256sum < "$PYNQ_DIR/python-constraints.txt"
	} | sha256sum | cut -d' ' -f1
}

# --------------------------------------------------------------- build
do_build() {
	local force=false
	[[ "${1:-}" == --force ]] && force=true
	if [[ "$force" != true && -f "$STAMP" && "$(cat "$STAMP")" == "$(pins_fingerprint)" ]]; then
		log "build: pynq/opt is up to date with the pins"
		return
	fi
	do_sources
	local avail_kb
	avail_kb="$(df -Pk "$PYNQ_DIR" | awk 'NR==2{print $4}')"
	(( avail_kb > 6 * 1024 * 1024 )) || echo "warning: only $((avail_kb / 1024)) MiB free; the build may need ~6 GiB."

	load_builder
	check_pins
	export PIP_CONSTRAINT
	PIP_CONSTRAINT="$(pip_constraints)"
	export CMAKE_BUILD_PARALLEL_LEVEL
	CMAKE_BUILD_PARALLEL_LEVEL="$(get_nproc)"
	mkdir -p "$INSTALL_PREFIX/lib/python"
	local CMAKE_OPTS=("-DCMAKE_INSTALL_PREFIX=$INSTALL_PREFIX")

	log "build: python venv"
	prepare_python

	log "build: yosys"
	clean_repo "$SRC/yosys"; build_yosys "$SRC/yosys"

	log "build: prjxray + database"
	clean_repo "$SRC/prjxray"; build_prjxray "$SRC/prjxray"
	build_prjxray_db "$SRC/prjxray-db"

	log "build: nextpnr (himbaechel xilinx)"
	clean_repo "$SRC/nextpnr"; build_nextpnr "$SRC/nextpnr" "$SRC/prjxray-db"

	log "build: ghdl-yosys-plugin"
	make -C "$SRC/ghdl-yosys-plugin" clean >/dev/null 2>&1 || true
	make -C "$SRC/ghdl-yosys-plugin" GHDL=ghdl YOSYS_CONFIG="$INSTALL_PREFIX/bin/yosys-config"
	install -D -m644 "$SRC/ghdl-yosys-plugin/ghdl.so" "$INSTALL_PREFIX/share/yosys/plugins/ghdl.so"

	log "build: simulation python packages"
	"$INSTALL_PREFIX/venv/bin/python3" -m pip install cocotb pytest

	write_environment
	pins_fingerprint > "$STAMP"
	log "build: done. Run: source pynq/env.sh"
}

do_freeze() {
	[[ -x "$INSTALL_PREFIX/venv/bin/python3" ]] || die "no venv yet; run the build first"
	{
		echo "# Generated by 'pynq/install.sh freeze' on $(date -u +%F)."
		"$INSTALL_PREFIX/venv/bin/python3" -m pip freeze --exclude-editable | grep -vE '^(fasm|prjxray|sdf.timing|python-sdf-timing)[=@ ]'
	} > "$PYNQ_DIR/python-constraints.lock"
	echo "wrote pynq/python-constraints.lock; commit it."
}

do_reclaim() {
	[[ -f "$STAMP" ]] || die "nothing built yet"
	log "reclaim: removing source checkouts (pins stay recorded in git)"
	local m
	for m in yosys nextpnr prjxray prjxray-db ghdl-yosys-plugin; do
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
