#!/usr/bin/env python3
"""Check an MPEG-TS file from pump (or pumphost) against the stream spec in docs/protocol.md
and, for the synthetic source, the audio bit-exact against the generated PCM (stdlib only;
ffmpeg/ffprobe optional).

Checks, written from ISO/IEC 13818-1 and SMPTE 302M (not from pump's code):
  - 188-byte packets with sync 0x47, continuity counters per PID, PAT/PMT CRC-32 and content
    (program 1, PMT PID 0x1000, SMPTE 302M stream: stream_type 0x06 + 'BSSD' registration,
    PCR PID 0x101, the PMAI sample-rate descriptor);
  - PES on PID 0x101: private_stream_1, PTS, AES3 header (size, 2 channels, 24 bit);
  - PCR: interval <= 40 ms, and with --rate the PCR follows the byte position at that rate
    (constant-rate stream; +-1 tick for the 90 kHz base);
  - PTS - PCR (decoder buffering headroom) > 0 for every PES;
  - audio: 302M unpacked (bit-reversed 24-bit L/R, V U C F); each PES continues where the
    previous one ended (by PTS; gaps from lost datagrams are allowed with --allow-gaps);
  - synthetic source (default): F set on each block's first sample (the generator aligns
    its 192-frame channel-status blocks with the audio blocks), and every sample equals
    sw/jtag/gen_pcm_test.py's sequence at the index given by the block's PTS;
  - real source (--no-synth): the PTS continuity allows +-3 ticks of jitter (HDMI audio
    arrives in bursts), and F (the IEC 60958 block start) must recur every 192 frames
    across PES boundaries: a real source's channel-status blocks are not aligned with our
    blocks, and SMPTE 302M / ffmpeg don't require it;
  - --ffmpeg: ffprobe sees one s302m stream, and ffmpeg's decode (s32le) equals this
    script's decode sample for sample;
  - --strict-end: the file ends on a PES boundary, and (with --ffmpeg) ffmpeg's decode
    prints nothing (no invalid frame).

  check_ts.py FILE.ts [--rate BPS] [--allow-gaps] [--no-synth] [--ffmpeg] [--strict-end]
              [--min-seconds S] [--wav OUT.wav]
"""
import argparse
import os
import shutil
import struct
import subprocess
import sys
import wave

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "jtag"))

PID_PAT, PID_PMT, PID_AUDIO, PID_NULL = 0, 0x1000, 0x101, 0x1FFF
MASK33 = (1 << 33) - 1


def crc32_mpeg(data):
    c = 0xFFFFFFFF
    for b in data:
        c ^= b << 24
        for _ in range(8):
            c = ((c << 1) ^ 0x04C11DB7) & 0xFFFFFFFF if c & 0x80000000 else (c << 1) & 0xFFFFFFFF
    return c


REV8 = bytes(int("{:08b}".format(i)[::-1], 2) for i in range(256))


def rev24(x):
    return REV8[x >> 16] | REV8[(x >> 8) & 0xFF] << 8 | REV8[x & 0xFF] << 16


def s24(v):
    return v - (1 << 24) if v & 0x800000 else v


def unpack_302m(payload):
    """AES3 header + pairs -> (list of (L, R, vucf_l, vucf_r)), header dict"""
    h = struct.unpack(">I", payload[:4])[0]
    hdr = {"size": h >> 16, "channels": ((h >> 14) & 3) * 2 + 2, "chid": (h >> 6) & 0xFF,
           "bits": ((h >> 4) & 3) * 4 + 16, "align": h & 0xF}
    data = payload[4:]
    out = []
    for i in range(0, len(data) - 6, 7):
        v = int.from_bytes(data[i:i + 7], "big")           # 56 bits, first bit = MSB
        l = rev24(v >> 32)
        vl = (v >> 28) & 0xF
        r = rev24((v >> 4) & 0xFFFFFF)
        vr = v & 0xF
        out.append((s24(l), s24(r), vl, vr))
    return out, hdr


class Checker:
    def __init__(self, rate=None, allow_gaps=False):
        self.rate = rate
        self.allow_gaps = allow_gaps
        self.soft_errors = 0
        self.err = []
        self.cc = {}
        self.npkt = 0
        self.pid_count = {}
        self.pcrs = []              # (packet index, pcr base)
        self.pes_buf = None
        self.pes = []               # (pts, payload, packet index of start)
        self.pmt = None
        self.pmt_versions = set()
        self.cc_errors = 0
        self.truncated_tail = False

    def soft(self, msg):
        """an error that loss explains: counted only with --allow-gaps"""
        if self.allow_gaps:
            self.soft_errors += 1
        else:
            self.e(msg)

    def e(self, msg):
        if len(self.err) < 30:
            self.err.append(msg)
        elif len(self.err) == 30:
            self.err.append("... more errors")

    def psi(self, pid, payload, idx):
        sec = payload[1 + payload[0]:]
        slen = ((sec[1] & 0x0F) << 8) | sec[2]
        sec = sec[:3 + slen]
        if crc32_mpeg(sec) != 0:
            self.e("packet %d: PSI CRC error on PID 0x%x" % (idx, pid))
            return
        if pid == PID_PAT:
            if sec[0] != 0 or struct.unpack(">HH", sec[8:12]) != (1, 0xE000 | PID_PMT):
                self.e("PAT content %s" % sec.hex())
        else:
            if sec[0] != 2:
                self.e("PMT table_id %d" % sec[0])
                return
            ver = (sec[5] >> 1) & 0x1F
            pcr_pid = struct.unpack(">H", sec[8:10])[0] & 0x1FFF
            pil = struct.unpack(">H", sec[10:12])[0] & 0xFFF
            es = sec[12 + pil:-4]
            st, epid, eil = es[0], struct.unpack(">H", es[1:3])[0] & 0x1FFF, \
                struct.unpack(">H", es[3:5])[0] & 0xFFF
            desc = es[5:5 + eil]
            d = {}
            i = 0
            while i + 2 <= len(desc):
                d[desc[i]] = desc[i + 2:i + 2 + desc[i + 1]]
                i += 2 + desc[i + 1]
            hz = None
            if 0xE5 in d and d[0xE5][:4] == b"PMAI":
                hz = struct.unpack(">I", d[0xE5][4:8])[0]
            if pcr_pid != PID_AUDIO or st != 0x06 or epid != PID_AUDIO or d.get(5) != b"BSSD" \
                    or hz not in (32000, 44100, 48000) or len(es) != 5 + eil:
                self.e("PMT content %s" % sec.hex())
            self.pmt = {"version": ver, "audio_hz": hz}
            self.pmt_versions.add((ver, hz))

    def packet(self, p, idx):
        if p[0] != 0x47:
            self.e("packet %d: sync 0x%02x" % (idx, p[0]))
            return
        pusi = p[1] & 0x40
        pid = ((p[1] & 0x1F) << 8) | p[2]
        afc = (p[3] >> 4) & 3
        cc = p[3] & 0xF
        self.pid_count[pid] = self.pid_count.get(pid, 0) + 1
        if pid == PID_NULL:
            return
        k = 4
        disc = False
        if afc & 2:
            al = p[4]
            if al:
                flags = p[5]
                disc = bool(flags & 0x80)
                if flags & 0x10:
                    b = p[6:12]
                    base = (b[0] << 25) | (b[1] << 17) | (b[2] << 9) | (b[3] << 1) | (b[4] >> 7)
                    ext = ((b[4] & 1) << 8) | b[5]
                    if ext != 0:
                        self.e("packet %d: PCR extension %d" % (idx, ext))
                    self.pcrs.append((idx, base))
            k = 5 + al
            if k > 188:
                self.e("packet %d: adaptation field too long" % idx)
                return
        has_payload = afc & 1
        if pid in self.cc:
            want = (self.cc[pid] + 1) & 0xF if has_payload else self.cc[pid]
            if cc != want and not disc:
                self.cc_errors += 1
                self.soft("packet %d PID 0x%x: CC %d, expected %d" % (idx, pid, cc, want))
        self.cc[pid] = cc
        if not has_payload:
            return
        payload = p[k:]
        if pid in (PID_PAT, PID_PMT):
            if pusi:
                self.psi(pid, payload, idx)
        elif pid == PID_AUDIO:
            if pusi:
                self.flush_pes()
                self.pes_buf = [bytearray(payload), idx]
            elif self.pes_buf is not None:
                self.pes_buf[0] += payload
        else:
            self.e("packet %d: unexpected PID 0x%x" % (idx, pid))

    def flush_pes(self):
        if self.pes_buf is None:
            return
        b, idx = self.pes_buf
        self.pes_buf = None
        if b[:3] != b"\x00\x00\x01" or b[3] != 0xBD:
            self.e("PES at packet %d: start code/stream id %s" % (idx, b[:4].hex()))
            return
        plen = struct.unpack(">H", b[4:6])[0]
        if (b[7] & 0xC0) != 0x80:
            self.e("PES at packet %d: no PTS" % idx)
            return
        hl = b[8]
        t = b[9:14]
        pts = ((t[0] >> 1) & 7) << 30 | (struct.unpack(">H", t[1:3])[0] >> 1) << 15 | \
            (struct.unpack(">H", t[3:5])[0] >> 1)
        if plen != len(b) - 6:
            self.soft("PES at packet %d: PES_packet_length %d, have %d" % (idx, plen, len(b) - 6))
            return
        self.pes.append((pts, bytes(b[9 + hl:]), idx))

    def finish(self):
        """the file may end inside a PES (a recording is cut anywhere): drop that one"""
        if self.pes_buf is not None:
            b = self.pes_buf[0]
            if len(b) >= 6 and struct.unpack(">H", b[4:6])[0] > len(b) - 6:
                self.pes_buf = None
                self.truncated_tail = True
        self.flush_pes()


def pcr_checks(c, rate, allow_gaps):
    out = []
    if not c.pcrs:
        c.e("no PCR")
        return out
    gaps = [((b - a) & MASK33) for (_, a), (_, b) in zip(c.pcrs, c.pcrs[1:])]
    mx = max(gaps) if gaps else 0
    out.append("PCRs %d, max interval %.2f ms" % (len(c.pcrs), mx / 90))
    if mx > 40 * 90 and not allow_gaps:
        c.e("PCR interval %.2f ms > 40 ms" % (mx / 90))
    if rate and not allow_gaps:
        i0, p0 = c.pcrs[0]
        worst = 0
        for i, p in c.pcrs:
            want = (i - i0) * 1504 * 90000 / rate
            worst = max(worst, abs(((p - p0) & MASK33) - want))
        out.append("PCR vs constant %d b/s: worst %.2f ticks" % (rate, worst))
        if worst > 1.01:
            c.e("PCR off the constant-rate schedule by %.2f ticks" % worst)
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("file")
    ap.add_argument("--rate", type=int, help="expected constant TS rate (b/s)")
    ap.add_argument("--allow-gaps", action="store_true",
                    help="datagrams may be missing (plain ts over a lossy link)")
    ap.add_argument("--no-synth", action="store_true", help="not the synthetic source")
    ap.add_argument("--ffmpeg", action="store_true", help="also check with ffprobe/ffmpeg")
    ap.add_argument("--strict-end", action="store_true",
                    help="the file must end on a PES boundary and ffmpeg must decode it silently")
    ap.add_argument("--min-seconds", type=float, default=0, help="require this much audio")
    ap.add_argument("--wav", help="write the decoded audio (24-bit WAV)")
    a = ap.parse_args()

    data = open(a.file, "rb").read()
    c = Checker(a.rate, a.allow_gaps)
    if len(data) % 188:
        c.e("file size %d is not a multiple of 188" % len(data))
    for i in range(len(data) // 188):
        c.packet(data[i * 188:(i + 1) * 188], i)
        c.npkt += 1
    c.finish()
    info = ["%d packets, PIDs %s" % (c.npkt, {hex(k): v for k, v in sorted(c.pid_count.items())})]
    if c.pmt is None:
        c.e("no PMT")
    if c.truncated_tail:
        info.append("the file ends inside a PES: that last block ignored (ffmpeg reports it as"
                    " an invalid frame)")
        if a.strict_end:
            c.e("the file ends inside a PES (--strict-end)")
    if c.soft_errors:
        info.append("%d CC/PES-length errors from lost datagrams (allowed), CC errors %d" % (
            c.soft_errors, c.cc_errors))
    info += pcr_checks(c, a.rate, a.allow_gaps)

    # PES: AES3 header, PTS vs PCR, samples
    pcr_by_pkt = c.pcrs
    pj = 0
    min_lead = None
    samples = []                 # (block start index, list of (L, R, vl, vr))
    fs = c.pmt["audio_hz"] if c.pmt else 48000
    pts0 = c.pes[0][0] if c.pes else 0
    for pts, pay, idx in c.pes:
        smp, hdr = unpack_302m(pay)
        if hdr["size"] != len(pay) - 4 or hdr["size"] % 7 or hdr["channels"] != 2 \
                or hdr["bits"] != 24 or hdr["align"] or hdr["chid"]:
            c.e("AES3 header %s, payload %d" % (hdr, len(pay)))
        while pj + 1 < len(pcr_by_pkt) and pcr_by_pkt[pj + 1][0] <= idx:
            pj += 1
        if pcr_by_pkt and pcr_by_pkt[pj][0] <= idx:
            # PCR at the PES's first packet, extrapolated from the last PCR before it
            pi, pv = pcr_by_pkt[pj]
            pcr = pv + ((idx - pi) * 1504 * 90000 / a.rate if a.rate else 0)
            lead = ((pts - int(pcr)) & MASK33)
            lead = lead - (1 << 33) if lead >= 1 << 32 else lead
            min_lead = lead if min_lead is None else min(min_lead, lead)
        k = round(((pts - pts0) & MASK33) * fs / 90000)
        samples.append((k, smp, pts))
    if min_lead is not None:
        info.append("PTS - PCR: min %.1f ms" % (min_lead / 90))
        if min_lead <= 0:
            c.e("a PES arrives after its PTS (PTS - PCR = %d)" % min_lead)
    nsamp = sum(len(s) for _, s, _ in samples)
    info.append("%d PES, %d samples (%.3f s at %d Hz), PMT versions %s" % (
        len(c.pes), nsamp, nsamp / fs, fs, sorted(c.pmt_versions)))
    if nsamp < a.min_seconds * fs:
        c.e("only %.3f s of audio" % (nsamp / fs))

    # continuity of the sample index (no gaps unless allowed). Synthetic: the PTS gives the
    # index exactly. Real source: the PL stamps blocks with +-2 ticks of jitter, so a PES that
    # starts within 3 ticks of where the previous one ended continues it.
    expect = None
    expect_pts = None
    gaps = 0
    run = None                   # real source: frames since the last F, None = not yet known
    f_seen = 0
    for i, (k, s, pts) in enumerate(samples):
        contiguous = True
        if expect is not None:
            if a.no_synth:
                d = ((pts - int(round(expect_pts))) & MASK33)
                d = d - (1 << 33) if d >= 1 << 32 else d
                contiguous = abs(d) <= 3
            else:
                contiguous = k == expect
        if not contiguous:
            gaps += 1
            run = None           # F spacing can't be followed across a gap
            if not a.allow_gaps:
                c.e("audio gap at PTS %d: sample %d, expected %d" % (pts, k, expect))
        if a.no_synth:
            samples[i] = (k if expect is None or not contiguous else expect, s, pts)
            k = samples[i][0]
        expect = k + len(s)
        expect_pts = pts + len(s) * 90000 / fs
        if not a.no_synth:
            if s and not (s[0][2] & 1):
                c.e("PES at PTS %d: F bit not set on the first sample" % pts)
            if any(x[2] & 1 for x in s[1:]):
                c.e("PES at PTS %d: F bit on a later sample" % pts)
            continue
        for j, x in enumerate(s):
            if run is not None:
                run += 1
            if x[2] & 1:
                f_seen += 1
                if run is not None and run != 192:
                    c.e("PES at PTS %d, sample %d: F bit %d frames after the previous one"
                        " (want 192)" % (pts, j, run))
                run = 0
            elif run is not None and run >= 192:
                c.e("PES at PTS %d, sample %d: no F bit 192 frames after the previous one"
                    % (pts, j))
                run = None
    if a.no_synth and samples:
        info.append("F bits: %d, spacing checked (192 frames, across PES boundaries)" % f_seen
                    if f_seen else "F bits: none (source sends no block starts?)")
    if gaps:
        info.append("%d gaps in the audio (allowed)" % gaps)

    if not a.no_synth and samples:
        from gen_pcm_test import samples as gen
        # The synthetic source restarts at sample 0 with each start; if the first datagrams
        # were lost, find the first received block in the sequence (192-sample steps).
        last = samples[-1][0] + len(samples[-1][1])
        L = gen(last + 192 * 2500, 0x1234567 + fs, 24, -24)
        R = gen(last + 192 * 2500, 0x7654321 + fs, 24, -24)
        first = samples[0][1][:4]
        k0 = 0
        for k in range(0, 192 * 2500, 192):
            if all(L[k + j] == x[0] and R[k + j] == x[1] for j, x in enumerate(first)):
                k0 = k
                break
        samples = [(k + k0, s, pts) for k, s, pts in samples]
        bad = 0
        for k, s, pts in samples:
            for j, (l, r, _, _) in enumerate(s):
                if l != L[k + j] or r != R[k + j]:
                    bad += 1
                    if bad <= 3:
                        c.e("sample %d: got %d/%d want %d/%d" % (k + j, l, r, L[k + j], R[k + j]))
        info.append("synthetic PCM: %d samples compared from index %d, %d wrong%s" % (
            nsamp, k0, bad, " -> BIT-EXACT" if bad == 0 and nsamp else ""))
        if bad:
            c.e("%d samples differ from the synthetic PCM" % bad)

    flat = [(l, r) for _, s, _ in samples for (l, r, _, _) in s]
    if a.wav:
        with wave.open(a.wav, "wb") as w:
            w.setnchannels(2)
            w.setsampwidth(3)
            w.setframerate(fs)
            w.writeframes(b"".join(struct.pack("<i", l)[:3] + struct.pack("<i", r)[:3]
                                   for l, r in flat))
        info.append("wrote %s" % a.wav)

    if a.ffmpeg:
        if not shutil.which("ffmpeg") or not shutil.which("ffprobe"):
            info.append("ffmpeg/ffprobe not installed: ffmpeg checks skipped")
        else:
            pr = subprocess.run(["ffprobe", "-v", "error", "-show_streams", a.file],
                                capture_output=True, text=True)
            st = dict(x.split("=", 1) for x in pr.stdout.splitlines() if "=" in x)
            info.append("ffprobe: codec %s, %s Hz, %s ch, %s bits" % (
                st.get("codec_name"), st.get("sample_rate"), st.get("channels"),
                st.get("bits_per_raw_sample")))
            if st.get("codec_name") != "s302m" or st.get("channels") != "2" \
                    or st.get("bits_per_raw_sample") != "24":
                c.e("ffprobe: %s" % pr.stdout.replace("\n", " ")[:300])
            dec = subprocess.run(["ffmpeg", "-v", "error", "-i", a.file, "-map", "0:a:0",
                                  "-f", "s32le", "-"], capture_output=True)
            n = len(dec.stdout) // 8
            v = struct.unpack("<%di" % (2 * n), dec.stdout[:8 * n])
            bad = sum(1 for i in range(min(n, len(flat)))
                      if v[2 * i] != flat[i][0] << 8 or v[2 * i + 1] != flat[i][1] << 8)
            info.append("ffmpeg decode: %d samples, %d differ from this decode%s%s" % (
                n, bad, "" if n == len(flat) else " (count differs: %d)" % len(flat),
                " -> BIT-EXACT" if bad == 0 and n == len(flat) else ""))
            if bad or n != len(flat):
                c.e("ffmpeg decode differs (%d samples, %d differ)" % (n, bad))
            if dec.stderr.strip():
                info.append("ffmpeg said: %s" % dec.stderr.decode(errors="replace")[:300])
                if a.strict_end:
                    c.e("ffmpeg reported errors decoding the file (--strict-end)")

    for x in info:
        print(x)
    for x in c.err:
        print("ERROR", x)
    print("RESULT", "FAIL" if c.err else "PASS")
    return 1 if c.err else 0


if __name__ == "__main__":
    sys.exit(main())
