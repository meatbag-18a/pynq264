#!/usr/bin/env python3
"""Writes the ROM images the HDMI RTL reads with $readmemh:

- tone_1k.hex: 1 kHz sine at 48 kHz (48 samples), 24-bit, -12 dBFS
- edid.hex: the 256-byte EDID the HDMI IN port presents (PLAN.md §5,
  Phase 2): EDID 1.3 base block + CEA-861 extension.
  * 1080p60 preferred (DTD 1), 720p60 (DTD 2); VICs 16 (native), 31, 4,
    19, 34, 33, 32, 1 (all <= 1080p60)
  * RGB 4:4:4 8-bit only (no YCbCr flags, no deep colour)
  * Video Capability Data Block with QS = 1 (selectable RGB quantization)
  * LPCM 2 ch, 32/44.1/48 kHz, 16/20/24 bit; speakers FL/FR
  * HDMI VSDB (so sources send HDMI with data islands), max TMDS 165 MHz
Run from anywhere; prints a short decode.
"""
import math
from pathlib import Path

HERE = Path(__file__).resolve().parent


def tone():
    amp = 0x200000
    lines = ["// 1 kHz sine at 48 kHz, 48 samples, 24-bit, -12 dBFS (gen_tables.py)"]
    for i in range(48):
        lines.append(f"{int(round(amp * math.sin(2 * math.pi * i / 48))) & 0xFFFFFF:06x}")
    (HERE / "tone_1k.hex").write_text("\n".join(lines) + "\n")


def dtd(pclk_khz, ha, hfp, hs, hb_back, va, vfp, vs, vb_back, hmm=800, vmm=450):
    hbl = hfp + hs + hb_back
    vbl = vfp + vs + vb_back
    p = pclk_khz // 10
    return bytes([
        p & 0xff, p >> 8,
        ha & 0xff, hbl & 0xff, ((ha >> 8) << 4) | (hbl >> 8),
        va & 0xff, vbl & 0xff, ((va >> 8) << 4) | (vbl >> 8),
        hfp & 0xff, hs & 0xff, ((vfp & 0xf) << 4) | (vs & 0xf),
        ((hfp >> 8) << 6) | ((hs >> 8) << 4) | ((vfp >> 4) << 2) | (vs >> 4),
        hmm & 0xff, vmm & 0xff, ((hmm >> 8) << 4) | (vmm >> 8),
        0, 0, 0x1e])      # digital separate sync, +H +V


def text_desc(tag, s):
    b = s.encode()[:13]
    if len(b) < 13:
        b += b"\n" + b" " * (12 - len(b))
    return bytes([0, 0, 0, tag, 0]) + b


def edid():
    b = bytearray(b"\x00\xff\xff\xff\xff\xff\xff\x00")
    mfg = ((ord("F") - 64) << 10) | ((ord("V") - 64) << 5) | (ord("M") - 64)   # "FVM"
    b += bytes([mfg >> 8, mfg & 0xff, 0x01, 0x00, 0, 0, 0, 0, 1, 2026 - 1990, 1, 3])
    b += bytes([0x80, 80, 45, 120, 0x0a])          # digital; 80x45 cm; gamma 2.2; RGB, preferred timing
    b += bytes([0xee, 0x91, 0xa3, 0x54, 0x4c, 0x99, 0x26, 0x0f, 0x50, 0x54])   # sRGB chromaticity
    b += bytes([0x20, 0x00, 0x00])                 # established: 640x480@60
    b += b"\x01\x01" * 8                           # no standard timings
    b += dtd(148500, 1920, 88, 44, 148, 1080, 4, 5, 36)
    b += dtd(74250, 1280, 110, 40, 220, 720, 5, 5, 20)
    b += bytes([0, 0, 0, 0xfd, 0, 23, 61, 15, 68, 15, 0, 0x0a]) + b" " * 6   # 23-61 Hz, 15-68 kHz, 150 MHz
    b += text_desc(0xfc, "FPGA MIRROR")
    b += bytes([1])                                # one extension
    b += bytes([(-sum(b)) & 0xff])
    assert len(b) == 128

    blocks = bytearray()
    vics = [16 | 0x80, 31, 4, 19, 34, 33, 32, 1]
    blocks += bytes([(2 << 5) | len(vics)]) + bytes(vics)
    blocks += bytes([(1 << 5) | 3, (1 << 3) | 1, 0x07, 0x07])        # LPCM 2ch, 32/44.1/48, 16/20/24
    blocks += bytes([(4 << 5) | 3, 0x01, 0x00, 0x00])                 # FL/FR
    blocks += bytes([(3 << 5) | 7, 0x03, 0x0c, 0x00, 0x10, 0x00, 0x00, 165 // 5])   # HDMI VSDB 1.0.0.0
    blocks += bytes([(7 << 5) | 2, 0x00, 0x40])                       # VCDB: QS=1
    e = bytearray([0x02, 0x03, 4 + len(blocks), 0x40 | 1])            # basic audio, 1 native DTD
    e += blocks
    e += bytes(127 - len(e))
    e += bytes([(-sum(e)) & 0xff])
    assert len(e) == 128
    out = bytes(b + e)
    lines = ["// 256-byte EDID for HDMI IN (gen_tables.py)"] + [f"{x:02x}" for x in out]
    (HERE / "edid.hex").write_text("\n".join(lines) + "\n")
    return out


def tmds_tables():
    """tmds_tables.vh: 1024-bit lookup constants for tmds_classify (a ROM
    is much shallower than re-deriving the encoder's decision in logic)."""
    def encode(d, cnt):
        n1d = bin(d).count("1")
        b = [(d >> i) & 1 for i in range(8)]
        xnor = n1d > 4 or (n1d == 4 and b[0] == 0)
        qm = [b[0]]
        for i in range(1, 8):
            v = qm[-1] ^ b[i]
            qm.append(1 - v if xnor else v)
        qm8 = 0 if xnor else 1
        n1 = sum(qm)
        q = sum(x << i for i, x in enumerate(qm))
        if cnt == 0 or n1 == 4:
            return ((1 - qm8) << 9) | (qm8 << 8) | (q if qm8 else (~q & 0xff))
        if (cnt > 0 and n1 > 4) or (cnt < 0 and n1 < 4):
            return (1 << 9) | (qm8 << 8) | (~q & 0xff)
        return (qm8 << 8) | q
    video = {encode(d, c) for d in range(256) for c in range(-10, 12, 2)}
    ctrl = {0b1101010100, 0b0010101011, 0b0101010100, 0b1010101011}
    terc = {0b1010011100, 0b1001100011, 0b1011100100, 0b1011100010, 0b0101110001, 0b0100011110,
            0b0110001110, 0b0100111100, 0b1011001100, 0b0100111001, 0b0110011100, 0b1011000110,
            0b1010001110, 0b1001110001, 0b0101100011, 0b1011000011}
    guard = {0b1011001100, 0b0100110011}
    legal = video | ctrl | terc | guard
    assert len(video) == 460
    vid = sum(1 << c for c in video)
    leg = sum(1 << c for c in legal)
    (HERE / "tmds_tables.vh").write_text(
        "// Generated by gen_tables.py. Bit c is set when 10-bit code c is ...\n"
        f"// ... a TMDS video code some disparity state produces ({len(video)} codes)\n"
        f"localparam [1023:0] TMDS_VIDEO_OK = 1024'h{vid:0256x};\n"
        f"// ... any legal symbol: video, control, TERC4 or guard band ({len(legal)} codes)\n"
        f"localparam [1023:0] TMDS_LEGAL = 1024'h{leg:0256x};\n")


# ---------------------------------------------------------------------------------------------
# RX MMCM reconfiguration (DRP, Xilinx XAPP888): one class per pixel-clock octave, VCO kept in
# 600..1200 MHz (-1 part). CLKOUT0 = serial clock (5x), CLKOUT1 = pixel clock (1x), DIVCLK 1,
# phase 0, duty 50 %, BANDWIDTH per MMCM_BANDWIDTHS (hdmi_rx_board MMCM_BW; one ROM per setting).
MMCM_CLASSES = [  # (name, Fin MHz range, CLKFBOUT_MULT, CLKOUT0_DIVIDE, CLKOUT1_DIVIDE)
    ("A", (120, 240), 5, 1, 5),
    ("B", (60, 120), 10, 2, 10),
    ("C", (30, 60), 20, 4, 20),
    ("D", (15, 30), 40, 8, 40),
]
# Lock and loop-filter settings by CLKFBOUT_MULT, from the pinned nextpnr's
# himbaechel/uarch/xilinx/mmcm_tables.cc (lk_table, filter_lookup_{optimized,high,low}: the
# XAPP888 tables), i.e. exactly what the bitstream writer (fasm.cc: TABLE[9:0] =
# filter_lookup_<BANDWIDTH>[MULT-1], LKTABLE = lk_table[MULT-1]) programs for the same MULT.
# The lock table does not depend on BANDWIDTH, and HIGH's filter table equals OPTIMIZED's
# (fasm.cc: "BANDWIDTH=HIGH programs the same filter as OPTIMIZED"), so a HIGH build programs
# the same MMCM bits as an OPTIMIZED one. LOW has its own (lower loop bandwidth) filter table.
MMCM_LK = {5: 0x73be8fa401, 10: 0xe73e8fa401, 20: 0xffdf4fa401, 40: 0xffcfafa401}
MMCM_FILT_BW = {
    "OPTIMIZED": {5: 0b1101011100, 10: 0b1111010100, 20: 0b1100000100, 40: 0b0011010000},
    "HIGH":      {5: 0b1101011100, 10: 0b1111010100, 20: 0b1100000100, 40: 0b0011010000},
    "LOW":       {5: 0b0010011100, 10: 0b0010010100, 20: 0b0010011000, 40: 0b0010110000},
}
MMCM_BANDWIDTHS = list(MMCM_FILT_BW)
MMCM_FILT = MMCM_FILT_BW["OPTIMIZED"]


def mmcm_counter(divide):
    """(high, low, edge, no_count) for an integer divide at 50 % duty, phase 0 (the same rule
    as nextpnr's calc_clkout_counter)."""
    if divide <= 1:
        return 1, 1, 0, 1
    half = max(2, min((2 * divide * 50000 + 50000) // 100000, 2 * divide - 1))
    return half // 2, divide - half // 2, half & 1, 0


def mmcm_drp_writes(mult, d0, d1, bw="OPTIMIZED"):
    """XAPP888 register writes (addr, mask of bits to KEEP, data) for one configuration."""
    def clk(addr, divide):
        h, l, e, n = mmcm_counter(divide)
        return [(addr, 0x1000, (0 << 13) | (h << 6) | l),        # reg1: phase_mux 0, high, low
                (addr + 1, 0xFC00, (e << 7) | (n << 6) | 0)]     # reg2: mx 0, edge, no_count, delay 0
    lk, fl = MMCM_LK[mult], MMCM_FILT_BW[bw][mult]
    bit = lambda v, i: (v >> i) & 1
    w = [(0x28, 0x0000, 0xFFFF)]                                 # power: all on
    w += clk(0x08, d0) + clk(0x0A, d1) + clk(0x14, mult)
    h, l, e, n = mmcm_counter(1)
    w += [(0x16, 0xC000, (e << 13) | (n << 12) | (h << 6) | l)]  # DIVCLK = 1
    w += [(0x18, 0xFC00, (lk >> 20) & 0x3FF),
          (0x19, 0x8000, (((lk >> 30) & 0x1F) << 10) | (lk & 0x3FF)),
          (0x1A, 0x8000, (((lk >> 35) & 0x1F) << 10) | ((lk >> 10) & 0x3FF))]
    w += [(0x4E, 0x66FF, (bit(fl, 9) << 15) | (bit(fl, 8) << 12) | (bit(fl, 7) << 11) | (bit(fl, 6) << 8)),
          (0x4F, 0x666F, (bit(fl, 5) << 15) | (bit(fl, 4) << 12) | (bit(fl, 3) << 11) | (bit(fl, 2) << 8)
           | (bit(fl, 1) << 7) | (bit(fl, 0) << 4))]
    return w


def mmcm_drp():
    """mmcm_drp.vh: one ROM function per BANDWIDTH, mmcm_drp_rom_<bw>, of
    {addr[6:0], keep_mask[15:0], data[15:0]} by {class, step} (mmcm_drp.v picks one by MMCM_BW)."""
    lines = ["// Generated by gen_tables.py: RX MMCM DRP writes (XAPP888) per pixel-clock class,",
             "// one ROM per MMCM BANDWIDTH (mmcm_drp_rom_optimized / _high / _low; only the loop",
             "// filter registers 0x4E/0x4F differ, and HIGH's equal OPTIMIZED's).",
             "// Entry {class[1:0], step[3:0]} = {addr[6:0], keep_mask[15:0], data[15:0]};",
             "// MMCM_DRP_STEPS writes per class.", ""]
    n = len(mmcm_drp_writes(*MMCM_CLASSES[0][2:]))
    lines.append(f"localparam integer MMCM_DRP_STEPS = {n};")
    for bw in MMCM_BANDWIDTHS:
        fn = f"mmcm_drp_rom_{bw.lower()}"
        rows = [mmcm_drp_writes(m, a, b, bw) for _, _, m, a, b in MMCM_CLASSES]
        lines.append(f"function [38:0] {fn};   // BANDWIDTH {bw}")
        lines.append("\tinput [5:0] i;")
        lines.append("\tcase (i)")
        for c, (cls, row) in enumerate(zip(MMCM_CLASSES, rows)):
            name, (lo, hi), m, a, b = cls
            lines.append(f"\t// class {c} ({name}): {lo}-{hi} MHz, MULT {m}, CLKOUT0 /{a}, CLKOUT1 /{b}")
            for k, (ad, mk, da) in enumerate(row):
                lines.append(f"\t6'd{c * 16 + k}: {fn} = {{7'h{ad:02x}, 16'h{mk:04x}, 16'h{da:04x}}};")
        lines += [f"\tdefault: {fn} = 39'd0;", "\tendcase", "endfunction", ""]
    (HERE / "mmcm_drp.vh").write_text("\n".join(lines))


if __name__ == "__main__":
    mmcm_drp()
    tmds_tables()
    tone()
    e = edid()
    print("edid.hex: 256 bytes, block sums", sum(e[:128]) & 0xff, sum(e[128:]) & 0xff)
    print("tone_1k.hex: 48 samples")
