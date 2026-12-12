#!/usr/bin/env bash
# Build a self-contained hand-off package of the s2_xform equivalence check
# (formal/s2_arb/equiv/{cut,full}.ys, PLAN.md "Later TODOs (verification)")
# for running full.ys on a faster host.
#   formal/s2_arb/equiv/make_package.sh [tag] [GOLD_REV] [GATE_REV]
# Defaults: tag equiv_s2arb_f1, revisions 38a1c62 (before) and 0e0a5e5 (after).
# Bundles the pinned yosys (pynq/opt/bin/yosys, v0.71+ b4c586fd3), its share/
# dir and the non-base shared libraries it links, the two revisions'
# rtl/h264/s2/ (git archive), the .ys scripts, run.sh and README.md.
# Writes build/handoff/<tag>/ and build/handoff/<tag>.tgz (+ .sha256).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$(git -C "$HERE" rev-parse --show-toplevel)"
TAG=${1:-equiv_s2arb_f1}; GOLD=${2:-38a1c62}; GATE=${3:-0e0a5e5}
Y=pynq/opt/bin/yosys P=build/handoff/$TAG
[[ -x $Y ]] || { echo "no $Y: run pynq/install.sh" >&2; exit 1; }
rm -rf "${P:?}"; mkdir -p "$P"/{bin/lib,share,src/gold,src/gate,scripts}
cp "$Y" "$P/bin/yosys"
cp -a pynq/opt/share/yosys "$P/share/yosys"
# libraries a plain Debian 13 install may lack (libc, libstdc++, libm, libz are base)
for l in libtcl8.6.so libffi.so.8 libreadline.so.8 libtinfo.so.6; do
	f=$(ldd "$Y" | awk -v l="$l" '$1==l{print $3}')
	[[ -n $f ]] || { echo "yosys does not link $l?" >&2; exit 1; }
	cp -L "$f" "$P/bin/lib/$l"
done
for side in gold gate; do
	rev=$([[ $side == gold ]] && echo "$GOLD" || echo "$GATE")
	git archive "$rev" rtl/h264/s2/ | tar x -C "$P/src/$side" --strip-components=2
done
cp "$HERE"/cut.ys "$HERE"/full.ys "$P/scripts/"
# negative control: the gate side built with the deliberately broken arbiter
sed -e 's/^read_verilog -Igate /read_verilog -DS2_BROKEN_ARB -Igate /' \
    -e '1,4c # cut.ys with the gate side built with S2_BROKEN_ARB (unheld grant): must FAIL.' \
    "$HERE"/cut.ys > "$P/scripts/cut_broken.ys"
grep -q DS2_BROKEN_ARB "$P/scripts/cut_broken.ys"
cp "$HERE"/handoff/run.sh "$HERE"/handoff/README.md "$P/"
echo "$TAG" > "$P/TAG"
{ echo "tag $TAG, made $(date -Is) from $(git rev-parse --short HEAD)"
  echo "gold (before) $(git rev-parse "$GOLD")"
  echo "gate (after)  $(git rev-parse "$GATE")"
  echo "yosys: $("$Y" -V)"
  echo "glibc needed: $(objdump -T "$Y" | grep -o 'GLIBC_[0-9.]*' | sort -uV | tail -1)," \
       "libstdc++: $(objdump -T "$Y" | grep -o 'GLIBCXX_[0-9.]*' | sort -uV | tail -1)"
  echo "bundled libs: $(ls "$P/bin/lib" | tr '\n' ' ')"; } > "$P/MANIFEST"
(cd "$P" && find bin share src scripts run.sh -type f | LC_ALL=C sort | xargs sha256sum > SHA256SUMS)
tar czf "build/handoff/$TAG.tgz" -C build/handoff "$TAG"
(cd build/handoff && sha256sum "$TAG.tgz" > "$TAG.tgz.sha256")
ls -la "build/handoff/$TAG.tgz"; cat "build/handoff/$TAG.tgz.sha256"
