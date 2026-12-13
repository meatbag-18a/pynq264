#!/usr/bin/env python3
"""Independent Python model of pump's MPEG-TS / SMPTE 302M bytes, for make pump-test.

  ts_model.py OUT.h            reference vectors as a C header (ts_test.c compares)
  ts_model.py --ffmpeg-check   also: the 302M packing equals ffmpeg's s302m encoder output

Written from ISO/IEC 13818-1 and SMPTE 302M as bit strings (MSB first), deliberately not
like ts.c / s302m.c (shift-and-mask). The ffmpeg check encodes the same PCM with ffmpeg's
s302m encoder into MPEG-TS and compares the PES payloads byte for byte (ffmpeg sets only the
F bit, on every 192nd frame from the first, so the model packs with V = U = C = 0)."""
import os
import shutil
import struct
import subprocess
import sys
import tempfile


class Bits:
    def __init__(self):
        self.s = []

    def put(self, n, v):
        for i in range(n - 1, -1, -1):
            self.s.append((v >> i) & 1)

    def bytes(self):
        assert len(self.s) % 8 == 0
        return bytes(int("".join(map(str, self.s[i:i + 8])), 2) for i in range(0, len(self.s), 8))


def crc32(data):
    crc = 0xFFFFFFFF
    for byte in data:
        for i in range(7, -1, -1):
            bit = (byte >> i) & 1
            top = (crc >> 31) & 1
            crc = (crc << 1) & 0xFFFFFFFF
            if top ^ bit:
                crc ^= 0x04C11DB7
    return crc


def ts_hdr(b, pid, pusi, afc, cc):
    b.put(8, 0x47); b.put(1, 0); b.put(1, pusi); b.put(1, 0); b.put(13, pid)
    b.put(2, 0); b.put(2, afc); b.put(4, cc)


def psi_packet(pid, cc, section):
    b = Bits()
    ts_hdr(b, pid, 1, 1, cc)
    b.put(8, 0)
    body = section + struct.pack(">I", crc32(section))
    return b.bytes() + body + b"\xff" * (188 - 5 - len(body))


def pat(cc):
    b = Bits()
    b.put(8, 0); b.put(1, 1); b.put(1, 0); b.put(2, 3); b.put(12, 13)
    b.put(16, 1); b.put(2, 3); b.put(5, 0); b.put(1, 1); b.put(8, 0); b.put(8, 0)
    b.put(16, 1); b.put(3, 7); b.put(13, 0x1000)
    return psi_packet(0, cc, b.bytes())


def pmt(cc, version, hz, video=False):
    """video: the H.264 stream (stream_type 0x1B, PID 0x100, no descriptors) comes first"""
    desc = bytes([0x05, 4]) + b"BSSD" + bytes([0xE5, 8]) + b"PMAI" + struct.pack(">I", hz)
    v = Bits()
    if video:
        v.put(8, 0x1B); v.put(3, 7); v.put(13, 0x100); v.put(4, 15); v.put(12, 0)
    vb = v.bytes() if video else b""
    b = Bits()
    b.put(8, 2); b.put(1, 1); b.put(1, 0); b.put(2, 3); b.put(12, 9 + len(vb) + 5 + len(desc) + 4)
    b.put(16, 1); b.put(2, 3); b.put(5, version); b.put(1, 1); b.put(8, 0); b.put(8, 0)
    b.put(3, 7); b.put(13, 0x101); b.put(4, 15); b.put(12, 0)
    a = Bits()
    a.put(8, 6); a.put(3, 7); a.put(13, 0x101); a.put(4, 15); a.put(12, len(desc))
    return psi_packet(0x1000, cc, b.bytes() + vb + a.bytes() + desc)


def h264hdr_mod():
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..",
                                    "sim", "hardh264"))
    import h264hdr
    return h264hdr


def video_pes(pts, idr, hdr, nal):
    """H.264 PES of one access unit: stream_id 0xE0, PES_packet_length 0, alignment, PTS only,
    0-3 stuffing bytes so that (first packet's adaptation field + PES header + AUD + SPS/PPS)
    is a multiple of 4, then AUD, SPS/PPS (IDR) and the slice NAL."""
    aud = h264hdr_mod().aud(idr)
    stuff = -((2 if idr else 0) + 14 + len(aud) + len(hdr)) % 4
    b = Bits()
    b.put(24, 1); b.put(8, 0xE0); b.put(16, 0)
    b.put(2, 2); b.put(2, 0); b.put(1, 0); b.put(1, 1); b.put(1, 0); b.put(1, 0)
    b.put(2, 2); b.put(6, 0); b.put(8, 5 + stuff)
    return b.bytes() + pts_field(pts) + b"\xff" * stuff + aud + hdr + nal


def video_packets(cc, pes, idr):
    """TS packets of one video PES: RAI in the first packet's adaptation field for an IDR,
    stuffing in the adaptation field of the last packet"""
    out = []
    off = 0
    while off < len(pes):
        first = off == 0
        rai = first and idr
        room = 184 - (2 if rai else 0)
        take = min(room, len(pes) - off)
        af_len = 184 - take                         # incl. its length byte
        b = Bits()
        ts_hdr(b, 0x100, 1 if first else 0, 3 if af_len else 1, cc)
        h = b.bytes()
        if af_len == 1:
            h += bytes([0])
        elif af_len:
            h += bytes([af_len - 1, 0x40 if rai else 0]) + b"\xff" * (af_len - 2)
        out.append(h + pes[off:off + take])
        assert len(out[-1]) == 188
        off += take
        cc = (cc + 1) & 15
    return out, cc


# video access units for ts_test.c: (idr, slice NAL length, PTS); the lengths make the last
# packet's adaptation field 1 byte, 2 bytes, long, and the whole AU fit one packet
VIDEO_AUS = [(1, 1000, 0x1ABCDEF01), (0, 500, 0x1ABCDF6B9), (0, 184 + 183 - 20, 3000),
             (0, 184 + 182 - 20, 6000), (0, 10, 9000), (1, 5000, 12000), (0, 163, 15000)]


def video_nal(idr, n, seed):
    body = bytes(((i * 7 + seed) & 0xFF) | 1 for i in range(n - 5))
    return b"\x00\x00\x00\x01" + bytes([0x65 if idr else 0x41]) + body


def pcr_field(base, ext=0):
    b = Bits()
    b.put(33, base); b.put(6, 0x3F); b.put(9, ext)
    return b.bytes()


def pts_field(pts):
    b = Bits()
    b.put(4, 2); b.put(3, pts >> 30); b.put(1, 1); b.put(15, (pts >> 15) & 0x7FFF); b.put(1, 1)
    b.put(15, pts & 0x7FFF); b.put(1, 1)
    return b.bytes()


def null_packet():
    b = Bits()
    ts_hdr(b, 0x1FFF, 0, 1, 0)
    return b.bytes() + b"\xff" * 184


def pcr_only(pid, cc, base):
    b = Bits()
    ts_hdr(b, pid, 0, 2, cc)
    return b.bytes() + bytes([183, 0x10]) + pcr_field(base) + b"\xff" * (188 - 12)


def aes3(words):
    """SMPTE 302M payload for FIFO sample words (see s302m.h for the flag bits)"""
    b = Bits()
    b.put(16, 7 * len(words)); b.put(2, 0); b.put(8, 0); b.put(2, 2); b.put(4, 0)
    for w in words:
        lft, rgt = w & 0xFFFFFF, (w >> 24) & 0xFFFFFF
        f = [(w >> (48 + i)) & 1 for i in range(11)]
        bad = f[10]
        for i in range(24):
            b.put(1, (lft >> i) & 1)
        b.put(1, f[1] | f[4] | bad); b.put(1, f[2]); b.put(1, f[3]); b.put(1, f[0])
        for i in range(24):
            b.put(1, (rgt >> i) & 1)
        b.put(1, f[5] | f[8] | bad); b.put(1, f[6]); b.put(1, f[7]); b.put(1, 0)
    return b.bytes()


def pes(pts, payload):
    return b"\x00\x00\x01\xbd" + struct.pack(">H", 8 + len(payload)) + bytes([0x84, 0x80, 5]) + \
        pts_field(pts) + payload


def ts_packets(pid, cc, data, pcr_first=None):
    """Packetize one PES; PCR (if any) in the first packet; stuffing in the last."""
    out = []
    off = 0
    first = True
    while off < len(data):
        af = b""
        if first and pcr_first is not None:
            af = bytes([0x10]) + pcr_field(pcr_first)
        room = 184 - (len(af) + 1 if af else 0)
        take = min(room, len(data) - off)
        if take < room or af:
            need = 184 - take                      # adaptation field total incl. length byte
            if need == 1:
                afield = bytes([0])
            else:
                body = af if af else bytes([0])
                afield = bytes([need - 1]) + body + b"\xff" * (need - 1 - len(body))
            afc = 3
        else:
            afield = b""
            afc = 1
        b = Bits()
        ts_hdr(b, pid, 1 if first else 0, afc, cc)
        out.append(b.bytes() + afield + data[off:off + take])
        assert len(out[-1]) == 188
        off += take
        cc = (cc + 1) & 15
        first = False
    return out


def test_words(n, seed, flags=True):
    x = seed
    ws = []
    for i in range(n):
        x ^= (x << 13) & 0xFFFFFFFF; x ^= x >> 17; x ^= (x << 5) & 0xFFFFFFFF
        lft = x & 0xFFFFFF
        x ^= (x << 13) & 0xFFFFFFFF; x ^= x >> 17; x ^= (x << 5) & 0xFFFFFFFF
        rgt = x & 0xFFFFFF
        fl = (x >> 8) & 0x7FF if flags else (1 if i % 192 == 0 else 0)
        ws.append(lft | rgt << 24 | fl << 48)
    return ws


def c_bytes(name, data):
    s = "static const uint8_t %s[%d] = {" % (name, len(data))
    for i, x in enumerate(data):
        s += ("\n\t" if i % 16 == 0 else " ") + "0x%02x," % x
    return s + "\n};\n"


def c_u64(name, ws):
    return "static const uint64_t %s[%d] = {\n%s\n};\n" % (
        name, len(ws), ",\n".join("\t0x%016xull" % w for w in ws))


def gen_header(path):
    blk = test_words(192, 0xC0FFEE)
    short = test_words(5, 0xBEEF)
    p192 = pes(0x1ABCDEF01, aes3(blk))
    p5 = pes(12345, aes3(short))
    out = ["/* generated by sw/pump/test/ts_model.py: do not edit */\n#include <stdint.h>\n"]
    out.append("#define V_CRC_123456789 0x%08xu\n" % crc32(b"123456789"))
    out.append(c_bytes("v_pat_cc3", pat(3)))
    out.append(c_bytes("v_pmt_cc5_v2_44k", pmt(5, 2, 44100)))
    out.append(c_bytes("v_null", null_packet()))
    out.append(c_bytes("v_pcr_only", pcr_only(0x101, 9, 0x1FFFFFFFF)))
    out.append(c_bytes("v_pcr_field", pcr_field(0x123456789 & ((1 << 33) - 1), 0)))
    out.append(c_bytes("v_pts_field", pts_field(0x1ABCDEF01)))
    out.append(c_u64("v_blk192", blk))
    out.append(c_u64("v_blk5", short))
    out.append(c_bytes("v_pes192", p192))
    out.append(c_bytes("v_pes5", p5))
    out.append(c_bytes("v_ts192", b"".join(ts_packets(0x101, 14, p192, pcr_first=0x100000000))))
    out.append(c_bytes("v_ts5", b"".join(ts_packets(0x101, 2, p5))))
    # a PES whose last chunk leaves exactly 1 (lone length byte) or 2 bytes of adaptation field
    for name, n in (("v_pes_af1", 183 + 184 - 14), ("v_pes_af2", 182 + 184 - 14)):
        data = bytes((i * 7) & 0xFF for i in range(14, n + 14))
        p = b"\x00\x00\x01\xbd" + struct.pack(">H", 8 + len(data)) + bytes([0x84, 0x80, 5]) + \
            pts_field(1) + data
        out.append(c_bytes(name, p))
        out.append(c_bytes(name.replace("pes", "ts"), b"".join(ts_packets(0x101, 0, p))))
    out.append(h264_vectors())
    out.append(c_bytes("v_pmt_video_cc7", pmt(7, 0, 48000, video=True)))
    hdr = venc_hdr()
    pk = []
    cc = 0
    for k, (idr, n, pts) in enumerate(VIDEO_AUS):
        p, cc = video_packets(cc, video_pes(pts, idr, hdr if idr else b"", video_nal(idr, n, k)),
                              idr)
        pk += p
    out.append("#define V_VIDEO_AUS %d\nstatic const uint32_t v_video_au[][3] = {%s};\n" % (
        len(VIDEO_AUS), ", ".join("{%d, %d, 0x%xu}" % (i, n, p & 0xFFFFFFFF)
                                   for i, n, p in VIDEO_AUS)))
    out.append("#define V_VIDEO_AU_PTS_HI {%s}\n" % ", ".join(str(p >> 32) for _, _, p in VIDEO_AUS))
    out.append(c_bytes("v_video_ts", b"".join(pk)))
    with open(path, "w") as f:
        f.write("".join(out))


# SPS/PPS/AUD configurations checked against sw/pump/h264hdr.c (Phase 7): width, height,
# full_range, bt709, deblocking_off, chroma_sample_loc_type (-1: not signalled, the default).
# 1920x1080 crops 8 rows; 640x360 and 320x180 crop 8 and 12; 1366x768 crops 10 columns;
# 16x16 is the smallest picture. Type 1 is what the PS writes (venc.c), 0 and 5 the other
# ue(v) lengths.
H264_CFGS = [(1920, 1080, 1, 1, 1, -1), (1920, 1080, 0, 1, 1, -1), (1920, 1080, 1, 0, 0, -1),
             (1280, 720, 1, 1, 1, -1), (640, 360, 0, 0, 1, -1), (320, 180, 1, 1, 1, -1),
             (1366, 768, 1, 1, 0, -1), (176, 144, 0, 1, 1, -1), (16, 16, 1, 1, 1, -1),
             (1920, 2032, 1, 1, 1, -1),
             (1920, 1080, 1, 1, 1, 1), (1920, 1080, 0, 1, 1, 1), (320, 180, 1, 0, 1, 1),
             (16, 16, 0, 0, 0, 1), (1280, 720, 1, 1, 1, 0), (1366, 768, 1, 1, 1, 5)]


def venc_hdr():
    """The SPS+PPS venc.c writes for 1920x1080 full range: BT.709, chroma type 1, loop filter
    off in the slices"""
    hh = h264hdr_mod()
    return hh.sps(1920, 1080, num_ref_frames=1, chroma_loc=1) + hh.pps(deblocking_off=True)


def h264_vectors():
    """SPS+PPS bytes from sim/hardh264/h264hdr.py, the reference the C writer must match"""
    h264hdr = h264hdr_mod()
    s = ["struct h264_vec { uint16_t w, h; uint8_t full, bt709, dbk; int8_t cl; uint8_t len; "
         "uint8_t b[64]; };\nstatic const struct h264_vec v_h264[] = {\n"]
    for w, h, full, bt, dbk, cl in H264_CFGS:
        b = h264hdr.sps(w, h, full_range=bool(full), bt709=bool(bt), num_ref_frames=1,
                        chroma_loc=None if cl < 0 else cl) + \
            h264hdr.pps(deblocking_off=bool(dbk))
        assert len(b) <= 64
        s.append("\t{ %d, %d, %d, %d, %d, %d, %d, { %s } },\n" % (
            w, h, full, bt, dbk, cl, len(b), ", ".join("0x%02x" % x for x in b)))
    s.append("};\n")
    s.append(c_bytes("v_aud_idr", h264hdr.aud(True)))
    s.append(c_bytes("v_aud_p", h264hdr.aud(False)))
    s.append(c_bytes("v_hdr_venc", venc_hdr()))
    return "".join(s)


def ffmpeg_check():
    """302M packing of 1000 frames vs ffmpeg's encoder (s32 input, 24 significant bits)."""
    if not shutil.which("ffmpeg"):
        print("ts_model: ffmpeg not installed, 302M encoder cross-check skipped")
        return 0
    ws = test_words(960 * 5, 0x5EED, flags=False)
    with tempfile.TemporaryDirectory() as d:
        raw = os.path.join(d, "in.raw")
        ts = os.path.join(d, "out.ts")
        with open(raw, "wb") as f:
            for w in ws:
                f.write(struct.pack("<II", (w & 0xFFFFFF) << 8, ((w >> 24) & 0xFFFFFF) << 8))
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "s32le", "-ar", "48000", "-ac", "2",
                        "-i", raw, "-c:a", "s302m", "-strict", "-2", "-f", "mpegts", ts],
                       check=True)
        data = open(ts, "rb").read()
    # reassemble PES payloads on the audio PID (the one that isn't PAT/PMT/SDT)
    pids = {}
    for i in range(0, len(data), 188):
        p = data[i:i + 188]
        pid = ((p[1] & 0x1F) << 8) | p[2]
        if pid in (0, 0x11, 0x1000, 0x1FFF):
            continue
        afc = (p[3] >> 4) & 3
        k = 4 + (1 + p[4] if afc & 2 else 0)
        if p[1] & 0x40:
            pids.setdefault(pid, []).append(bytearray())
        pids[pid][-1] += p[k:]
    pays = [bytes(x[9 + x[8]:]) for x in next(iter(pids.values()))]
    got = b"".join(x[4:] for x in pays)
    want = aes3(ws)[4:]
    n = min(len(got), len(want))
    ok = n > 0 and got[:n] == want[:n] and all(
        struct.unpack(">H", x[:2])[0] == len(x) - 4 and x[2:4] == b"\x00\x20" for x in pays)
    print("ts_model: 302M packing vs ffmpeg's s302m encoder: %d frames, %s" % (
        n // 7, "IDENTICAL" if ok else "DIFFERENT"))
    if not ok:
        for i in range(0, n, 7):
            if got[i:i + 7] != want[i:i + 7]:
                print("  frame %d: ffmpeg %s model %s" % (i // 7, got[i:i + 7].hex(),
                                                         want[i:i + 7].hex()))
                break
    return 0 if ok else 1


if __name__ == "__main__":
    rc = 0
    args = sys.argv[1:]
    if "--ffmpeg-check" in args:
        args.remove("--ffmpeg-check")
        rc = ffmpeg_check()
    if args:
        gen_header(args[0])
    sys.exit(rc)
