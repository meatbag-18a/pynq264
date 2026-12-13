#!/usr/bin/env bash
# Build the F2 formal hand-off package (arbiter / scheduler proofs) for a
# faster host: the formal jobs, the RTL they read (unchanged copies), and the
# pinned tools (yosys + yosys-abc + yosys-smtbmc + sby from pynq/opt, z3
# from Debian, the shared libraries they need, python click for sby).
#   formal/handoff/make_package.sh [tag]        (default tag: formal_f2)
# Writes build/handoff/<tag>/ and build/handoff/<tag>.tgz (+ .sha256).
# Needs the pinned tools installed (pynq/install.sh); no other build products.
set -euo pipefail
cd "$(dirname "$0")/../.."
TAG=${1:-formal_f2}
H=formal/handoff P=build/handoff/$TAG
OPT=pynq/opt
JOBS="s2_arb pack_arb ipred_sched core_sched"

rm -rf "${P:?}"
mkdir -p "$P"/{bin,lib,pylib,share,src/formal,src/rtl/h264/{s1,s2,p}}

# ---- tools
cp $OPT/bin/{yosys,yosys-abc,yosys-smtbmc,yosys-witness,sby} "$P/bin/"
cp /usr/bin/z3 "$P/bin/"
cp -a $OPT/share/yosys "$P/share/"
for b in "$P"/bin/yosys "$P"/bin/yosys-abc /usr/bin/z3; do
	ldd "$b" | awk '/=> \// {print $3}'
done | sort -u | grep -Ev '/(libc|libm|libstdc\+\+|libgcc_s|ld-linux[^/]*)\.so' | while read -r l; do
	cp -L "$l" "$P/lib/"
done
cp -a "$(python3 -c 'import click, os; print(os.path.dirname(click.__file__))')" "$P/pylib/"

# ---- jobs and RTL (same relative layout as the repository)
for j in $JOBS; do
	mkdir -p "$P/src/formal/$j"
	cp formal/$j/*.sby formal/$j/*.v "$P/src/formal/$j/"
done
for f in s2/s2_qarb.v s2/s2_ipred.v s2/s2_xform.v s2/s2_func.vh s1/s1_intra.v s1/s1_sad64.v \
         p/p_s1.v p/p_coarse.v p/p_refwin.v p/p_recwr.v h264_core.v h264_coefbuf.v h264_slicehdr.v \
         h264_mbwriter.v h264_coef_feed.v h264_cavlc.v h264_cavlc_tables.vh h264_pack_arb.v \
         h264_packer.v; do
	cp "rtl/h264/$f" "$P/src/rtl/h264/$f"
done

cp $H/run.sh $H/README.md $H/TASKS "$P/"
echo "$TAG" > "$P/TAG"
{ echo "tag $TAG, made $(date -Is) from $(git rev-parse --short HEAD)$(git diff --quiet HEAD -- formal rtl/h264 || echo ' (+ uncommitted changes)')"
  echo "yosys: $($OPT/bin/yosys -V 2>/dev/null || echo '?')"
  echo "sby: pynq/src/sby $(git -C pynq/src/sby describe --tags 2>/dev/null || echo '?')"
  echo "z3: $(/usr/bin/z3 --version)"
  echo "tasks:"; grep -v '^#' $H/TASKS; } > "$P/MANIFEST"
(cd "$P" && find bin lib pylib share src run.sh TASKS -type f -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS)
tar czf "build/handoff/$TAG.tgz" -C build/handoff "$TAG"
(cd build/handoff && sha256sum "$TAG.tgz" > "$TAG.tgz.sha256")
ls -la "build/handoff/$TAG.tgz"; cat "build/handoff/$TAG.tgz.sha256"
