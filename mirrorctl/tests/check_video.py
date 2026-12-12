#!/usr/bin/env python3
"""Check a mirrorctl recording with video against the TS the (fake) board sent.

  check_video.py REC.mkv SRC.ts --range pc|tv [--x265] [--min-frames N] [--psnr DB]

Copy (default):
- the MKV has one H.264 and one FLAC (2 ch, 24 bit, 48 kHz) stream;
- its Matroska Colour element says Range (pc = 2 full, tv = 1 limited) and BT.709
  primaries/transfer/matrix (1/1/1);
- the H.264 is bit-exact: its NAL units (MKV -> Annex B) equal a contiguous run of the
  source's, starting with the SPS of an IDR access unit (AUDs, which ffmpeg's TS muxer adds
  and the board doesn't send, are ignored); the decoded frames' MD5s equal the source's for
  the same frames;
- the audio is sample-exact: the MKV's decoded PCM is a contiguous run of the source's;
- A/V sync is kept: (first video PTS - first audio PTS) in the MKV equals the source's for the
  same video frame and audio sample, within 1.5 ms (Matroska's 1 ms timestamps).
--x265: the video is HEVC instead; the HEVC bitstream's VUI says the same range and
  BT.709 (ffprobe of the raw .hevc); the decoded luma of the first frame against the
  source's (the recording must start at the source's first frame): PSNR >= --psnr and a
  least-squares slope of 1 +- 0.03, so the levels were not converted (a full -> limited
  squeeze would give a slope of 219/255 = 0.86 and a PSNR near 28 dB).
--all-frames N (with --x265; a joined x265 -> copy -> x265 recording): exactly N frames,
  PTS (sorted) continuous at the source's frame interval (+-1.5 ms), and every decoded
  frame i matches source frame i: PSNR >= --psnr and better than against source frames
  i-1 and i+1, so a lost, repeated or shifted frame anywhere (e.g. at the join) fails.
Prints the details and RESULT PASS/FAIL; exit status 1 on FAIL.
"""
import argparse
import math
import re
import subprocess
import sys


def run(cmd):
    return subprocess.run(cmd, capture_output=True, check=True).stdout


def ebml_colour(path):
    """The first video track's Colour element values {id: int} (Matroska EBML)."""
    d = open(path, "rb").read()

    def vint(i, mask=True):
        b = d[i]
        n = 1
        while n <= 8 and not b & (0x80 >> (n - 1)):
            n += 1
        v = b & (0xFF >> n) if mask else b
        for k in range(1, n):
            v = (v << 8) | d[i + k]
        return v, i + n, n

    masters = {0x18538067, 0x1654AE6B, 0xAE, 0xE0, 0x55B0}
    found = {}

    def walk(i, end, in_colour):
        while i < end:
            eid, j, _ = vint(i, False)
            size, k, n = vint(j)
            if size == (1 << (7 * n)) - 1:
                size = end - k
            if eid == 0x1F43B675:  # Cluster: tracks are done
                return True
            if eid in masters:
                if walk(k, k + size, eid == 0x55B0):
                    return True
                if eid == 0x55B0 and found:
                    return True
            elif in_colour:
                found[eid] = int.from_bytes(d[k:k + size], "big")
            i = k + size
        return False

    walk(0, len(d), False)
    return found


def probe_streams(path):
    out = run(["ffprobe", "-v", "error", "-show_streams", path]).decode()
    streams, cur = [], None
    for line in out.splitlines():
        if line == "[STREAM]":
            cur = {}
        elif line == "[/STREAM]":
            streams.append(cur)
        elif "=" in line and cur is not None:
            k, v = line.split("=", 1)
            cur[k] = v
    return streams


def nals(es):
    """NAL units of an Annex B stream, without AUDs (type 9)."""
    parts = re.split(b"\x00\x00\x01", es)
    out = []
    for p in parts[1:]:
        p = p.rstrip(b"\x00") if p.endswith(b"\x00") else p
        if p and p[0] & 0x1F != 9:
            out.append(p)
    return out


def packet_pts(path, sel):
    out = run(["ffprobe", "-v", "error", "-select_streams", sel, "-show_entries", "packet=pts_time",
               "-of", "csv=p=0", path]).decode()
    vals = [x.split(",")[0] for x in out.split()]
    return [float(x) for x in vals if x and x != "N/A"]


def frame_md5s(path, extra=()):
    out = run(["ffmpeg", "-v", "error", "-i", path, *extra, "-map", "0:v:0", "-f", "framemd5", "-"]).decode()
    return [line.split(",")[-1].strip() for line in out.splitlines() if line and not line.startswith("#")]


def pcm(path):
    return run(["ffmpeg", "-v", "error", "-i", path, "-map", "0:a:0", "-f", "s32le", "-"])


def luma_frames(path, n):
    """Y planes of the first n decoded frames, in the decoder's own format (no conversion)."""
    s = [x for x in probe_streams(path) if x.get("codec_type") == "video"][0]
    w, h = int(s["width"]), int(s["height"])
    raw = run(["ffmpeg", "-v", "error", "-i", path, "-map", "0:v:0", "-frames:v", str(n), "-f", "rawvideo", "-"])
    fs = w * h * 3 // 2
    return [raw[i:i + w * h] for i in range(0, len(raw) - fs + 1, fs)], s


def yplanes(path):
    """Y planes of all decoded frames (8-bit 4:2:0, the decoder's own format), w, h."""
    s = [x for x in probe_streams(path) if x.get("codec_type") == "video"][0]
    w, h = int(s["width"]), int(s["height"])
    raw = run(["ffmpeg", "-v", "error", "-i", path, "-map", "0:v:0", "-f", "rawvideo", "-"])
    fs = w * h * 3 // 2
    return [raw[i:i + w * h:13] for i in range(0, len(raw) - fs + 1, fs)]


def psnr(a, b):
    mse = sum((p - q) ** 2 for p, q in zip(a, b)) / len(a)
    return 99.0 if mse == 0 else 10 * math.log10(255 * 255 / mse)


def all_frames(rec, src, n, min_psnr, err):
    r, s = yplanes(rec), yplanes(src)
    if len(r) != n:
        err.append("%d frames decoded, want %d" % (len(r), n))
    worst, bad = 99.0, []
    for i, y in enumerate(r[:len(s)]):
        p = psnr(y, s[i])
        worst = min(worst, p)
        others = [psnr(y, s[j]) for j in (i - 1, i + 1) if 0 <= j < len(s)]
        if p < min_psnr or any(o >= p for o in others):
            bad.append(i)
    print("all frames: %d decoded (want %d), worst PSNR %.1f dB, %d frame(s) not matching their source frame%s" % (
        len(r), n, worst, len(bad), (" (first: %s)" % bad[:5]) if bad else ""))
    if bad:
        err.append("frames %s do not match their source frames" % bad[:5])
    pts = sorted(packet_pts(rec, "v:0"))
    sp = sorted(packet_pts(src, "v:0"))
    step = (sp[-1] - sp[0]) / (len(sp) - 1)
    gaps = [(i, b - a) for i, (a, b) in enumerate(zip(pts, pts[1:])) if abs(b - a - step) > 0.0015]
    print("pts: %d frames, %.3f..%.3f s, %d step(s) off %.4f s%s" % (
        len(pts), pts[0], pts[-1], len(gaps), step, (" (first: %s)" % gaps[:3]) if gaps else ""))
    if gaps:
        err.append("video PTS not continuous at %s" % gaps[:3])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("mkv")
    ap.add_argument("src")
    ap.add_argument("--range", choices=["pc", "tv"], required=True)
    ap.add_argument("--x265", action="store_true")
    ap.add_argument("--min-frames", type=int, default=10)
    ap.add_argument("--psnr", type=float, default=30.0)
    ap.add_argument("--all-frames", type=int)
    a = ap.parse_args()
    err = []

    streams = probe_streams(a.mkv)
    v = [s for s in streams if s.get("codec_type") == "video"]
    au = [s for s in streams if s.get("codec_type") == "audio"]
    want_codec = "hevc" if a.x265 else "h264"
    if len(v) != 1 or v[0].get("codec_name") != want_codec:
        err.append("video streams %s, want one %s" % ([s.get("codec_name") for s in v], want_codec))
    if len(au) != 1 or (au[0].get("codec_name"), au[0].get("channels"), au[0].get("sample_rate"),
                        au[0].get("bits_per_raw_sample")) != ("flac", "2", "48000", "24"):
        err.append("audio streams %s, want one flac/2/48000/24" % [
            (s.get("codec_name"), s.get("channels"), s.get("sample_rate"), s.get("bits_per_raw_sample")) for s in au])

    # container colour tags: Range 0x55B9, Matrix 0x55B1, Transfer 0x55BA, Primaries 0x55BB
    col = ebml_colour(a.mkv)
    want = {0x55B9: 2 if a.range == "pc" else 1, 0x55B1: 1, 0x55BA: 1, 0x55BB: 1}
    got = {k: col.get(k) for k in want}
    print("mkv Colour: range %s matrix %s transfer %s primaries %s" % (
        got[0x55B9], got[0x55B1], got[0x55BA], got[0x55BB]))
    if got != want:
        err.append("Matroska Colour %s, want %s" % (got, want))

    src_v_pts = packet_pts(a.src, "v:0")
    src_a_pts = packet_pts(a.src, "a:0")
    rec_v_pts = packet_pts(a.mkv, "v:0")
    rec_a_pts = packet_pts(a.mkv, "a:0")
    src_md5 = frame_md5s(a.src)

    first = None  # index of the recording's first frame in the source
    if not a.x265:
        src_es = run(["ffmpeg", "-v", "error", "-i", a.src, "-map", "0:v:0", "-c", "copy", "-f", "h264", "-"])
        rec_es = run(["ffmpeg", "-v", "error", "-i", a.mkv, "-map", "0:v:0", "-c", "copy", "-bsf:v",
                      "h264_mp4toannexb", "-f", "h264", "-"])
        sn, rn = nals(src_es), nals(rec_es)
        types = [x[0] & 0x1F for x in rn]
        if not rn or types[0] != 7:
            err.append("the recording's video does not start with an SPS (NAL types %s)" % types[:6])
        vcl = [t for t in types if t in (1, 5)]
        if vcl[:1] != [5]:
            err.append("the recording's first slice is not IDR (%s)" % vcl[:3])
        idr_i = types.index(5) if 5 in types else 0
        cands = [i for i, x in enumerate(sn) if x == rn[idr_i]] if rn else []
        exact = False
        if len(cands) == 1:
            off = cands[0] - idr_i
            exact = off >= 0 and sn[off:off + len(rn)] == rn
            first = sum(1 for x in sn[:off] if x[0] & 0x1F in (1, 5))
        print("h264: %d NAL units (%d frames) recorded, source %d; %s" % (
            len(rn), len(vcl), len(sn),
            "BIT-EXACT: a contiguous run of the source's from its frame %s" % first if exact
            else "NOT equal to any run of the source's NAL units"))
        if not exact:
            err.append("H.264 not bit-exact")
        rec_md5 = frame_md5s(a.mkv)
        if first is not None:
            same = src_md5[first:first + len(rec_md5)] == rec_md5
            print("decoded frames: %d, MD5s %s the source's frames %d.." % (
                len(rec_md5), "equal to" if same else "DIFFER from", first))
            if not same:
                err.append("decoded frames differ")
        nframes = len(vcl)
    else:
        hevc = run(["ffmpeg", "-v", "error", "-i", a.mkv, "-map", "0:v:0", "-c", "copy", "-f", "hevc", "-"])
        p = subprocess.run(["ffprobe", "-v", "error", "-f", "hevc", "-show_entries",
                            "stream=color_range,color_primaries,color_transfer,color_space", "-of",
                            "default=noprint_wrappers=1", "-"], input=hevc, capture_output=True, check=True)
        vui = dict(l.split("=", 1) for l in p.stdout.decode().split())
        print("hevc VUI: %s" % vui)
        want_vui = {"color_range": a.range, "color_primaries": "bt709", "color_transfer": "bt709",
                    "color_space": "bt709"}
        if vui != want_vui:
            err.append("HEVC VUI %s, want %s" % (vui, want_vui))
        nframes = len(rec_v_pts)
        # first frame = the source frame with the best match; x265 recordings here start at 0
        ys, _ = luma_frames(a.mkv, 3)
        ys_src, _ = luma_frames(a.src, 3)
        if ys and ys_src:
            y, ysrc = ys[0], ys_src[0]
            ys_, xs_ = y[::7], ysrc[::7]
            n = len(ys_)
            mse = sum((p - q) ** 2 for p, q in zip(ys_, xs_)) / n
            psnr = 99.0 if mse == 0 else 10 * math.log10(255 * 255 / mse)
            mx, my = sum(xs_) / n, sum(ys_) / n
            slope = sum((q - mx) * (p - my) for p, q in zip(ys_, xs_)) / sum((q - mx) ** 2 for q in xs_)
            print("luma frame 0: %d..%d (source %d..%d), PSNR %.1f dB, slope %.3f against the source" % (
                min(y), max(y), min(ysrc), max(ysrc), psnr, slope))
            if psnr < a.psnr:
                err.append("PSNR %.1f dB < %.1f" % (psnr, a.psnr))
            if abs(slope - 1) > 0.03:
                err.append("luma slope %.3f: the levels were converted" % slope)
        first = 0

    if a.all_frames:
        all_frames(a.mkv, a.src, a.all_frames, a.psnr, err)

    if nframes < a.min_frames:
        err.append("%d frames < %d" % (nframes, a.min_frames))

    # audio: sample-exact, a contiguous run of the source's
    ra, sa = pcm(a.mkv), pcm(a.src)
    k = sa.find(ra[:8 * 512]) if len(ra) >= 8 * 512 else -1
    exact = k >= 0 and k % 8 == 0 and sa[k:k + len(ra)] == ra
    print("audio: %d samples recorded, source %d; %s" % (
        len(ra) // 8, len(sa) // 8,
        "SAMPLE-EXACT from source sample %d" % (k // 8) if exact else "NOT a run of the source's samples"))
    if not exact:
        err.append("audio not sample-exact")

    # A/V sync: the offset between the first video frame and the first audio sample
    if exact and first is not None and rec_v_pts and rec_a_pts and first < len(src_v_pts):
        src_v = sorted(src_v_pts)[first]
        src_a = src_a_pts[0] + (k // 8) / 48000.0
        d_src = src_v - src_a
        d_rec = min(rec_v_pts) - rec_a_pts[0]
        print("A/V: video - audio start = %.4f s recorded, %.4f s in the source" % (d_rec, d_src))
        if abs(d_rec - d_src) > 0.0015:
            err.append("A/V offset changed by %.4f s" % (d_rec - d_src))

    for e in err:
        print("ERROR", e)
    print("RESULT", "FAIL" if err else "PASS")
    return 1 if err else 0


if __name__ == "__main__":
    sys.exit(main())
