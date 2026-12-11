#!/usr/bin/env python3
"""Check a capture-top board run (jtag/capture.tcl output) and write the audio as a WAV.

    jtag/capture_wav.py LOG OUT.wav

LOG is the OpenOCD output with CFG / IDX / RING lines. Checks:
  - index entries contiguous in the ring (offset chain), length 1..193, no PL drops, no
    write errors; the header in the ring equals the header in the index;
  - every block starts with a header word and has only sample words after it;
  - block sequence numbers consecutive (mod 128), fs code constant, disc only on the first
    block;
  - PTS: each step within +-4 ticks of the previous block's samples x 90000 / fs (a real
    source sends its audio packets in blanking bursts: a block's first sample arrives up to
    a line or so early/late, +-2 ticks seen at 1080p), and the rate over the whole capture
    (last PTS - first PTS vs samples in between) within +-0.1 %;
  - audio FIFO dropped-sample counts and sample flags (ECC / parity) summarised.
Writes 24-bit stereo PCM at the fs of the fs code. Prints CAPTURE PASS / CAPTURE FAIL.
"""
import struct
import sys
import wave

FS = {1: 32000, 2: 44100, 3: 48000, 4: 88200, 5: 96000, 6: 176400, 7: 192000}


def main(log, out):
    base = size = None
    ptsnow = None
    skip = None
    idx, ring = [], {}
    for line in open(log, errors="replace"):
        line = line.strip().replace("\0", "")
        if line.startswith("CFG "):
            _, b, s, ms = line.split()
            base, size, ms = int(b, 16), int(s, 16), int(ms)
        elif line.startswith("PTSNOW "):
            _, dp, dt = line.split()
            ptsnow = (int(dp), int(dt))
        elif line.startswith("final:") and " skip " in line:
            skip = int(line.split(" skip ")[1].split()[0])
        elif line.startswith("IDX "):
            idx.append([int(x, 16) for x in line.split()[1:5]])
        elif line.startswith("RING "):
            p = line.split()
            off = int(p[1], 16)
            for k, w in enumerate(p[2:]):
                ring[off + 4 * k] = int(w, 16)
    if base is None or not idx:
        print("CAPTURE FAIL: no CFG/IDX lines in", log)
        return 1

    def word(off):
        return ring[off] | (ring[off + 4] << 32)

    errors = []
    pos = 0
    prev = None
    fs_codes = set()
    pcm = bytearray()
    nsmp = flag_ecc = flag_par = fifo_drop = 0
    jit = 0.0
    pts0 = None
    for n, (off, info, hi, lo) in enumerate(idx):
        ln, drop, disc, err = info & 0xFFFF, (info >> 16) & 0xFF, (info >> 24) & 1, (info >> 25) & 1
        hdr = (hi << 32) | lo
        e = []
        if not info >> 31:
            e.append("entry not valid")
        if off != pos % size:
            e.append(f"offset {off:#x} != {pos % size:#x}")
        if not 1 <= ln <= 193:
            e.append(f"length {ln}")
        if drop or err:
            e.append(f"PL dropped {drop} err {err}")
        if disc != (n == 0):
            e.append(f"disc {disc}")
        try:
            words = [word((off + 8 * i) % size) for i in range(ln)]
        except KeyError:
            errors.append(f"entry {n}: ring data missing")
            break
        if words[0] != hdr:
            e.append(f"ring header {words[0]:#x} != index {hdr:#x}")
        if not hdr >> 63 or any(w >> 63 for w in words[1:]):
            e.append("header/sample marker wrong")
        seq, fs, pts = (hdr >> 56) & 0x7F, (hdr >> 33) & 7, hdr & ((1 << 33) - 1)
        fifo_drop += (hdr >> 40) & 0xFFFF
        if (hdr >> 38) & 1 and n:
            e.append("audio FIFO discontinuity")
        fs_codes.add(fs)
        if prev:
            pseq, pfs, ppts, pns = prev
            if seq != (pseq + 1) & 0x7F:
                e.append(f"seq {seq} after {pseq}")
            if fs in FS:
                step = (pts - ppts) % (1 << 33)
                want = pns * 90000 / FS[fs]
                if abs(step - want) > 4.01:
                    e.append(f"PTS step {step}, expected {want:.1f} +-4")
                jit = max(jit, abs(step - want))
        for w in words[1:]:
            l, r, fl = w & 0xFFFFFF, (w >> 24) & 0xFFFFFF, (w >> 48) & 0x7FF
            flag_ecc += (fl >> 10) & 1
            flag_par += bool(fl & 0x110)  # aud_flags [4] parity L, [8] parity R
            pcm += struct.pack("<I", l << 8)[1:] + struct.pack("<I", r << 8)[1:]
        if pts0 is None:
            pts0, n0 = pts, nsmp
        last_pts, last_n = pts, nsmp
        nsmp += ln - 1
        prev = (seq, fs, pts, ln - 1)
        pos += 8 * ln
        if e:
            errors.append(f"entry {n} (seq {seq}, off {off:#x}): " + "; ".join(e))
    if ptsnow is None or not 0.9 < ptsnow[0] / (90.0 * ptsnow[1]) < 1.1:
        errors.append(f"PTS-now register: {ptsnow} (ticks, ms), expected ~90 per ms")
    if len(fs_codes) != 1:
        errors.append(f"fs codes {sorted(fs_codes)}")
    fs = FS.get(min(fs_codes), 48000)
    rate = None
    if pts0 is not None and last_n > n0:
        span = (last_pts - pts0) % (1 << 33)
        rate = span / ((last_n - n0) * 90000 / fs)
        if abs(rate - 1) > 0.001:
            errors.append(f"PTS rate over the capture {rate:.5f} x nominal (allowed +-0.1 %)")
    with wave.open(out, "wb") as wf:
        wf.setnchannels(2)
        wf.setsampwidth(3)
        wf.setframerate(fs)
        wf.writeframes(bytes(pcm))
    print(f"{len(idx)} blocks, {nsmp} sample frames ({nsmp / fs:.3f} s at {fs} Hz, capture {ms} ms), "
          f"fs codes {sorted(fs_codes)}, audio FIFO dropped {fifo_drop}, ECC-flagged samples {flag_ecc}, "
          f"parity-flagged {flag_par}")
    if rate is not None:
        print(f"PTS: rate over the capture {rate:.6f} x nominal, largest step deviation {jit:.1f} ticks")
    if skip is not None:
        print(f"skip {skip}: stream words skipped outside a block, i.e. the rest of the audio block "
              f"that was open when capture was enabled (the engine starts at the next header; "
              f"expected, at most 192 per enable)" + ("" if skip <= 192 else "  <-- more than one block!"))
        if skip > 192:
            errors.append(f"skip {skip} > 192")
    print(f"wrote {out}")
    for e in errors[:20]:
        print("  ", e)
    print("CAPTURE PASS" if not errors else f"CAPTURE FAIL ({len(errors)} problems)")
    return 1 if errors else 0


if __name__ == "__main__":
    if len(sys.argv) != 3:
        print(__doc__)
        sys.exit(2)
    sys.exit(main(sys.argv[1], sys.argv[2]))
