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


def pmt(cc, version, hz):
    desc = bytes([0x05, 4]) + b"BSSD" + bytes([0xE5, 8]) + b"PMAI" + struct.pack(">I", hz)
    b = Bits()
    b.put(8, 2); b.put(1, 1); b.put(1, 0); b.put(2, 3); b.put(12, 9 + 5 + len(desc) + 4)
    b.put(16, 1); b.put(2, 3); b.put(5, version); b.put(1, 1); b.put(8, 0); b.put(8, 0)
    b.put(3, 7); b.put(13, 0x101); b.put(4, 15); b.put(12, 0)
    b.put(8, 6); b.put(3, 7); b.put(13, 0x101); b.put(4, 15); b.put(12, len(desc))
    return psi_packet(0x1000, cc, b.bytes() + desc)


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
    with open(path, "w") as f:
        f.write("".join(out))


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
