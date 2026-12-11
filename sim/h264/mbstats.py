#!/usr/bin/env python3
"""Per-macroblock statistics of a Baseline CAVLC H.264 stream (Phase 6b, A3).

A small CAVLC slice-data parser (I and P slices: I_NxN, I_16x16, P_L0_16x16,
P_Skip; no I_PCM, no partitions below 16x16) that records, for every MB of
the chosen frames, what the bitstream side of an encoder has to produce:

  * MB type, MB bits (slice data, RBSP, without emulation prevention), the
    bits of the MB header part (mb_skip_run .. mb_qp_delta);
  * per 4x4/2x2 residual block, in bitstream order: block kind, TotalCoeff,
    TrailingOnes and the length of every CAVLC syntax element
    (coeff_token, trailing-ones signs, each level, total_zeros, each
    run_before).

That is the input of the cycle model (cycle_model.py): token counts and
lengths per block decide how many cycles the CAVLC engine and the packer
need. The parser is its own check: it must consume every slice exactly up
to rbsp_slice_trailing_bits and see PicSizeInMbs MBs.

    sim/h264/mbstats.py STREAM.264 -o OUT.json.gz [--frames 1]

The coeff_token/total_zeros/run_before tables come from the independent
CAVLC model sim/hardh264/cocotb/cavlc_model.py (inverted here).
"""
import argparse
import gzip
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "hardh264" / "cocotb"))
import cavlc_model as cm  # noqa: E402

# --- inverted CAVLC tables: code string -> value ---------------------------

def _inv(lens, bits, key):
    d = {}
    for i, (n, b) in enumerate(zip(lens, bits)):
        if n:
            d[format(b, "0%db" % n)] = key(i)
    return d


CT = [_inv(cm._CT_LEN[t], cm._CT_BITS[t], lambda k: (k >> 2, k & 3)) for t in range(3)]
CT_CDC = _inv(cm._CDC_CT_LEN, cm._CDC_CT_BITS, lambda k: (k >> 2, k & 3))
TZ = [_inv(cm._TZ_LEN[i], cm._TZ_BITS[i], lambda z: z) for i in range(15)]
TZ_CDC = [_inv(cm._CDC_TZ_LEN[i], cm._CDC_TZ_BITS[i], lambda z: z) for i in range(3)]
RB = [_inv(cm._RB_LEN[i], cm._RB_BITS[i], lambda r: r) for i in range(7)]

# Table 9-4, ChromaArrayType 1/2: codeNum -> coded_block_pattern
CBP_INTRA = [47, 31, 15, 0, 23, 27, 29, 30, 7, 11, 13, 14, 39, 43, 45, 46,
             16, 3, 5, 10, 12, 19, 21, 26, 28, 35, 37, 42, 44, 1, 2, 4,
             8, 17, 18, 20, 24, 6, 9, 22, 25, 32, 33, 34, 36, 40, 38, 41]
CBP_INTER = [0, 16, 1, 2, 4, 8, 32, 3, 5, 10, 12, 15, 47, 7, 11, 13,
             14, 6, 9, 31, 35, 37, 42, 44, 33, 34, 36, 40, 39, 43, 45, 46,
             17, 18, 20, 24, 19, 21, 26, 28, 23, 27, 29, 30, 22, 25, 38, 41]

# block kinds
LUMA4x4, I16DC, I16AC, CDC, CAC = "L", "D", "A", "c", "a"


class Bits:
    def __init__(self, rbsp):
        self.s = "".join(format(b, "08b") for b in rbsp)
        self.p = 0

    def u(self, n):
        if n == 0:
            return 0
        v = int(self.s[self.p:self.p + n], 2)
        self.p += n
        return v

    def ue(self):
        z = self.s.index("1", self.p) - self.p
        self.p += z + 1
        return (1 << z) - 1 + self.u(z)

    def se(self):
        k = self.ue()
        return (k + 1) // 2 if k & 1 else -(k // 2)

    def vlc(self, table, maxlen=16):
        for n in range(1, maxlen + 1):
            c = self.s[self.p:self.p + n]
            if c in table:
                self.p += n
                return table[c], n
        raise ValueError("no VLC match at bit %d: %s" % (self.p, self.s[self.p:self.p + 16]))

    def more_rbsp_data(self):
        last1 = self.s.rindex("1")
        return self.p < last1


def nal_units(data):
    i = data.find(b"\x00\x00\x01")
    while i >= 0:
        j = data.find(b"\x00\x00\x01", i + 3)
        end = len(data) if j < 0 else j
        nal = data[i + 3:end].rstrip(b"\x00")
        if nal:
            yield nal[0] & 0x1f, (nal[0] >> 5) & 3, nal[1:].replace(b"\x00\x00\x03", b"\x00\x00")
        i = j


def residual_block(b, nc, maxc, kind):
    """Parse one residual_block_cavlc; return (total_coeff, record)."""
    if kind == CDC:
        (tc, t1), ctl = b.vlc(CT_CDC)
    elif nc >= 8:
        v = b.u(6)
        ctl = 6
        tc, t1 = (0, 0) if v == 3 else ((v >> 2) + 1, v & 3)
    else:
        (tc, t1), ctl = b.vlc(CT[0 if nc < 2 else 1 if nc < 4 else 2])
    rec = [kind, tc, t1, ctl, [], 0, []]   # kind tc t1 ct_len level_lens tz_len run_lens
    if tc == 0:
        return 0, rec
    b.u(t1)                                # trailing-ones signs
    suffix = 1 if tc > 10 and t1 < 3 else 0
    for i in range(tc - t1):
        p0 = b.p
        prefix = b.s.index("1", b.p) - b.p
        b.p += prefix + 1
        if prefix == 14 and suffix == 0:
            ssize = 4
        elif prefix >= 15:
            ssize = prefix - 3
        else:
            ssize = suffix
        code = (min(15, prefix) << suffix) + b.u(ssize)
        if prefix >= 15 and suffix == 0:
            code += 15
        if prefix >= 16:
            code += (1 << (prefix - 3)) - 4096
        if i == 0 and t1 < 3:
            code += 2
        level = (code + 2) >> 1 if code % 2 == 0 else (-code - 1) >> 1
        if suffix == 0:
            suffix = 1
        if abs(level) > (3 << (suffix - 1)) and suffix < 6:
            suffix += 1
        rec[4].append(b.p - p0)
    tz = 0
    if tc < maxc:
        p0 = b.p
        tz = b.vlc(TZ_CDC[tc - 1] if kind == CDC else TZ[tc - 1])[0]
        rec[5] = b.p - p0
    zl = tz
    for i in range(tc - 1):
        if zl <= 0:
            break
        run, n = b.vlc(RB[min(zl, 7) - 1])
        rec[6].append(n)
        zl -= run
    return tc, rec


def parse_sps(b):
    b.u(24)
    b.ue()
    log2_mfn = b.ue() + 4
    poc = b.ue()
    assert poc == 2, "only pic_order_cnt_type 2"
    b.ue()
    b.u(1)
    mbw = b.ue() + 1
    mbh = b.ue() + 1
    return dict(log2_mfn=log2_mfn, mbw=mbw, mbh=mbh)


def parse_pps(b):
    b.ue(); b.ue()
    assert b.u(1) == 0, "CAVLC only"
    b.u(1)
    assert b.ue() == 0
    b.ue(); b.ue(); b.u(1); b.u(2)
    qp0 = 26 + b.se()
    b.se(); b.se()
    dbk = b.u(1)
    return dict(qp0=qp0, dbk=dbk)


def parse_slice(b, nal_type, ref_idc, sps, pps):
    first_mb = b.ue()
    st = b.ue() % 5
    assert st in (0, 2), "P or I slices only"
    b.ue()
    b.u(sps["log2_mfn"])
    if nal_type == 5:
        b.ue()
    if st == 0:
        if b.u(1):
            b.ue()
        assert b.u(1) == 0, "no ref_pic_list_modification"
    if ref_idc:
        if nal_type == 5:
            b.u(2)
        else:
            assert b.u(1) == 0, "no MMCO"
    b.se()
    if pps["dbk"]:
        if b.ue() != 1:
            b.se(); b.se()
    mbw, mbh = sps["mbw"], sps["mbh"]
    n = mbw * mbh
    tcl = {}    # (mbx*4+bx, mby*4+by) -> luma total_coeff
    tcc = {}    # (comp, mbx*2+bx, mby*2+by) -> chroma AC total_coeff
    mbs = []
    addr = first_mb

    def nc_of(tab, ka, kb):
        a, bb = tab.get(ka), tab.get(kb)
        if a is not None and bb is not None:
            return (a + bb + 1) >> 1
        return a if a is not None else (bb if bb is not None else 0)

    while addr < n:
        mbx, mby = addr % mbw, addr // mbw
        p0 = b.p
        if st == 0:
            run = b.ue()
            skip_bits = b.p - p0
            for _ in range(run):
                mx, my = addr % mbw, addr // mbw
                for by in range(4):
                    for bx in range(4):
                        tcl[(mx * 4 + bx, my * 4 + by)] = 0
                for c in range(2):
                    for by in range(2):
                        for bx in range(2):
                            tcc[(c, mx * 2 + bx, my * 2 + by)] = 0
                mbs.append(dict(t="S", bits=0, hdr=0, blk=[]))
                addr += 1
            if mbs and run:
                mbs[-run]["bits"] = skip_bits       # the run is charged to its first MB
                mbs[-run]["hdr"] = skip_bits
            if addr >= n:
                break
            if not b.more_rbsp_data():
                break
            mbx, mby = addr % mbw, addr // mbw
        mb_type = b.ue()
        inter = False
        if st == 0:
            if mb_type < 5:
                assert mb_type == 0, "P_L0_16x16 only (mb_type %d)" % mb_type
                inter = True
            else:
                mb_type -= 5
        if inter:
            t = "P"
            b.se(); b.se()                    # mvd_l0 x, y (num_ref_idx_active 1: no ref_idx)
            cbp = CBP_INTER[b.ue()]
        else:
            assert mb_type != 25, "I_PCM not supported"
            if mb_type == 0:
                t = "I4"
                for _ in range(16):
                    if not b.u(1):
                        b.u(3)
                b.ue()
                cbp = CBP_INTRA[b.ue()]
            else:
                t = "I16"
                m = mb_type - 1
                cbp = ((m // 4) % 3) << 4 | (15 if m >= 12 else 0)
                b.ue()
        cbpl, cbpc = cbp & 15, cbp >> 4
        if cbp or t == "I16":
            b.se()
        hdr = b.p - p0
        blk = []
        if t == "I16":
            nc = nc_of(tcl, (mbx * 4 - 1, mby * 4) if mbx else None, (mbx * 4, mby * 4 - 1) if mby else None)
            blk.append(residual_block(b, nc, 16, I16DC)[1])
        for i8 in range(4):
            for i4 in range(4):
                bx = (i8 % 2) * 2 + (i4 % 2)
                by = (i8 // 2) * 2 + (i4 // 2)
                gx, gy = mbx * 4 + bx, mby * 4 + by
                if cbpl >> i8 & 1:
                    nc = nc_of(tcl, (gx - 1, gy) if gx else None, (gx, gy - 1) if gy else None)
                    tc, rec = residual_block(b, nc, 15 if t == "I16" else 16,
                                             I16AC if t == "I16" else LUMA4x4)
                    blk.append(rec)
                else:
                    tc = 0
                tcl[(gx, gy)] = tc
        if cbpc:
            for c in range(2):
                blk.append(residual_block(b, -1, 4, CDC)[1])
        for c in range(2):
            for by in range(2):
                for bx in range(2):
                    gx, gy = mbx * 2 + bx, mby * 2 + by
                    if cbpc == 2:
                        nc = nc_of(tcc, (c, gx - 1, gy) if gx else None, (c, gx, gy - 1) if gy else None)
                        tc, rec = residual_block(b, nc, 15, CAC)
                        blk.append(rec)
                    else:
                        tc = 0
                    tcc[(c, gx, gy)] = tc
        mbs.append(dict(t=t, bits=b.p - p0, hdr=hdr, blk=blk))
        addr += 1
    assert addr == n, "slice covers %d of %d MBs" % (addr, n)
    assert b.s.rindex("1") == b.p and b.p > len(b.s) - 9, "slice not consumed exactly (bit %d of %d)" % (b.p, len(b.s))
    return dict(slice_type="P" if st == 0 else "I", mbw=mbw, mbh=mbh, mbs=mbs)


def parse_stream(path, frames=1, size=None):
    """size "WxH": parameter sets for raw bench output without SPS/PPS
    (h264hdr.py defaults: log2_max_frame_num 4, pic_init_qp 26)."""
    data = Path(path).read_bytes()
    sps = pps = None
    if size:
        w, h = (int(v) for v in size.split("x"))
        sps = dict(log2_mfn=4, mbw=(w + 15) // 16, mbh=(h + 15) // 16)
        pps = dict(qp0=26, dbk=0)
    out = []
    for nal_type, ref_idc, rbsp in nal_units(data):
        if nal_type == 7:
            sps = parse_sps(Bits(rbsp))
        elif nal_type == 8:
            pps = parse_pps(Bits(rbsp))
        elif nal_type in (1, 5):
            out.append(parse_slice(Bits(rbsp), nal_type, ref_idc, sps, pps))
            if len(out) >= frames:
                break
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("stream")
    ap.add_argument("-o", "--out", required=True, help="output .json.gz")
    ap.add_argument("--frames", type=int, default=1)
    ap.add_argument("--size", help="WxH, for streams without SPS/PPS (raw bench output)")
    a = ap.parse_args()
    fr = parse_stream(a.stream, a.frames, a.size)
    with gzip.open(a.out, "wt") as f:
        json.dump(dict(stream=str(a.stream), frames=fr), f, separators=(",", ":"))
    for i, s in enumerate(fr):
        bits = [m["bits"] for m in s["mbs"]]
        print("%s frame %d %s: %d MBs, %.1f bits/MB, max %d" % (
            a.stream, i, s["slice_type"], len(bits), sum(bits) / len(bits), max(bits)))


if __name__ == "__main__":
    main()
