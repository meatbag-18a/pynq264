#!/bin/bash
# Builds the pinned nextpnr fork for the user's host (Hades Canyon NUC, Kaby Lake): -O3 -march=skylake
# -mtune=skylake, LTO, TCMalloc, no chipdb (the packages ship their own). Output build/nextpnr-skl/obj/.
cd "$(dirname "$0")/../../../.." && source pynq/env.sh >/dev/null 2>&1
export TMPDIR=$PWD/build/tmp_skl
S=$PWD/pynq/src/nextpnr B=$PWD/build/nextpnr-skl/obj
echo "configure $(date +%H:%M)"
nice -n 19 cmake -S $S -B $B -DARCH=himbaechel -DHIMBAECHEL_UARCH=xilinx \
  -DHIMBAECHEL_PRJXRAY_DB=$PWD/pynq/src/prjxray-db -DBUILD_GUI=OFF -DBUILD_PYTHON=OFF -DBUILD_TESTS=OFF \
  -DHIMBAECHEL_XILINX_DEVICES= -DHIMBAECHEL_SPLIT=OFF -DUSE_IPO=ON -DUSE_OPENMP=ON -DSTATIC_BUILD=OFF -DCMAKE_EXE_LINKER_FLAGS="-Wl,--no-as-needed -ltcmalloc_minimal -Wl,--as-needed" \
  -DCMAKE_CXX_FLAGS="-march=skylake -mtune=skylake" -DCMAKE_C_FLAGS="-march=skylake -mtune=skylake" > build/nextpnr-skl/cmake.log 2>&1 || { echo cmake failed; exit 1; }
echo "build $(date +%H:%M)"
nice -n 19 cmake --build $B --target nextpnr-himbaechel -j2 > build/nextpnr-skl/make.log 2>&1; echo "rc=$? $(date +%H:%M)"
ls -la $B/nextpnr-himbaechel && sha256sum $B/nextpnr-himbaechel
grep -o -- '-march=skylake' $B/himbaechel/CMakeFiles/nextpnr-himbaechel.dir/flags.make | head -1
grep -o -- '-O3' $B/himbaechel/CMakeFiles/nextpnr-himbaechel.dir/flags.make | head -1
