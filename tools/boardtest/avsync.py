#!/usr/bin/env python3
"""A/V sync test clip and checker for the mode A board test (stdlib + ffmpeg/ffprobe).

  avsync.py gen OUT.mkv [--seconds 60]
      1920x1080 60 fps black video with a full-frame white flash in the first 2 frames of every second
      (so a 30 fps capture, every second frame, still sees one), and 48 kHz stereo audio with a 1 kHz
      beep in the first 50 ms of every second. Loop it in the player for longer recordings.
  avsync.py check REC.ts [--max-early-ms 45] [--max-late-ms 125]
      Finds every flash (frame mean luma rising through mid grey) and every beep onset (the end of a
      silence, ffmpeg silencedetect) in the recording, on the stream's own timestamps (-copyts: the
      board's PTS), pairs each flash with the nearest beep within 0.5 s, and reports the audio-minus-
      video offset: count, mean, min, max, and its drift over the recording (least squares, ms per
      hour). PASS when every offset is within -max-early .. +max-late ms (defaults: ITU-R BT.1359's
      detectability limits, audio 45 ms early to 125 ms late) and fewer than 1 % of the seconds have
      no pair. The video detection is quantised to the capture frame time (33 ms at 30 fps).
"""
import subprocess
import sys


def gen(out, seconds):
    v = ("color=c=black:s=1920x1080:r=60:d=%d,"
         "drawbox=x=0:y=0:w=iw:h=ih:color=white:t=fill:enable='lt(mod(t\\,1)\\,2/60)'" % seconds)
    a = ("aevalsrc='if(lt(mod(t\\,1)\\,0.05)\\,0.5*sin(2*PI*1000*t)\\,0)|if(lt(mod(t\\,1)\\,0.05)\\,"
         "0.5*sin(2*PI*1000*t)\\,0)':s=48000:d=%d" % seconds)
    subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", v, "-f", "lavfi",
                    "-i", a, "-c:v", "libx264", "-preset", "veryfast", "-crf", "18", "-pix_fmt", "yuv420p",
                    "-c:a", "pcm_s16le", out], check=True)


def flashes(rec):
    """Rising edges of the frame mean (a 32x18 grey thumbnail), as absolute PTS seconds."""
    p = subprocess.Popen(["ffmpeg", "-hide_banner", "-nostats", "-copyts", "-i", rec, "-map", "0:v",
                          "-vf", "scale=32:18,format=gray,showinfo", "-f", "null", "-"],
                         stderr=subprocess.PIPE, text=True)
    out, prev = [], 0.0
    for line in p.stderr:
        if "pts_time:" not in line or "mean:[" not in line:
            continue
        t = float(line.split("pts_time:")[1].split()[0])
        m = float(line.split("mean:[")[1].split()[0].rstrip("]"))
        if prev < 128 <= m:
            out.append(t)
        prev = m
    p.wait()
    return out


def beeps(rec):
    """Beep onsets: ends of >= 200 ms of silence (below -20 dBFS), from ffmpeg's silencedetect on the
    stream's own timestamps (-copyts), as absolute seconds."""
    p = subprocess.Popen(["ffmpeg", "-hide_banner", "-nostats", "-copyts", "-i", rec, "-map", "0:a:0",
                          "-af", "silencedetect=noise=-20dB:duration=0.2", "-f", "null", "-"],
                         stderr=subprocess.PIPE, text=True)
    out = [float(line.split("silence_end:")[1].split()[0]) for line in p.stderr if "silence_end:" in line]
    p.wait()
    return out


def check(rec, early, late):
    fl = flashes(rec)
    bp = beeps(rec)
    pairs = []
    j = 0
    for f in fl:
        while j + 1 < len(bp) and abs(bp[j + 1] - f) <= abs(bp[j] - f):
            j += 1
        if bp and abs(bp[j] - f) <= 0.5:
            pairs.append((f, (bp[j] - f) * 1000.0))
    print(f"flashes {len(fl)}, beeps {len(bp)}, pairs {len(pairs)}")
    if len(pairs) < 2:
        print("RESULT FAIL: too few flash/beep pairs (was the sync clip playing, with sound?)")
        return 1
    off = [o for _, o in pairs]
    n = len(off)
    mean = sum(off) / n
    ts = [t for t, _ in pairs]
    tm = sum(ts) / n
    sxx = sum((t - tm) ** 2 for t in ts)
    slope = sum((t - tm) * (o - mean) for t, o in pairs) / sxx if sxx else 0.0
    span = (ts[-1] - ts[0])
    missing = max(0, int(round(span)) + 1 - n)
    print(f"audio - video offset: mean {mean:+.1f} ms, min {min(off):+.1f}, max {max(off):+.1f}; "
          f"drift {slope * 3600:+.2f} ms/hour over {span / 60:.1f} min; seconds without a pair: {missing}")
    bad = [(t, o) for t, o in pairs if o < -early or o > late]
    ok = not bad and missing <= 0.01 * (span + 1)
    if bad:
        print(f"{len(bad)} offsets outside -{early}..+{late} ms, first at {bad[0][0]:.1f} s: {bad[0][1]:+.1f} ms")
    print("RESULT " + ("PASS" if ok else "FAIL"))
    return 0 if ok else 1


if __name__ == "__main__":
    a = sys.argv
    opt = lambda k, d: type(d)(a[a.index(k) + 1]) if k in a else d
    if len(a) >= 3 and a[1] == "gen":
        gen(a[2], opt("--seconds", 60))
    elif len(a) >= 3 and a[1] == "check":
        sys.exit(check(a[2], opt("--max-early-ms", 45.0), opt("--max-late-ms", 125.0)))
    else:
        sys.exit(__doc__)
