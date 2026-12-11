#!/usr/bin/env python3
"""Xilinx .bit -> headerless, 32-bit byte-swapped .bin for U-Boot's Zynq SPL FIT `fpga` image.

U-Boot's zynqpl driver (drivers/fpga/zynqpl.c, zynq_load -> zynq_validate_bitstream) needs the
buffer to start exactly at the configuration data (8 dummy words, the bus-width pattern
0x000000BB 0x11220044, 2 dummy words, sync 0xAA995566); a .bit header in front fails with
"Bitstream is not validated yet". It accepts either byte order; the byte-swapped one (as
Xilinx bootgen writes .bin files) is what the PCAP DMA takes as is, so the SPL needn't rewrite
it in place. Also accepts an already headerless big-endian body (starting with 0xFFFFFFFF).

usage: bit2bin.py in.bit out.bin
"""
import struct
import sys

SYNC_PREFIX = b"\xff" * 32 + bytes.fromhex("000000bb11220044ffffffffffffffffaa995566")


def body(bit):
    if bit.startswith(b"\xff\xff\xff\xff"):
        return bit
    # Header: field 1 (16-bit length + bytes), then a 16-bit length (1) and keyed fields
    # 'a'-'d' (key, 16-bit length, string) up to 'e' (key, 32-bit length, data).
    (n,) = struct.unpack_from(">H", bit, 0)
    p = 2 + n
    (n,) = struct.unpack_from(">H", bit, p)
    p += 2
    if n != 1:
        sys.exit("bit2bin: not a .bit file (bad second header field)")
    while p < len(bit):
        key = bit[p:p + 1]
        p += 1
        if key == b"e":
            (n,) = struct.unpack_from(">I", bit, p)
            p += 4
            data = bit[p:p + n]
            if len(data) != n:
                sys.exit(f"bit2bin: truncated: 'e' says {n} bytes, {len(data)} present")
            return data
        if key not in (b"a", b"b", b"c", b"d"):
            sys.exit(f"bit2bin: unexpected header key {key!r} at {p - 1:#x}")
        (n,) = struct.unpack_from(">H", bit, p)
        sys.stderr.write(f"  {key.decode()}: {bit[p + 2:p + 2 + n].rstrip(b'\\0').decode(errors='replace')}\n")
        p += 2 + n
    sys.exit("bit2bin: no data field ('e') in .bit header")


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__.strip().splitlines()[-1])
    data = body(open(sys.argv[1], "rb").read())
    if not data.startswith(SYNC_PREFIX):
        sys.exit("bit2bin: data does not start with 8 dummy words + bus width + sync "
                 "(zynqpl would reject it)")
    if len(data) % 4:
        sys.exit(f"bit2bin: data length {len(data)} is not a multiple of 4")
    n = len(data) // 4
    swapped = struct.pack(f"<{n}I", *struct.unpack(f">{n}I", data))
    open(sys.argv[2], "wb").write(swapped)
    sys.stderr.write(f"  {len(data)} bytes of configuration data -> {sys.argv[2]}\n")


if __name__ == "__main__":
    main()
