#!/usr/bin/env bash
# Build U-Boot (SPL + proper) for the PYNQ-Z1 from the pinned submodule pynq/src/u-boot
# (v2026.10), out of the submodule's tree:
#   build/uboot/src/  (git archive of the pinned commit)  ->  spl/u-boot-spl.bin, u-boot-dtb.bin
# with boot/dts/zynq-pynq-z1.dts, boot/uboot.fragment and the vendored ps7_init.
# Adapted from audio-mechanic/pynq/tools/build-uboot.sh (90e130a; U-Boot 2026.01 there).
# u-boot-spl.bin runs from OCM at 0x0 and runs ps7_init (MIO, PLLs, DDR); u-boot-dtb.bin runs
# from DDR at CONFIG_TEXT_BASE. Used by jtag/bringup.sh spl.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
SRC=build/uboot/src
CROSS=${CROSS_COMPILE:-arm-linux-gnueabihf-}
REV=$(git -C pynq/src/u-boot rev-parse HEAD)
if [[ ! -f $SRC/.rev || $(cat "$SRC/.rev") != "$REV" ]]; then
	rm -rf "$SRC"
	mkdir -p "$SRC"
	git -C pynq/src/u-boot archive --format=tar HEAD | tar -x -C "$SRC"
	echo "$REV" > "$SRC/.rev"
fi
# U-Boot builds CONFIG_DEFAULT_DEVICE_TREE/OF_LIST itself: a flat copy next to zynq-7000.dtsi
cp boot/dts/zynq-pynq-z1.dts "$SRC/arch/arm/dts/"
cd "$SRC"
make -s CROSS_COMPILE="$CROSS" xilinx_zynq_virt_defconfig
{ cat "$ROOT/boot/uboot.fragment"
  echo "CONFIG_XILINX_PS_INIT_FILE=\"$ROOT/vendor/ps7_init/pynq-z1/ps7_init_gpl.c\""; } > ../fragment.config
scripts/kconfig/merge_config.sh -m .config ../fragment.config >/dev/null
make -s CROSS_COMPILE="$CROSS" olddefconfig
make -s -j"$(nproc)" CROSS_COMPILE="$CROSS" DEVICE_TREE=zynq-pynq-z1
grep -E '^CONFIG_(DEFAULT_DEVICE_TREE|XILINX_PS_INIT_FILE|TEXT_BASE|SPL_TEXT_BASE)=' .config
ls -l spl/u-boot-spl.bin u-boot-dtb.bin
