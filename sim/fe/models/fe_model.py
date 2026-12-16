"""Bit-exact reference model of the mode A video front end (rtl/fe/): tap pixels ->
YCbCr 4:2:0 8-bit BT.709 -> padding to macroblock multiples -> MB-tiled frame bytes
(docs/h264-core.md D8 / section 4.1: 384 B per MB, 256 luma in raster order, 64 Cb, 64 Cr;
MBs in raster order).

Definitions (the RTL follows these exactly):
- Tap pixel = 24 bits {ch2, ch1, ch0} (R/G/B, or Cr/Y/Cb for YCbCr 4:4:4). YCbCr 4:2:2
  (HDMI 1.4 section 6.2.3 mapping): Y[11:4] = ch1, Y[3:0] = ch0[3:0]; C[11:4] = ch2,
  C[3:0] = ch0[7:4]; C is Cb on even pixels of a line and Cr on odd ones.
- 4:2:2 -> 4:4:4 (12 bits): Cb, Cr of pair k apply to pixel 2k unchanged (they are
  co-sited with it); pixel 2k + 1 gets (C[k] + C[k+1] + 1) >> 1, and C[k] at the end of
  the line. An odd last pixel uses the previous pair's Cr (0x800 if there is none).
- Matrix: rtl/fe/gen_csc.py (12-bit inputs, 16 fraction bits, offset with the rounding
  half, >> 20, clamp to 0..255).
- Column padding: the last column is repeated up to the next multiple of 16 (in 4:4:4,
  before the chroma subsampling).
- 4:2:0: Cb, Cr = (a + b + c + d + 2) >> 2 over each 2 x 2 block: chroma sited in the
  centre of the block (H.264 chroma_sample_loc_type 1). A last row without a partner (odd
  height) is paired with its own copy.
- Row padding: the last luma row and the last chroma row are repeated up to the next
  multiple of 16 (8) rows.
"""
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "rtl/fe"))
import gen_csc  # noqa: E402

FMT_RGB, FMT_422, FMT_444 = 0, 1, 2


def unpack(raw, is422):
    """raw: (h, w) uint32 tap pixels -> (h, w, 3) int64 12-bit (in0, in1, in2)."""
    raw = np.asarray(raw, dtype=np.int64)
    ch2, ch1, ch0 = (raw >> 16) & 0xFF, (raw >> 8) & 0xFF, raw & 0xFF
    if not is422:
        return np.stack([ch2 << 4, ch1 << 4, ch0 << 4], axis=-1)
    h, w = raw.shape
    y = (ch1 << 4) | (ch0 & 0xF)
    c = (ch2 << 4) | (ch0 >> 4)
    out = np.zeros((h, w, 3), dtype=np.int64)
    out[..., 1] = y
    for r in range(h):
        cb = [int(c[r, x]) for x in range(0, w, 2)]
        cr = [int(c[r, x]) for x in range(1, w, 2)]
        if len(cr) < len(cb):                      # odd width: no Cr for the last pixel
            cr.append(cr[-1] if cr else 0x800)
        n = len(cb)
        for x in range(w):
            k = x >> 1
            if x & 1:
                k1 = min(k + 1, n - 1)
                out[r, x, 2] = (cb[k] + cb[k1] + 1) >> 1
                out[r, x, 0] = (cr[k] + cr[k1] + 1) >> 1
            else:
                out[r, x, 2] = cb[k]
                out[r, x, 0] = cr[k]
    return out


def csc(pix12, sel):
    """(h, w, 3) 12-bit (in0, in1, in2) -> (h, w, 3) uint8 (Y, Cb, Cr)."""
    k, o = gen_csc.coef(sel)
    k = np.array(k, dtype=np.int64)
    acc = pix12.astype(np.int64) @ k.T + np.array(o, dtype=np.int64)
    return np.clip(acc >> gen_csc.SHIFT, 0, 255).astype(np.uint8)


def pad16(ycc):
    h, w, _ = ycc.shape
    return np.pad(ycc, ((0, -h % 16), (0, -w % 16), (0, 0)), mode="edge")


def ds420(ycc):
    """Padded (H, W, 3) -> Y (H, W), Cb, Cr (H/2, W/2), uint8."""
    c = ycc[..., 1:].astype(np.int64)
    s = c[0::2, 0::2] + c[0::2, 1::2] + c[1::2, 0::2] + c[1::2, 1::2]
    m = ((s + 2) >> 2).astype(np.uint8)
    return ycc[..., 0], m[..., 0], m[..., 1]


def tile(y, cb, cr):
    """Planes of a padded picture -> MB-tiled bytes."""
    h, w = y.shape
    out = bytearray()
    for my in range(h // 16):
        for mx in range(w // 16):
            out += y[16 * my:16 * my + 16, 16 * mx:16 * mx + 16].tobytes()
            out += cb[8 * my:8 * my + 8, 8 * mx:8 * mx + 8].tobytes()
            out += cr[8 * my:8 * my + 8, 8 * mx:8 * mx + 8].tobytes()
    return bytes(out)


def untile(buf, mbw, mbh):
    """MB-tiled bytes -> Y, Cb, Cr planes (for checks and for viewing)."""
    a = np.frombuffer(buf, dtype=np.uint8).reshape(mbh, mbw, 384)
    y = a[..., :256].reshape(mbh, mbw, 16, 16).transpose(0, 2, 1, 3).reshape(mbh * 16, mbw * 16)
    cb = a[..., 256:320].reshape(mbh, mbw, 8, 8).transpose(0, 2, 1, 3).reshape(mbh * 8, mbw * 8)
    cr = a[..., 320:].reshape(mbh, mbw, 8, 8).transpose(0, 2, 1, 3).reshape(mbh * 8, mbw * 8)
    return y, cb, cr


def to420(ycc):
    """(h, w, 3) YCbCr 4:4:4 -> padded planes Y (16 mbh, 16 mbw), Cb, Cr (8 mbh, 8 mbw)."""
    h, w, _ = ycc.shape
    p = np.pad(ycc, ((0, h % 2), (0, -w % 16), (0, 0)), mode="edge")
    y, cb, cr = ds420(p)
    y = y[:h]
    rows = -h % 16
    return (np.pad(y, ((0, rows), (0, 0)), mode="edge"),
            np.pad(cb, ((0, (h + rows) // 2 - cb.shape[0]), (0, 0)), mode="edge"),
            np.pad(cr, ((0, (h + rows) // 2 - cr.shape[0]), (0, 0)), mode="edge"))


def planes(raw, sel, is422):
    return to420(csc(unpack(raw, is422), sel))


def frame_bytes(raw, sel, is422):
    """Tap pixels (h, w) of one frame -> the bytes fe_video writes to the input buffer."""
    return tile(*planes(raw, sel, is422))


def avi_word(valid=1, y=0, c=0, ec=0, q=0, yq=0, vic=0):
    """vid_avi[20:0] = {avi_valid, vic[7:0], yq[1:0], q[1:0], ec[2:0], c[1:0], y[2:0]}."""
    return (valid << 20) | (vic << 12) | (yq << 10) | (q << 8) | (ec << 5) | (c << 3) | y


def decode_avi(avi, hdmi, v_active, ovr=0):
    """The format decision of fe_frame: -> (in_type, is422, ycc, limited, unsupported).
    ovr: input range override (fe_cfg[3:2]): 0 / 3 auto, 1 full, 2 limited."""
    valid = (avi >> 20) & 1
    vic, yq, q = (avi >> 12) & 0xFF, (avi >> 10) & 3, (avi >> 8) & 3
    ec, c, y = (avi >> 5) & 7, (avi >> 3) & 3, avi & 7
    if not (hdmi and valid):
        lim = ovr == 2
        return (1 if lim else 0), False, False, lim, False
    if y == 0:
        lim = q == 1 or (q in (0, 3) and vic >= 2)
        if ovr in (1, 2):
            lim = ovr == 2
        return (1 if lim else 0), False, False, lim, False
    if y > 2:
        return 0, False, False, False, True
    lim = yq != 1
    if ovr in (1, 2):
        lim = ovr == 2
    is601 = c == 1 or (c == 3 and ec in (0, 2, 3)) or (c == 0 and v_active <= 576)
    return (4 if is601 else 2) + (0 if lim else 1), y == 1, True, lim, False
