"""Phase 4 audio capture: register map, stream parsing, WAV I/O and
reference comparison. Used by hdmi_status.py (hardware, over JTAG USER2),
pcm_compare.py and the cocotb bench sim/hdmi/test_audio_e2e.py, so the bench
checks the same field map and parser the hardware procedure uses.

Stream words (rtl/hdmi/aud_fifo.v), 64 bit:
  header  [63]=1 [62:56] seq [55:40] dropped [38] disc [37] B on first sample
          [35:33] fs_code [32:0] PTS (90 kHz)
  sample  [63]=0 [58:48] flags [47:24] R [23:0] L
"""
import struct
import wave

W_AUDIO = 1536          # USER2 status bits (hdmi_audio.v)
MAGIC = 0x41554434      # "AUD4"

# name: (lsb, width) -- must match the st_s / st_p assigns in rtl/hdmi/hdmi_audio.v
AUDIO_FIELDS = {
    "magic": (0, 32), "version": (32, 8), "cap_aw": (40, 8), "sys_seq": (48, 8), "px_seq": (56, 8),
    "pts": (64, 33), "tmds_khz_sys": (104, 20),
    "cap_state": (128, 2), "fifo_hold": (130, 1), "cap_count": (136, 24), "fifo_drained": (160, 32),
    "fifo_rlevel": (192, 16), "cdc_skip": (208, 12),
    "fs_hz": (224, 20), "fs_code": (244, 3), "cs_valid": (247, 1), "acr_valid": (248, 1),
    "avi_valid": (249, 1), "aif_valid": (250, 1),
    "acr_n": (256, 20), "cdc_ovf": (276, 12), "acr_cts": (288, 20), "pts_px": (320, 33), "tmds_khz_px": (360, 20),
    "fifo_ovf": (384, 32), "fifo_blocks": (416, 32), "fifo_wlevel": (448, 16), "fifo_wmax": (464, 16),
    "cnt_pkt": (480, 16), "cnt_frm": (496, 16), "cnt_hdr_corr": (512, 16), "cnt_hdr_bad": (528, 16),
    "cnt_sub_corr": (544, 16), "cnt_sub_bad": (560, 16), "cnt_perr": (576, 16), "cnt_blk_err": (592, 16),
    "cnt_aud_l1": (608, 16), "cnt_acr": (624, 16), "cnt_acr_bad": (640, 16), "cnt_avi": (656, 16),
    "cnt_avi_bad": (672, 16), "cnt_aif": (688, 16), "cnt_aif_bad": (704, 16), "cnt_null": (720, 16),
    "cnt_other": (736, 16), "cnt_smp": (752, 32), "other_type": (784, 8), "rx_resets": (792, 8),
    "last_l": (800, 24), "last_r": (832, 24), "last_flags": (864, 11), "cnt_nomark": (880, 16),
    "avi_hdr": (896, 24), "avi_pb": (928, 224), "aif_hdr": (1152, 24), "aif_pb": (1184, 224),
    "cs_l": (1408, 64), "cs_r": (1472, 64),
}
ERROR_COUNTERS = ("cnt_frm", "cnt_hdr_bad", "cnt_sub_bad", "cnt_perr", "cnt_blk_err", "cnt_aud_l1",
                  "cnt_acr_bad", "cnt_avi_bad", "cnt_aif_bad")
CAP_STATES = ["idle", "waiting for a block header", "filling", "done"]
FS_CODES = {0: None, 1: 32000, 2: 44100, 3: 48000, 4: 88200, 5: 96000, 6: 176400, 7: 192000}

# ctrl bits (the last 32 bits shifted into USER2)
C_SNAP, C_CLEAR, C_ARM, C_IMM, C_HOLD, C_RELEASE, C_FLUSH = 1, 2, 4, 8, 16, 32, 64


def ctrl_addr(addr):
    return (addr & 0xffff) << 16


def decode_status(v):
    return {k: (v >> lsb) & ((1 << w) - 1) for k, (lsb, w) in AUDIO_FIELDS.items()}


def parse_words(words):
    """Split capture words into blocks: list of dicts with header fields and
    'samples' = [(l, r, flags)] (l, r as unsigned 24-bit)."""
    blocks = []
    for w in words:
        if w >> 63:
            blocks.append({"seq": (w >> 56) & 0x7f, "dropped": (w >> 40) & 0xffff, "disc": (w >> 38) & 1,
                           "b_first": (w >> 37) & 1, "fs_code": (w >> 33) & 7, "pts": w & ((1 << 33) - 1),
                           "samples": []})
        else:
            if not blocks:                          # immediate-mode capture: words before a header
                blocks.append({"seq": None, "dropped": 0, "disc": 1, "b_first": 0, "fs_code": 0, "pts": None,
                               "samples": []})
            blocks[-1]["samples"].append((w & 0xffffff, (w >> 24) & 0xffffff, (w >> 48) & 0x7ff))
    return blocks


def s24(x):
    return x - (1 << 24) if x & 0x800000 else x


def write_wav(path, frames, rate, bits=24):
    """frames: [(l, r)] unsigned 24-bit. bits 24 -> 3-byte samples."""
    with wave.open(str(path), "wb") as f:
        f.setnchannels(2)
        f.setsampwidth(bits // 8)
        f.setframerate(rate)
        if bits == 24:
            f.writeframes(b"".join(struct.pack("<i", s24(l))[:3] + struct.pack("<i", s24(r))[:3]
                                   for l, r in frames))
        else:
            raise ValueError("captures are written as 24-bit")


def read_wav_24(path):
    """Reference file -> ([(l, r)] as unsigned 24-bit HDMI sample words, rate).
    16-bit samples sit in the top 16 bits of the 24-bit word (LSBs zero), 32-bit
    samples are truncated to their top 24 bits (what an HDMI source sends)."""
    with wave.open(str(path), "rb") as f:
        n, sw, rate = f.getnchannels(), f.getsampwidth(), f.getframerate()
        data = f.readframes(f.getnframes())
    if n != 2:
        raise ValueError(f"{path}: {n} channels, expected 2")
    out = []
    step = 2 * sw
    for i in range(0, len(data) - step + 1, step):
        ch = []
        for c in range(2):
            b = data[i + c * sw:i + (c + 1) * sw]
            if sw == 2:
                v = int.from_bytes(b, "little", signed=True) << 8
            elif sw == 3:
                v = int.from_bytes(b, "little", signed=True)
            elif sw == 4:
                v = int.from_bytes(b, "little", signed=True) >> 8
            else:
                raise ValueError(f"{path}: {8 * sw}-bit samples not supported")
            ch.append(v & 0xffffff)
        out.append(tuple(ch))
    return out, rate


def compare(captured, reference, key_len=32):
    """Find each contiguous captured run in `reference` and compare bit for bit.
    captured: list of runs, each [(l, r)]; reference: [(l, r)].
    Returns a list of per-run results."""
    index = {}
    for i in range(len(reference) - key_len + 1):
        index.setdefault(reference[i], []).append(i)
    results = []
    for run in captured:
        res = {"frames": len(run), "offset": None, "mismatches": None, "first_mismatch": None,
               "candidates": 0}
        if len(run) < key_len:
            res["error"] = "run shorter than the alignment key"
            results.append(res)
            continue
        # skip leading silence/repeats: use the first window with varying samples
        start = 0
        while start + key_len <= len(run) and len(set(run[start:start + key_len])) < key_len // 2:
            start += key_len
        if start + key_len > len(run):
            res["error"] = "capture has no varying signal (silence?)"
            results.append(res)
            continue
        key = run[start:start + key_len]
        cands = [p - start for p in index.get(key[0], [])
                 if p - start >= 0 and reference[p:p + key_len] == key]
        res["candidates"] = len(cands)
        if not cands:
            res["error"] = "no alignment found in the reference"
            results.append(res)
            continue
        off = cands[0]
        ref = reference[off:off + len(run)]
        mism = [k for k in range(len(ref)) if ref[k] != run[k]]
        mism += list(range(len(ref), len(run)))     # ran past the end of the reference
        diff = 0                                    # bits that differ anywhere (e.g. 0xf: a 20-bit source)
        for k in mism:
            if k < len(ref):
                diff |= (ref[k][0] ^ run[k][0]) | (ref[k][1] ^ run[k][1])
        res.update(offset=off, mismatches=len(mism), first_mismatch=mism[0] if mism else None, diff_bits=diff)
        results.append(res)
    return results


def runs_from_blocks(blocks):
    """Contiguous sample runs: a header with disc=1 (or a sequence gap) starts a new run."""
    runs = []
    prev_seq = None
    for b in blocks:
        frames = [(l, r) for l, r, _ in b["samples"]]
        gap = b["disc"] or b["seq"] is None or prev_seq is None or b["seq"] != (prev_seq + 1) & 0x7f
        if gap and runs and not runs[-1]:
            runs.pop()
        if gap or not runs:
            runs.append(frames)
        else:
            runs[-1].extend(frames)
        prev_seq = b["seq"]
    return [r for r in runs if r]
