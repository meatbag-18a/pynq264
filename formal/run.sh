#!/usr/bin/env bash
# Run every SymbiYosys job under formal/ (all tasks of each .sby file).
# Usage: formal/run.sh [job.sby ...]     (default: formal/*/*.sby)
# Needs: source pynq/env.sh
set -eo pipefail
FORMAL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
command -v sby >/dev/null || { echo "sby not on PATH: source pynq/env.sh" >&2; exit 1; }

jobs=("$@")
[[ ${#jobs[@]} -gt 0 ]] || jobs=("$FORMAL_DIR"/*/*.sby)

fail=()
for j in "${jobs[@]}"; do
	j="$(realpath "$j")"
	echo "==> $j"
	# -f: overwrite old work dirs. sby exits 0 only if every task's result
	# matches its expectation (`expect fail` tasks must fail).
	if ! (cd "$(dirname "$j")" && nice -n 19 sby -f "$(basename "$j")" | grep -E 'DONE|summary: .*(failed|reached|successful)'); then
		fail+=("$j")
	fi
done

if [[ ${#fail[@]} -gt 0 ]]; then
	printf 'FAILED: %s\n' "${fail[@]}" >&2
	exit 1
fi
echo "all formal jobs passed"
