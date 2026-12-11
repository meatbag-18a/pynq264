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


if __name__ == "__main__":
    tmds_tables()
    tone()
    e = edid()
    print("edid.hex: 256 bytes, block sums", sum(e[:128]) & 0xff, sum(e[128:]) & 0xff)
    print("tone_1k.hex: 48 samples")
