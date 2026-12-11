#!/usr/bin/env python3
"""Compare a Phase 4 audio capture with the reference PCM file it came from.

    sw/jtag/pcm_compare.py cap1.bin test48k_s32.wav   # capture words (block headers kept)
    sw/jtag/pcm_compare.py cap1.wav test48k_s32.wav   # or the capture's WAV

The capture is split into contiguous runs (a new run at every block with the
discontinuity flag or a sequence gap; a .wav is one run). Each run is located
in the reference by its first 32 varying frames (exact match), then compared
frame by frame on all 24 bits of both channels. Exit status 0 only if every
run is bit-exact. 16-bit references are compared as 24-bit words with the 8
LSBs zero, 32-bit ones by their top 24 bits, as an HDMI source sends them.
"""
import argparse
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import audcap  # noqa: E402


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("capture")
    ap.add_argument("reference")
    a = ap.parse_args()
    cap = Path(a.capture)
    if cap.suffix == ".bin":
        data = cap.read_bytes()
        words = [int.from_bytes(data[i:i + 8], "little") for i in range(0, len(data) - 7, 8)]
        blocks = audcap.parse_words(words)
        runs = audcap.runs_from_blocks(blocks)
        print(f"{cap}: {len(words)} words, {len(blocks)} blocks, {len(runs)} contiguous run(s)")
    else:
        frames, rate = audcap.read_wav_24(cap)
        runs = [frames]
        print(f"{cap}: {len(frames)} frames at {rate} Hz")
    ref, rate = audcap.read_wav_24(a.reference)
    print(f"{a.reference}: {len(ref)} frames at {rate} Hz")
    ok = bool(runs)
    for k, r in enumerate(audcap.compare(runs, ref)):
        if r.get("error"):
            print(f"run {k}: {r['frames']} frames: {r['error']}")
            ok = False
        elif r["mismatches"]:
            print(f"run {k}: {r['frames']} frames at reference frame {r['offset']}: {r['mismatches']} MISMATCHES, "
                  f"first at capture frame {r['first_mismatch']}, differing bits {r['diff_bits']:06x}")
            ok = False
        else:
            print(f"run {k}: {r['frames']} frames at reference frame {r['offset']} "
                  f"({r['candidates']} candidate position(s)): BIT-EXACT")
    print("RESULT:", "BIT-EXACT" if ok else "FAIL")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
