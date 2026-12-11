#!/usr/bin/env python3
"""Check a mirrorctl recording against the TS it was made from (stdlib + ffmpeg/ffprobe).

  check_mkv.py REC.mkv REC.ts HZ

- ffprobe: one FLAC audio stream, 2 channels, HZ, 24 bits per sample;
- the MKV's decoded PCM (s32le) equals ffmpeg's decode of the TS sample for sample (the TS
  itself is checked bit-exact against the synthetic source by sw/pump/test/check_ts.py);
- the MKV's duration matches its sample count at HZ (the timestamps aren't stretched by the
  relabel).
"""
import subprocess
import sys


def probe(path):
    out = subprocess.run(["ffprobe", "-v", "error", "-show_streams", "-show_format", path],
                         capture_output=True, text=True, check=True).stdout
    streams, fmt, cur = [], {}, None
    for line in out.splitlines():
        if line in ("[STREAM]", "[FORMAT]"):
            cur = {}
        elif line == "[/STREAM]":
            streams.append(cur)
        elif line == "[/FORMAT]":
            fmt = cur
        elif "=" in line and cur is not None:
            k, v = line.split("=", 1)
            cur[k] = v
    return streams, fmt


def pcm(path, extra=()):
    return subprocess.run(["ffmpeg", "-v", "error", "-i", path, *extra, "-map", "0:a:0",
                           "-f", "s32le", "-"], capture_output=True, check=True).stdout


def main():
    mkv, ts, hz = sys.argv[1], sys.argv[2], int(sys.argv[3])
    err = []
    streams, fmt = probe(mkv)
    if len(streams) != 1:
        err.append("%d streams" % len(streams))
    s = streams[0] if streams else {}
    got = (s.get("codec_name"), s.get("channels"), s.get("sample_rate"), s.get("bits_per_raw_sample"))
    want = ("flac", "2", str(hz), "24")
    if got != want:
        err.append("stream %s, want %s" % (got, want))
    a, b = pcm(mkv), pcm(ts)
    n = len(a) // 8
    if a != b:
        err.append("PCM differs from the TS decode (%d vs %d bytes)" % (len(a), len(b)))
    if n == 0:
        err.append("no audio")
    dur = float(fmt.get("duration", "0"))
    if abs(dur - n / hz) > 0.12:   # one FLAC frame (4608 samples) of slack
        err.append("duration %.3f s for %d samples = %.3f s" % (dur, n, n / hz))
    print("mkv: %s, %d samples (%.3f s), duration %.3f s, PCM %s the TS decode%s" % (
        "/".join(x or "?" for x in got), n, n / hz, dur,
        "equal to" if a == b else "DIFFERENT from", " -> BIT-EXACT" if a == b and n else ""))
    for e in err:
        print("ERROR", e)
    print("RESULT", "FAIL" if err else "PASS")
    return 1 if err else 0


if __name__ == "__main__":
    sys.exit(main())
