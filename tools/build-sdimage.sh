#!/usr/bin/env bash
# SD card boot files and image for the SPL-only boot (Phase 0 §4; boot/README.md):
#   build/sdimage/boot/boot.bin     U-Boot SPL with the Zynq boot header (BootROM loads it to OCM)
#   build/sdimage/boot/u-boot.img   FIT: sw/pump (load = entry = 0x04000000) [+ PL bitstream]
#   build/sdimage/sd.img            MBR, one 64 MiB FAT32 partition (type 0x0c, bootable)
#                                   holding the two files above
# Usage: tools/build-sdimage.sh [bitstream.bit]   (no argument: PL left unconfigured)
# Needs `make uboot` and `make pump` first (the Makefile's sdimage target does both). Runs as a
# normal user: no mounts, no loop devices (sfdisk/mkfs.fat/mtools on plain files).
set -euo pipefail
cd "$(dirname "$0")/.."
BIT=${1:-}
UB=build/uboot/src
OUT=build/sdimage
STAGE=$OUT/stage
PART_MB=64
export PATH=$PATH:/usr/sbin:/sbin    # sfdisk, mkfs.fat

for f in "$UB/spl/boot.bin" "$UB/tools/mkimage" "$UB/tools/dumpimage" build/pump/pump.bin; do
	[[ -f $f ]] || { echo "missing $f: run make uboot pump" >&2; exit 1; }
done
if [[ -n $BIT && ! -f $BIT ]]; then
	echo "missing bitstream $BIT (build it, pass BIT=<file.bit>, or BIT= for none)" >&2
	exit 1
fi

rm -rf "$OUT"
mkdir -p "$STAGE" "$OUT/boot"
cp build/pump/pump.bin "$STAGE/"
if [[ -n $BIT ]]; then
	echo "bitstream: $BIT"
	tools/bit2bin.py "$BIT" "$STAGE/mirror.bin"
	cp boot/pump-fpga.its "$STAGE/u-boot.its"
else
	echo "bitstream: none (PL stays unconfigured)"
	cp boot/pump.its "$STAGE/u-boot.its"
fi
# -E: image data after the FIT structure (as U-Boot's own u-boot.img), so the SPL reads only
# the small FIT header into malloc and each image straight to its load address.
(cd "$STAGE" && "$OLDPWD/$UB/tools/mkimage" -E -f u-boot.its u-boot.img >/dev/null)
cp "$STAGE/u-boot.img" "$OUT/boot/u-boot.img"
cp "$UB/spl/boot.bin" "$OUT/boot/boot.bin"

# Zynq boot header sanity check (UG585 table 6-5): width detect, 'XNLX', checksum, addresses.
python3 - "$OUT/boot/boot.bin" <<'PY'
import struct, sys
b = open(sys.argv[1], "rb").read()
w = struct.unpack_from("<10I", b, 0x20)   # 0x20 .. 0x44
csum, = struct.unpack_from("<I", b, 0x48)
calc = ~sum(w) & 0xffffffff
# w: 0x20 width, 0x24 'XNLX', 0x28 encryption, 0x2c header version, 0x30 source offset,
# 0x34 image length, 0x38 load address, 0x3c start of execution, 0x40 total length, 0x44 QSPI
# U-Boot's mkimage (tools/zynqimage.c) records the output file's size, header included, as the
# image length: 0x8c0 more than the SPL data. Upstream behaviour, booted on this board in
# audio-mechanic; the BootROM limit that matters is length <= 192 KB (OCM).
ok = (w[0] == 0xAA995566 and w[1] == 0x584C4E58 and csum == calc and w[2] == 0
      and w[6] == 0 and w[7] == 0 and w[5] <= 0x30000 and w[5] <= len(b))
print(f"boot.bin: width 0x{w[0]:08x}, id 0x{w[1]:08x}, header version 0x{w[3]:08x}, "
      f"src offset 0x{w[4]:x}, length 0x{w[5]:x} ({w[5]} B), total 0x{w[8]:x}, "
      f"load 0x{w[6]:x}, exec 0x{w[7]:x}, checksum 0x{csum:08x} (calc 0x{calc:08x}) "
      f"-> {'OK' if ok else 'BAD'}")
sys.exit(0 if ok else 1)
PY
"$UB/tools/dumpimage" -l "$OUT/boot/u-boot.img"

# FAT32 partition image, then MBR + partition at 1 MiB.
fat=$STAGE/boot.fat
rm -f "$fat"
truncate -s ${PART_MB}M "$fat"
mkfs.fat -F 32 -S 512 -s 1 -n BOOT --invariant "$fat" >/dev/null
mcopy -i "$fat" "$OUT/boot/boot.bin" "$OUT/boot/u-boot.img" ::/
img=$OUT/sd.img
truncate -s $((1 + PART_MB))M "$img"
# Fixed disk identifier so the image is reproducible (sfdisk picks a random one otherwise).
printf 'label: dos\nlabel-id: 0x4d495252\nstart=2048, size=%d, type=c, bootable\n' \
	$((PART_MB * 2048)) | sfdisk -q "$img"
dd if="$fat" of="$img" bs=1M seek=1 conv=notrunc,fsync status=none
mdir -i "$img@@1M" ::/
ls -l "$OUT/boot" "$img"
