#!/usr/bin/env python3
"""Deterministic stereo PCM test files for the Phase 4 bit-exactness check.

Each channel is an independent xorshift32 pseudo-random sequence (seed per
channel), so every bit of every sample changes and any window of 32
frames identifies its position in the file (pcm_compare.py aligns on it).
The level is limited (default -24 dBFS, white noise: still audible, keep
the monitor's volume low or muted). Fixed seeds: the same command always
writes the same file.

    sw/jtag/gen_pcm_test.py                       # test48k_s16.wav, test48k_s32.wav (30 s)
    sw/jtag/gen_pcm_test.py --rate 44100 96000    # one pair per rate
    sw/jtag/gen_pcm_test.py --seconds 60 --level -18 --out-dir /tmp

Two containers per rate, because ALSA hw: devices accept only the formats
the driver supports (Intel/AMD/NVIDIA HDMI: S16_LE and S32_LE, rarely the
packed 3-byte S24_3LE):
  *_s16.wav  16-bit: arrives as 24-bit words with the 8 LSBs zero;
  *_s32.wav  32-bit container with 24 significant bits (8 LSBs zero), so the
             full 24-bit HDMI sample word is exercised.
"""
import argparse
import struct
import wave
from pathlib import Path


def xorshift32(seed):
    x = seed
    while True:
        x ^= (x << 13) & 0xffffffff
        x ^= x >> 17
        x ^= (x << 5) & 0xffffffff
        yield x


def samples(n, seed, bits, level_db):
    """n signed samples of `bits` bits, uniform in +-full scale * 10^(level/20)."""
    amp = int((1 << (bits - 1)) * 10 ** (level_db / 20))
    span = 2 * amp
    g = xorshift32(seed)
    return [(next(g) % span) - amp for _ in range(n)]


def write(path, rate, nframes, bits, level):
    sbits = 16 if bits == 16 else 24
    left = samples(nframes, 0x1234567 + rate, sbits, level)
    right = samples(nframes, 0x7654321 + rate, sbits, level)
    with wave.open(str(path), "wb") as f:
        f.setnchannels(2)
        f.setsampwidth(bits // 8)
        f.setframerate(rate)
        if bits == 16:
            f.writeframes(b"".join(struct.pack("<hh", l, r) for l, r in zip(left, right)))
        else:
            f.writeframes(b"".join(struct.pack("<ii", l << 8, r << 8) for l, r in zip(left, right)))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--rate", type=int, nargs="+", default=[48000])
    ap.add_argument("--seconds", type=float, default=30)
    ap.add_argument("--level", type=float, default=-24, help="peak level in dBFS (default -24)")
    ap.add_argument("--out-dir", default=".")
    a = ap.parse_args()
    Path(a.out_dir).mkdir(parents=True, exist_ok=True)
    for rate in a.rate:
        for bits in (16, 32):
            p = Path(a.out_dir) / f"test{rate // 1000 if rate % 1000 == 0 else rate / 1000}k_s{bits}.wav"
            write(p, rate, int(rate * a.seconds), bits, a.level)
            print(f"wrote {p}")


if __name__ == "__main__":
    main()
