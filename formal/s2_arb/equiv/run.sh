#!/usr/bin/env bash
# Equivalence of s2_xform across the s2_qarb extraction (Phase 6b R2).
# Usage: formal/s2_arb/equiv/run.sh [cut|full] [GOLD_REV] [GATE_REV]
#   cut  (default) submodules cut, glue + arbiter compared (proves in ~1 min)
#   full whole datapath flattened (did not converge in ~30 min on the VM)
# Revisions default to 38a1c62 (before) and 0e0a5e5 (after). Not part of
# formal/run.sh. Needs: source pynq/env.sh
set -eo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(git -C "$HERE" rev-parse --show-toplevel)"
which="${1:-cut}"; gold="${2:-38a1c62}"; gate="${3:-0e0a5e5}"
work="$ROOT/build/formal/s2_arb_equiv_$which"
rm -rf "$work"; mkdir -p "$work/gold/s2" "$work/gate/s2"
for side in gold gate; do
	rev=${!side}
	for f in $(git -C "$ROOT" ls-tree --name-only "$rev" rtl/h264/s2/); do
		git -C "$ROOT" show "$rev:$f" > "$work/$side/s2/$(basename "$f")"
	done
done
cd "$work"
nice -n 19 yosys -q -l equiv.log "$HERE/$which.ys"
grep -E "Equivalence successfully proven|unproven" equiv.log | tail -2
