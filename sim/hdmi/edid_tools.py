#!/usr/bin/env python3
"""EDID tools for the EDID proxy (rtl/hdmi/edid_proxy.v), stdlib only.

- Builders for test EDIDs (base block, CEA-861 extension, DTDs, data blocks)
  and the monitor EDIDs the bench serves (MONITORS).
- proxy_model(edid): bit-exact reference of what edid_proxy serves for a
  monitor EDID (None = falls back to the fixed edid.hex).
- check(served, name=...): independent property checker of a served EDID
  (raises AssertionError): checksums, header, every mode <= 1080p60 and
  15-148.5 MHz, RGB 8-bit only (no YCbCr, deep colour, 4:2:0, HF-VSDB),
  LPCM 2 ch 32/44.1/48 only, QS set, max TMDS <= 165 MHz, name preserved.

    sim/hdmi/edid_tools.py check FILE.bin|FILE.hex [--name NAME]
    sim/hdmi/edid_tools.py model FILE.bin    # print the proxied EDID as hex
    sim/hdmi/edid_tools.py dump FILE.bin
"""
import sys
from pathlib import Path

HEADER = bytes([0, 255, 255, 255, 255, 255, 255, 0])
MAX_EXT = 3            # extension blocks the proxy scans for the CEA block

# CEA-861 VICs the proxy keeps: progressive, <= 1920x1080, <= 60 Hz,
# 15-148.5 MHz, no pixel repetition beyond 1440-wide 480p/576p.
VIC_KEEP = {1, 2, 3, 4, 14, 15, 16, 17, 18, 19, 29, 30, 31, 32, 33, 34, 60, 61, 62,
            65, 66, 67, 68, 69, 72, 73, 74, 75, 76, 79, 80, 81, 82, 83}

# CEA-861-F VIC timings for the checker: vic -> (H, V, Hz, MHz, interlaced)
VIC_TIMING = {}


def _vics(vics, h, v, hz, mhz, il=False):
    for k, vic in enumerate(vics):
        VIC_TIMING[vic] = (h, v, hz[k] if isinstance(hz, list) else hz,
                           mhz[k] if isinstance(mhz, list) else mhz, il)


_vics([1], 640, 480, 60, 25.175)
_vics([2, 3], 720, 480, 60, 27)
_vics([4], 1280, 720, 60, 74.25)
_vics([5], 1920, 1080, 60, 74.25, True)
_vics([6, 7], 1440, 480, 60, 27, True)
_vics([8, 9], 1440, 240, 60, 27)
_vics([10, 11], 2880, 480, 60, 54, True)
_vics([12, 13], 2880, 240, 60, 54)
_vics([14, 15], 1440, 480, 60, 54)
_vics([16], 1920, 1080, 60, 148.5)
_vics([17, 18], 720, 576, 50, 27)
_vics([19], 1280, 720, 50, 74.25)
_vics([20], 1920, 1080, 50, 74.25, True)
_vics([21, 22], 1440, 576, 50, 27, True)
_vics([23, 24], 1440, 288, 50, 27)
_vics([25, 26], 2880, 576, 50, 54, True)
_vics([27, 28], 2880, 288, 50, 54)
_vics([29, 30], 1440, 576, 50, 54)
_vics([31], 1920, 1080, 50, 148.5)
_vics([32, 33, 34], 1920, 1080, [24, 25, 30], 74.25)
_vics([35, 36], 2880, 480, 60, 108)
_vics([37, 38], 2880, 576, 50, 108)
_vics([39], 1920, 1080, 50, 72, True)
_vics([40], 1920, 1080, 100, 148.5, True)
_vics([41], 1280, 720, 100, 148.5)
_vics([42, 43], 720, 576, 100, 54)
_vics([44, 45], 1440, 576, 100, 54, True)
_vics([46], 1920, 1080, 120, 148.5, True)
_vics([47], 1280, 720, 120, 148.5)
_vics([48, 49], 720, 480, 120, 54)
_vics([50, 51], 1440, 480, 120, 54, True)
_vics([52, 53], 720, 576, 200, 108)
_vics([54, 55], 1440, 576, 200, 108, True)
_vics([56, 57], 720, 480, 240, 108)
_vics([58, 59], 1440, 480, 240, 108, True)
_vics([60, 61, 62], 1280, 720, [24, 25, 30], [59.4, 74.25, 74.25])
_vics([63, 64], 1920, 1080, [120, 100], 297)
_vics([65, 66, 67, 68, 69, 70, 71], 1280, 720, [24, 25, 30, 50, 60, 100, 120],
      [59.4, 74.25, 74.25, 74.25, 74.25, 148.5, 148.5])
_vics([72, 73, 74, 75, 76, 77, 78], 1920, 1080, [24, 25, 30, 50, 60, 100, 120],
      [74.25, 74.25, 74.25, 148.5, 148.5, 297, 297])
_vics([79, 80, 81, 82, 83, 84, 85], 1680, 720, [24, 25, 30, 50, 60, 100, 120],
      [59.4, 59.4, 59.4, 82.5, 99, 165, 198])
_vics([86, 87, 88, 89, 90, 91, 92], 2560, 1080, [24, 25, 30, 50, 60, 100, 120],
      [99, 90, 118.8, 185.625, 198, 371.25, 495])
_vics([93, 94, 95, 96, 97], 3840, 2160, [24, 25, 30, 50, 60], [297, 297, 297, 594, 594])
_vics([98, 99, 100, 101, 102], 4096, 2160, [24, 25, 30, 50, 60], [297, 297, 297, 594, 594])
_vics([103, 104, 105, 106, 107], 3840, 2160, [24, 25, 30, 50, 60], [297, 297, 297, 594, 594])


# ------------------------------------------------------------------------------------ builders
def csum(b):
    return (-sum(b)) & 0xff


def dtd(pclk_khz, ha, hfp, hs, hbp, va, vfp, vs, vbp, il=False, flags=0x1e, hmm=0, vmm=0):
    """18-byte detailed timing descriptor (flags = byte 17 sync bits)."""
    hbl, vbl, p = hfp + hs + hbp, vfp + vs + vbp, pclk_khz // 10
    return bytes([p & 0xff, p >> 8, ha & 0xff, hbl & 0xff, ((ha >> 8) << 4) | (hbl >> 8),
                  va & 0xff, vbl & 0xff, ((va >> 8) << 4) | (vbl >> 8),
                  hfp & 0xff, hs & 0xff, ((vfp & 0xf) << 4) | (vs & 0xf),
                  ((hfp >> 8) << 6) | ((hs >> 8) << 4) | ((vfp >> 4) << 2) | (vs >> 4),
                  hmm & 0xff, vmm & 0xff, ((hmm >> 8) << 4) | (vmm >> 8), 0, 0,
                  (0x80 if il else 0) | flags])


DTD_1080P60 = dtd(148500, 1920, 88, 44, 148, 1080, 4, 5, 36)
DTD_1080P50 = dtd(148500, 1920, 528, 44, 148, 1080, 4, 5, 36)
DTD_720P60 = dtd(74250, 1280, 110, 40, 220, 720, 5, 5, 20)
DTD_480P60 = dtd(25175, 640, 16, 96, 48, 480, 10, 2, 33, flags=0x18)
DTD_1080I60 = dtd(74250, 1920, 88, 44, 148, 540, 2, 5, 15, il=True)
DTD_2160P60 = dtd(594000, 3840, 176, 88, 296, 2160, 8, 10, 72)
DTD_1440P60 = dtd(241500, 2560, 48, 32, 80, 1440, 3, 5, 33, flags=0x1a)
DTD_1200P60RB = dtd(154000, 1920, 48, 32, 80, 1200, 3, 6, 26, flags=0x1a)
DTD_1024P60 = dtd(108000, 1280, 48, 112, 248, 1024, 1, 3, 38)
DTD_1366X768 = dtd(85500, 1366, 70, 143, 213, 768, 3, 3, 24)
BUILTIN = [DTD_1080P60, DTD_720P60, DTD_480P60]        # same bytes as the RTL ROM


def text_desc(tag, s):
    b = s.encode()[:13]
    if len(b) < 13:
        b += b"\n" + b" " * (12 - len(b))
    return bytes([0, 0, 0, tag, 0]) + b


def range_desc(vmin, vmax, hmin, hmax, pclk_10mhz, kind=0x01, extra=b"\x0a" + b" " * 6):
    return bytes([0, 0, 0, 0xfd, 0, vmin, vmax, hmin, hmax, pclk_10mhz, kind]) + extra


DUMMY = bytes([0, 0, 0, 0x10]) + bytes(14)


def std(h, aspect, hz):
    """Standard timing pair; aspect 0 = 16:10, 1 = 4:3, 2 = 5:4, 3 = 16:9."""
    return bytes([h // 8 - 31, (aspect << 6) | (hz - 60)])


def base_block(descs, nexts, mfg="ABC", product=0x1234, version=(1, 3), video_in=0x80,
               features=0x0a, stds=(), est=(0x21, 0x08, 0x00), size=(53, 30)):
    b = bytearray(HEADER)
    m = ((ord(mfg[0]) - 64) << 10) | ((ord(mfg[1]) - 64) << 5) | (ord(mfg[2]) - 64)
    b += bytes([m >> 8, m & 0xff, product & 0xff, product >> 8, 1, 2, 3, 4, 10, 2024 - 1990,
                version[0], version[1]])
    b += bytes([video_in, size[0], size[1], 120, features])
    b += bytes([0xee, 0x91, 0xa3, 0x54, 0x4c, 0x99, 0x26, 0x0f, 0x50, 0x54])
    b += bytes(est)
    s = b"".join(stds)
    b += s + b"\x01\x01" * (8 - len(s) // 2)
    assert len(descs) == 4
    for d in descs:
        assert len(d) == 18
        b += d
    b += bytes([nexts])
    b += bytes([csum(b)])
    assert len(b) == 128
    return bytes(b)


def data_block(tag, payload):
    assert len(payload) < 32
    return bytes([(tag << 5) | len(payload)]) + bytes(payload)


def ext_block(ext_tag, payload):
    return data_block(7, bytes([ext_tag]) + bytes(payload))


def cea_block(blocks, dtds, flags=0xf0, native=1, rev=3):
    body = b"".join(blocks)
    e = bytearray([0x02, rev, 4 + len(body), flags | native]) + body
    for d in dtds:
        e += d
    assert len(e) <= 127, f"CEA block too long ({len(e)})"
    e += bytes(127 - len(e))
    e += bytes([csum(e)])
    return bytes(e)


def other_ext(tag):
    e = bytearray([tag, 0x12, 0x79, 0x00]) + bytes(123)
    e += bytes([csum(e)])
    return bytes(e)


def hdmi_vsdb(cec=0x1000, flags6=0x00, tmds_mhz=None, lat=None, ilat=None, video=None):
    p = bytearray([0x03, 0x0c, 0x00, cec >> 8, cec & 0xff])
    if tmds_mhz is not None or lat is not None or video is not None:
        p.append(flags6)
        p.append((tmds_mhz or 165) // 5)
        b8 = (0x80 if lat else 0) | (0x40 if ilat else 0) | (0x20 if video else 0)
        if lat or video:
            p.append(b8)
            if lat:
                p += bytes(lat)
            if ilat:
                p += bytes(ilat)
            if video:
                p += bytes(video)
    else:
        p.append(flags6)
    return data_block(3, p)


def sad(fmt, ch, rates, b2):
    return bytes([(fmt << 3) | (ch - 1), rates, b2])


# ------------------------------------------------------------------------------- test monitors
def mon_1080p():
    """24" 1080p60 HDMI monitor: EDID 1.3, YCbCr + deep colour + QY flags to strip, VIC 5
    (1080i) and a 1280x1024@75 / 1600x1200 standard timing to drop."""
    base = base_block([DTD_1080P60, DTD_1024P60, range_desc(56, 76, 30, 83, 17),
                       text_desc(0xfc, "PC-MON 24")], 1,
                      stds=[std(1680, 0, 60), std(1280, 2, 60), std(1280, 2, 75), std(1600, 1, 60),
                            std(1920, 3, 60), std(1440, 0, 60), std(1152, 1, 75)])
    cea = cea_block([
        data_block(2, [16 | 0x80, 4, 3, 2, 1, 5, 31, 19, 34]),
        data_block(1, sad(1, 2, 0x07, 0x07)),
        data_block(4, [0x01, 0x00, 0x00]),
        hdmi_vsdb(flags6=0xb8, tmds_mhz=225, lat=[21, 21]),     # AI, DC 36/30, Y444; 225 MHz
        ext_block(0, [0x80 | 0x35]),                            # VCDB QY=1, QS=0
    ], [DTD_720P60, DTD_1080I60], flags=0xf0, native=1)
    return base + cea


def mon_4k():
    """55" 4K TV: DTD 1 2160p60 (unsupported -> the 1080p60 DTD becomes preferred), 3
    extensions (DisplayID, CEA, second CEA: the CEA block needs the E-DDC segment pointer),
    4K VICs, YCbCr 4:2:0 video + capability map, HF-VSDB, deep colour, HDR, colorimetry,
    8-ch LPCM to 192 kHz, AC-3, E-AC-3, DTS, 5.1 speakers."""
    base = base_block([DTD_2160P60, DTD_1080P60, range_desc(24, 75, 15, 135, 60),
                       text_desc(0xfc, "TV-55UHD")], 3, mfg="TVS",
                      stds=[std(1920, 3, 60), std(1280, 3, 60), std(1280, 2, 60)])
    cea = cea_block([
        data_block(2, [97 | 0, 16 | 0x80, 4, 31, 19, 3, 34, 63, 64, 93, 94, 95, 96, 1, 32]),
        data_block(1, sad(1, 8, 0x7f, 0x07) + sad(2, 6, 0x07, 80) + sad(10, 8, 0x07, 0x01)
                   + sad(7, 6, 0x06, 192)),
        data_block(4, [0x0f, 0x00, 0x00]),
        hdmi_vsdb(flags6=0xf8, tmds_mhz=300, lat=[0, 0], video=[0x00, 0x20, 0x01, 0x02, 0x03, 0x04]),
        data_block(3, [0xd8, 0x5d, 0xc4, 0x01, 120, 0x8b, 0x07]),     # HF-VSDB, 600 MHz
        ext_block(0, [0x00 | 0x40 | 0x0f]),                           # VCDB QS=1 (already)
        ext_block(5, [0xc1, 0x00]),                                   # colorimetry BT.2020
        ext_block(6, [0x07, 0x01]),                                   # HDR static metadata
        ext_block(14, [96, 97]),                                      # YCbCr 4:2:0 video
        ext_block(15, [0x03]),                                        # 4:2:0 capability map
    ], [DTD_720P60, DTD_1080I60], flags=0xf0, native=2)
    cea2 = cea_block([data_block(2, [98, 99, 100])], [])
    return base + other_ext(0x70) + cea + cea2


def mon_dvi():
    """27" 1440p DVI-only monitor, EDID 1.4, no CEA extension: DTD 1 2560x1440 (241.5 MHz)
    and 1920x1200 RB (154 MHz) both unsupported -> builtin 1080p60 (std timing present);
    10 bpc + YCbCr feature flags (1.4 digital) to clear; CVT range limits."""
    base = base_block([DTD_1440P60, DTD_1200P60RB, text_desc(0xfc, "DVI QHD 27"),
                       range_desc(50, 75, 30, 90, 25, kind=0x04,
                                  extra=bytes([0x11, 0x00, 0x00, 0xf8, 0x30, 0x00, 0x00]))],
                      0, mfg="DVI", version=(1, 4), video_in=0xb1, features=0x3a,
                      stds=[std(1920, 3, 60), std(1920, 0, 60), std(1280, 2, 60), std(1024, 1, 75)])
    return base


def mon_bad_csum():
    e = bytearray(mon_1080p())
    e[127] ^= 0x01
    return bytes(e)


def mon_720p_tv():
    """1366x768 TV, CEA revision 3 with only basic audio flag and no audio/VCDB blocks."""
    base = base_block([DTD_1366X768, DTD_720P60, text_desc(0xfc, "HD READY TV"),
                       range_desc(49, 61, 26, 47, 8)], 1, mfg="HRT",
                      stds=[std(1280, 3, 60)])
    cea = cea_block([data_block(2, [4 | 0x80, 19, 1, 3, 18, 5, 20]),
                     hdmi_vsdb()], [DTD_720P60], flags=0x40, native=1)
    return base + cea


MONITORS = {
    "1080p": mon_1080p,
    "4k_tv": mon_4k,
    "dvi": mon_dvi,
    "bad_csum": mon_bad_csum,
    "720p_tv": mon_720p_tv,
}
NAMES = {"1080p": "PC-MON 24", "4k_tv": "TV-55UHD", "dvi": "DVI QHD 27", "720p_tv": "HD READY TV"}


# ------------------------------------------------------------------------------- reference model
def dtd_info(d):
    pclk = d[0] | (d[1] << 8)
    h = d[2] | ((d[4] >> 4) << 8)
    v = d[5] | ((d[7] >> 4) << 8)
    il = d[17] >> 7
    sup = pclk != 0 and 1500 <= pclk <= 14850 and 0 < h <= 1920 and 0 < v <= 1080 and not il
    return pclk, sup, (h, v, pclk)


def std_keep(b0, b1, old_aspect):
    asp, ref = b1 >> 6, b1 & 0x3f
    thr = [104 if old_aspect else 185, 149, 137, 209][asp]
    return b0 != 0 and b0 <= thr and (ref == 0 or (b0 <= 113 and ref <= 25))


def proxy_model(edid):
    """What edid_proxy serves for a monitor EDID: 256 bytes, or None (fixed edid.hex).
    Mirrors the RTL's reading and filtering exactly."""
    edid = bytes(edid)
    if len(edid) < 128:
        return None
    b = edid[:128]
    if sum(b) & 0xff or b[:8] != HEADER or b[18] != 1:
        return None
    cea = None
    for i in range(1, min(b[126], MAX_EXT) + 1):
        x = edid[128 * i:128 * i + 128]
        if len(x) < 128 or sum(x) & 0xff:
            return None
        if x[0] == 0x02:
            cea = x
            break
    raw = bytearray(b + (cea if cea else bytes(128)))
    out = bytearray(256)

    # pass 0: DTD candidates
    best = None                         # (key, addr)
    slot = []
    for s in range(4):
        a = 54 + 18 * s
        pclk, sup, key = dtd_info(raw[a:a + 18])
        slot.append(dict(isdtd=pclk != 0, sup=sup, rng=pclk == 0 and raw[a + 3] == 0xfd,
                         cvt=raw[a + 10] in (2, 4)))
        if sup and (best is None or key > best[0]):
            best = (key, a)
    cea_sup = []
    d_in = 0
    if cea:
        d_in = raw[130]
        if d_in != 0 and (d_in < 4 or d_in > 127):
            return None
        dd = 4 if d_in == 0 else d_in
        ca = 128 + dd
        while ca + 18 <= 255:
            pclk, sup, key = dtd_info(raw[ca:ca + 18])
            if pclk == 0:
                break
            cea_sup.append(sup)
            if sup and (best is None or key > best[0]):
                best = (key, ca)
            ca += 18

    # CEA pass
    svd16 = svd4 = False
    if cea:
        rev, f3 = raw[129], raw[131]
        dd = 4 if d_in == 0 else d_in
        end = 128 + (dd if rev >= 3 else 4)
        r, w = 132, 132
        rates = depths = 0
        lpcm = has_vcdb = False
        while r < end:
            hdr = raw[r]
            tag, ln = hdr >> 5, hdr & 31
            be = r + 1 + ln
            if be > end:
                return None
            p = raw[r + 1:be]
            hdmi = tag == 3 and ln >= 5 and p[:3] == b"\x03\x0c\x00"
            vcdb = tag == 7 and ln >= 2 and p[0] == 0
            if tag == 1:
                for i, x in enumerate(p):
                    if i % 3 == 0:
                        cur = ((x >> 3) & 15) == 1
                        lpcm |= cur
                    elif i % 3 == 1 and cur:
                        rates |= x & 7
                    elif cur:
                        depths |= x & 7
            elif tag in (2, 4) or hdmi or vcdb:
                hw, w = w, w + 1
                lim = 31
                for pi, x in enumerate(p, 1):
                    keep, val = True, x
                    if tag == 2:
                        v = x - 128 if 129 <= x <= 192 else x
                        keep = x not in (0, 128) and x < 193 and v in VIC_KEEP
                        if keep and v in (16, 76):
                            svd16 = True
                        if keep and v in (4, 69):
                            svd4 = True
                    elif tag == 4:
                        keep, val = pi <= 3, (1 if pi == 1 else 0)
                    elif tag == 7:
                        keep, val = pi <= 2, ((x | 0x40) & 0x7f if pi == 2 else x)
                        has_vcdb = True
                    else:
                        if pi == 6:
                            val = x & 0x81
                        elif pi == 7:
                            val = 33 if x == 0 or x > 33 else x
                        elif pi == 8:
                            val = x & 0xdf
                            lim = 8 + (2 if x & 0x80 else 0) + (2 if (x & 0xc0) == 0xc0 else 0)
                        keep = pi <= lim
                    if keep:
                        out[w] = val
                        w += 1
                if w == hw + 1:
                    w = hw
                else:
                    out[hw] = (tag << 5) | (w - hw - 1)
            r = be
        basic = bool(f3 & 0x40)
        if basic:
            rates |= 7
            depths |= 1
        if (lpcm or basic) and rates and w + 4 <= 255:
            out[w:w + 4] = bytes([0x23, 0x09, rates, depths or 1])
            w += 4
        if not has_vcdb and w + 3 <= 255:
            out[w:w + 3] = bytes([0xe2, 0x00, 0x40])
            w += 3
        dstart, kept = w, 0
        ca = 128 + (4 if d_in == 0 else d_in)
        for sup in cea_sup:
            if sup and w + 18 <= 255:
                out[w:w + 18] = raw[ca:ca + 18]
                w += 18
                kept += 1
            ca += 18
        out[128:132] = bytes([0x02, 0x03, dstart - 128, (f3 & 0xc0) | min(f3 & 15, kept)])

    # base pass
    v14d = raw[18] == 1 and raw[19] >= 4 and raw[20] & 0x80
    std1080 = std720 = False
    for o in range(0, 54):
        x = raw[o]
        if o == 20 and v14d:
            x = (x & 0x8f) | 0x20
        elif o == 24 and v14d:
            x &= ~0x18
        out[o] = x
    for o in range(38, 54, 2):
        b0, b1 = raw[o], raw[o + 1]
        std1080 |= (b0, b1) == (209, 0xc0)
        std720 |= (b0, b1) == (129, 0xc0)
        if std_keep(b0, b1, raw[19] < 3):
            out[o:o + 2] = bytes([b0, b1])
        else:
            out[o:o + 2] = b"\x01\x01"
    moved = slot[0]["isdtd"] and not slot[0]["sup"] and best is not None
    for s in range(4):
        a, sl = 54 + 18 * s, slot[s]
        if s == 0 and sl["isdtd"] and not sl["sup"]:
            if best is not None:
                d = raw[best[1]:best[1] + 18]
            else:
                d = BUILTIN[0 if (svd16 or std1080) else 1 if (svd4 or std720) else 2]
        elif sl["isdtd"]:
            d = raw[a:a + 18] if sl["sup"] and not (moved and best[1] == a) else DUMMY
        elif sl["rng"]:
            d = bytearray(raw[a:a + 18])
            d[9] = min(d[9], 15)
            if sl["cvt"]:
                d[10:18] = b"\x01\x0a" + b" " * 6
            d = bytes(d)
        else:
            d = raw[a:a + 18]
        out[a:a + 18] = d
    out[126] = 1 if cea else 0
    out[127] = csum(out[:127])
    out[255] = csum(out[128:255])
    return bytes(out)


# ------------------------------------------------------------------------------- checker
def descriptors(blk, start, count):
    return [blk[start + 18 * i:start + 18 * i + 18] for i in range(count)]


def name_of(edid):
    for d in descriptors(edid, 54, 4):
        if d[0] == 0 and d[1] == 0 and d[3] == 0xfc:
            return d[5:18].split(b"\n")[0].decode(errors="replace")
    return None


def check(served, name=None):
    """Assert the served EDID only advertises what the design supports."""
    e = bytes(served)
    assert len(e) >= 128
    b = e[:128]
    assert b[:8] == HEADER, "header"
    assert sum(b) & 0xff == 0, "base checksum"
    assert b[18] == 1, "version"
    n = b[126]
    assert n <= 1, f"{n} extension blocks (the proxy serves one)"

    def dtd_ok(d, where):
        pclk = d[0] | (d[1] << 8)
        h = d[2] | ((d[4] >> 4) << 8)
        v = d[5] | ((d[7] >> 4) << 8)
        assert 1500 <= pclk <= 14850, f"{where}: pixel clock {pclk / 100} MHz"
        assert h <= 1920 and v <= 1080, f"{where}: {h}x{v}"
        assert not d[17] & 0x80, f"{where}: interlaced"

    d0 = b[54:72]
    assert d0[0] or d0[1], "slot 1 is not a DTD (preferred timing)"
    for i, d in enumerate(descriptors(b, 54, 4)):
        if d[0] or d[1]:
            dtd_ok(d, f"base DTD {i}")
        elif d[3] == 0xfd:
            assert d[9] <= 15, f"range limits: max pixel clock {d[9] * 10} MHz"
            assert d[10] in (0, 1), "range limits: GTF2/CVT data left in"
    for i in range(8):
        b0, b1 = b[38 + 2 * i], b[39 + 2 * i]
        if (b0, b1) == (1, 1):
            continue
        h = (b0 + 31) * 8
        asp = b1 >> 6
        if asp == 0:
            vv = h if b[19] < 3 else h * 10 // 16
        else:
            vv = [None, h * 3 // 4, h * 4 // 5, h * 9 // 16][asp]
        hz = (b1 & 0x3f) + 60
        assert h <= 1920 and vv <= 1080, f"standard timing {h}x{vv}"
        assert hz <= 60 or (h <= 1152 and hz <= 85), f"standard timing {h}x{vv}@{hz}"
    if b[20] & 0x80 and b[19] >= 4:
        assert b[24] & 0x18 == 0, "EDID 1.4: YCbCr feature flags"
        assert (b[20] >> 4) & 7 == 2, "EDID 1.4: colour depth not 8 bpc"
    if name is not None:
        assert name_of(e) == name, f"name {name_of(e)!r} != {name!r}"
    if n == 0:
        return
    x = e[128:256]
    assert sum(x) & 0xff == 0, "extension checksum"
    assert x[0] == 0x02 and x[1] == 3, "CEA tag/revision"
    assert x[3] & 0x30 == 0, "YCbCr 4:4:4/4:2:2 flags"
    d = x[2]
    assert 4 <= d <= 127
    r = 4
    qs = False
    while r < d:
        tag, ln = x[r] >> 5, x[r] & 31
        p = x[r + 1:r + 1 + ln]
        assert r + 1 + ln <= d, "data block overruns d"
        if tag == 1:
            assert ln % 3 == 0
            for i in range(0, ln, 3):
                assert (p[i] >> 3) & 15 == 1, f"audio format {(p[i] >> 3) & 15} (not LPCM)"
                assert p[i] & 7 == 1, f"LPCM {(p[i] & 7) + 1} ch"
                assert p[i + 1] & ~7 == 0, "LPCM rate above 48 kHz"
                assert p[i + 2] & ~7 == 0 and p[i + 2], "LPCM sample sizes"
        elif tag == 2:
            for s in p:
                v = s & 0x7f if 129 <= s <= 192 else s
                assert v in VIC_TIMING, f"VIC {v} unknown"
                h, vv, hz, mhz, il = VIC_TIMING[v]
                assert h <= 1920 and vv <= 1080 and hz <= 60 and 15 <= mhz <= 148.5 and not il, \
                    f"VIC {v}: {h}x{vv}{'i' if il else 'p'}{hz} {mhz} MHz"
        elif tag == 3:
            assert p[:3] == b"\x03\x0c\x00", f"vendor block OUI {p[:3].hex()} (HF-VSDB?)"
            if ln >= 6:
                assert p[5] & 0x78 == 0, "deep colour flags"
            if ln >= 7:
                assert 0 < p[6] <= 33, f"max TMDS {p[6] * 5} MHz"
            if ln >= 8:
                assert not p[7] & 0x20, "HDMI_Video_present (HDMI VICs / 3D)"
        elif tag == 4:
            assert p == b"\x01\x00\x00", "speakers other than FL/FR"
        elif tag == 7:
            assert p[0] == 0, f"extended tag {p[0]} (only the VCDB is allowed)"
            qs = bool(p[1] & 0x40)
            assert not p[1] & 0x80, "QY set"
        else:
            raise AssertionError(f"data block tag {tag}")
        r += 1 + ln
    assert qs, "no VCDB with QS = 1"
    i = d
    while i + 18 <= 127 and (x[i] or x[i + 1]):
        dtd_ok(x[i:i + 18], f"CEA DTD at {i}")
        i += 18


def dump(e):
    print(f"version {e[18]}.{e[19]}, extensions {e[126]}, name {name_of(e)!r}")
    for i in range(0, len(e), 16):
        print(f"{i:03x}: " + " ".join(f"{x:02x}" for x in e[i:i + 16]))


def load(path):
    p = Path(path)
    if p.suffix == ".hex":
        return bytes(int(ln, 16) for ln in p.read_text().splitlines() if ln and not ln.startswith("//"))
    return p.read_bytes()


def selftest():
    fixed = load(Path(__file__).resolve().parents[2] / "rtl/hdmi/edid.hex")
    check(fixed, "FPGA MIRROR")
    for k, f in MONITORS.items():
        e = f()
        m = proxy_model(e)
        if k == "bad_csum":
            assert m is None
            continue
        check(m, NAMES[k])
        check(proxy_model(m), NAMES[k])            # a proxied EDID passes through cleanly


selftest()

if __name__ == "__main__":
    if len(sys.argv) >= 3 and sys.argv[1] in ("check", "model", "dump"):
        e = load(sys.argv[2])
        if sys.argv[1] == "check":
            nm = sys.argv[sys.argv.index("--name") + 1] if "--name" in sys.argv else None
            check(e, nm)
            print("OK")
        elif sys.argv[1] == "model":
            m = proxy_model(e)
            print("fallback (edid.hex)" if m is None else "\n".join(f"{x:02x}" for x in m))
        else:
            dump(e)
    else:
        for k, f in MONITORS.items():
            m = proxy_model(f())
            print(f"{k}: {'fallback' if m is None else 'proxied, name ' + repr(name_of(m))}")
