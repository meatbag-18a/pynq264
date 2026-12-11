"""Bitstream reference model of the new mode A core's S3 stage (Phase 6b R1).

Written from the H.264 standard (7.3.4 slice_data, 7.3.5 macroblock_layer,
7.3.3 slice_header, 9.1 Exp-Golomb, 9.2 CAVLC, 8.3.1.1 Intra4x4PredMode
prediction, 9.2.1 nC, 8.4.1.3 MV prediction, 8.4.1.1 P_Skip MV), not from
any RTL. It is the bit-exact model for the S3 RTL (header writer, CAVLC
engine, packer) and, together with recon.py, generates hand-built streams
that ffmpeg decodes (check_streams.py).

Scope is exactly what the core emits (docs/h264-core.md §1):
  * one slice per picture, I (IDR or not) and P slices, slice_type 2 / 0;
  * SPS/PPS as sim/hardh264/h264hdr.py writes them: log2_max_frame_num 4,
    POC type 2, pic_init_qp 26, num_ref_idx_l0_active 1, optionally
    deblocking_filter_control_present_flag = 1 (slices then carry
    disable_deblocking_filter_idc = 1);
  * MB types I_NxN (I4x4), I_16x16, P_L0_16x16 and P_Skip (a P_L0_16x16 MB
    with CBP 0 and MV == the P_Skip MV is coded as skip, spec §1).

MB records (class MB) carry what the S3 MB record carries: type, modes,
absolute MV (the model derives the mvd), QP delta and the quantised levels.
Levels are in zig-zag scan order per block (index 0 = lowest frequency;
for AC blocks index 0 is unused and must be 0).
"""
import sys
from dataclasses import dataclass, field
from pathlib import Path

_SIM = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(_SIM / "hardh264" / "cocotb"))
sys.path.insert(0, str(_SIM / "hardh264"))
import cavlc_model  # noqa: E402  independent CAVLC encoder (sim/hardh264/cocotb)
import h264hdr      # noqa: E402  SPS/PPS writer and ebsp()

encode_block = cavlc_model.encode_block
ebsp = h264hdr.ebsp

# frame zig-zag scan: scan index -> raster index (x + 4*y) in the 4x4 block
ZIGZAG = [0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15]

# Table 9-4 (ChromaArrayType 1): codeNum -> coded_block_pattern
CBP_INTRA = [47, 31, 15, 0, 23, 27, 29, 30, 7, 11, 13, 14, 39, 43, 45, 46,
             16, 3, 5, 10, 12, 19, 21, 26, 28, 35, 37, 42, 44, 1, 2, 4,
             8, 17, 18, 20, 24, 6, 9, 22, 25, 32, 33, 34, 36, 40, 38, 41]
CBP_INTER = [0, 16, 1, 2, 4, 8, 32, 3, 5, 10, 12, 15, 47, 7, 11, 13,
             14, 6, 9, 31, 35, 37, 42, 44, 33, 34, 36, 40, 39, 43, 45, 46,
             17, 18, 20, 24, 19, 21, 26, 28, 23, 27, 29, 30, 22, 25, 38, 41]
CBP_INTRA_CODE = {c: i for i, c in enumerate(CBP_INTRA)}
CBP_INTER_CODE = {c: i for i, c in enumerate(CBP_INTER)}

I4, I16, P16, PSKIP = "I4", "I16", "P16", "PSKIP"


class BitWriter:
    """MSB-first bit writer; also records (value, length) syntax elements."""

    def __init__(self):
        self.s = []

    def u(self, n, v):
        if n:
            assert 0 <= v < (1 << n), (n, v)
            self.s.append(format(v, "0%db" % n))

    def bits(self, b):
        self.s.append(b)

    def ue(self, v):
        assert v >= 0
        v += 1
        n = v.bit_length()
        self.u(2 * n - 1, v)

    def se(self, v):
        self.ue(2 * v - 1 if v > 0 else -2 * v)

    def te(self, rng, v):
        if rng > 1:
            self.ue(v)
        else:
            self.u(1, 1 - v)

    def nbits(self):
        return sum(len(x) for x in self.s)

    def string(self):
        return "".join(self.s)

    def trailing(self):
        """rbsp_trailing_bits: stop bit, then zeros to a byte boundary."""
        self.s.append("1")
        n = self.nbits() % 8
        if n:
            self.s.append("0" * (8 - n))

    def rbsp(self):
        s = self.string()
        assert len(s) % 8 == 0
        return bytes(int(s[i:i + 8], 2) for i in range(0, len(s), 8))


def ue_code(v):
    """(value, length) of ue(v)."""
    v += 1
    n = v.bit_length()
    return v, 2 * n - 1


def se_code(v):
    return ue_code(2 * v - 1 if v > 0 else -2 * v)


def blk_xy(b):
    """luma4x4BlkIdx -> (x, y) in 4x4-block units inside the MB (6.4.3)."""
    return ((b >> 2) & 1) * 2 + (b & 1), (b >> 3) * 2 + ((b >> 1) & 1)


def xy_blk(x, y):
    return 8 * (y >> 1) + 4 * (x >> 1) + 2 * (y & 1) + (x & 1)


def total_coeff(levels):
    return sum(1 for c in levels if c)


@dataclass
class MB:
    kind: str                       # I4, I16 or P16 (P_Skip is decided by the writer)
    i4modes: list = field(default_factory=lambda: [2] * 16)   # by luma4x4BlkIdx
    i16mode: int = 2                # 0 V, 1 H, 2 DC, 3 plane
    cmode: int = 0                  # 0 DC, 1 H, 2 V, 3 plane
    mv: tuple = (0, 0)              # absolute MV, quarter-pel
    qp_delta: int = 0
    luma: list = field(default_factory=lambda: [[0] * 16 for _ in range(16)])   # [blkIdx][scan]
    dc: list = field(default_factory=lambda: [0] * 16)          # I16 DC levels, scan order
    cdc: list = field(default_factory=lambda: [[0] * 4 for _ in range(2)])      # [Cb/Cr][4]
    cac: list = field(default_factory=lambda: [[[0] * 16 for _ in range(4)] for _ in range(2)])

    def cbp(self):
        if self.kind == I16:
            luma = 15 if any(any(b[1:]) for b in self.luma) else 0
        else:
            luma = sum(1 << i8 for i8 in range(4)
                       if any(any(self.luma[4 * i8 + k]) for k in range(4)))
        if any(any(b[1:]) for c in self.cac for b in c):
            chroma = 2
        elif any(any(c) for c in self.cdc):
            chroma = 1
        else:
            chroma = 0
        return chroma << 4 | luma


@dataclass
class Ctx:
    """What later MBs need to know about a decoded MB."""
    kind: str
    i4modes: list = None            # only for I4
    tcl: list = field(default_factory=lambda: [0] * 16)               # by blkIdx
    tcc: list = field(default_factory=lambda: [[0] * 4 for _ in range(2)])
    mv: tuple = (0, 0)
    ref: int = -1                   # refIdxL0 (-1 intra)


class Picture:
    """Neighbour context of one slice (= one picture) during writing/decoding."""

    def __init__(self, mbw, mbh):
        self.mbw, self.mbh = mbw, mbh
        self.ctx = {}               # (mbx, mby) -> Ctx, for MBs already coded

    def get(self, mbx, mby):
        return self.ctx.get((mbx, mby))

    # --- 8.3.1.1: predIntra4x4PredMode -------------------------------------
    def pred_i4(self, mbx, mby, cur_modes, b):
        x, y = blk_xy(b)
        modes = []
        for nx, ny in ((x - 1, y), (x, y - 1)):
            if 0 <= nx and 0 <= ny:
                modes.append(cur_modes[xy_blk(nx, ny)])
                continue
            n = self.get(mbx + (nx >> 2), mby + (ny >> 2))
            if n is None:
                return 2                    # dcPredModePredictedFlag
            modes.append(n.i4modes[xy_blk(nx & 3, ny & 3)] if n.kind == I4 else 2)
        return min(modes)

    # --- 9.2.1: nC ----------------------------------------------------------
    @staticmethod
    def _avg(a, b):
        if a is not None and b is not None:
            return (a + b + 1) >> 1
        return a if a is not None else (b if b is not None else 0)

    def nc_luma(self, mbx, mby, cur_tcl, b):
        x, y = blk_xy(b)
        nn = []
        for nx, ny in ((x - 1, y), (x, y - 1)):
            if nx >= 0 and ny >= 0:
                nn.append(cur_tcl[xy_blk(nx, ny)])
            else:
                n = self.get(mbx + (nx >> 2), mby + (ny >> 2))
                nn.append(None if n is None else n.tcl[xy_blk(nx & 3, ny & 3)])
        return self._avg(*nn)

    def nc_chroma(self, mbx, mby, cur_tcc, c, b):
        x, y = b & 1, b >> 1
        nn = []
        for nx, ny in ((x - 1, y), (x, y - 1)):
            if nx >= 0 and ny >= 0:
                nn.append(cur_tcc[c][nx + 2 * ny])
            else:
                n = self.get(mbx + (nx >> 1), mby + (ny >> 1))
                nn.append(None if n is None else n.tcc[c][(nx & 1) + 2 * (ny & 1)])
        return self._avg(*nn)

    # --- 8.4.1.3 / 8.4.1.1: MV prediction for one 16x16 partition -------------
    def _nb(self, mbx, mby):
        """(available, refIdx, mv) of a neighbouring MB's partition."""
        if not (0 <= mbx < self.mbw and 0 <= mby < self.mbh):
            return False, -1, (0, 0)
        n = self.get(mbx, mby)
        if n is None:                       # not yet decoded (C to the right)
            return False, -1, (0, 0)
        if n.ref < 0:
            return True, -1, (0, 0)
        return True, n.ref, n.mv

    def mvp(self, mbx, mby):
        a = self._nb(mbx - 1, mby)
        b = self._nb(mbx, mby - 1)
        c = self._nb(mbx + 1, mby - 1)
        if not c[0]:
            c = self._nb(mbx - 1, mby - 1)
        if not b[0] and not c[0] and a[0]:
            b = c = a
        match = [n for n in (a, b, c) if n[1] == 0]
        if len(match) == 1:
            return match[0][2]
        med = lambda i: sorted((a[2][i], b[2][i], c[2][i]))[1]
        return med(0), med(1)

    def skip_mv(self, mbx, mby):
        a = self._nb(mbx - 1, mby)
        b = self._nb(mbx, mby - 1)
        if not a[0] or not b[0]:
            return 0, 0
        if (a[1] == 0 and a[2] == (0, 0)) or (b[1] == 0 and b[2] == (0, 0)):
            return 0, 0
        return self.mvp(mbx, mby)


@dataclass
class FrameParams:
    mbw: int
    mbh: int
    slice_type: str = "I"           # "I" or "P"
    idr: bool = True
    frame_num: int = 0              # mod 16
    idr_pic_id: int = 0
    qp: int = 26
    deblock_off: bool = True        # PPS deblocking_filter_control_present_flag = 1


def slice_header(w, fp):
    """7.3.3 for the core's slices (nal_ref_idc != 0 always)."""
    w.ue(0)                                         # first_mb_in_slice
    w.ue(0 if fp.slice_type == "P" else 2)          # slice_type
    w.ue(0)                                         # pic_parameter_set_id
    w.u(4, fp.frame_num & 15)                       # frame_num (log2_max_frame_num 4)
    if fp.idr:
        w.ue(fp.idr_pic_id)
    # pic_order_cnt_type 2: nothing
    if fp.slice_type == "P":
        w.u(1, 0)                                   # num_ref_idx_active_override_flag
        w.u(1, 0)                                   # ref_pic_list_reordering_flag_l0
    if fp.idr:
        w.u(1, 0)                                   # no_output_of_prior_pics_flag
        w.u(1, 0)                                   # long_term_reference_flag
    else:
        w.u(1, 0)                                   # adaptive_ref_pic_marking_mode_flag
    w.se(fp.qp - 26)                                # slice_qp_delta
    if fp.deblock_off:
        w.ue(1)                                     # disable_deblocking_filter_idc


def i16_mb_type(mb, cbp):
    return 1 + mb.i16mode + 4 * (cbp >> 4) + (12 if cbp & 15 else 0)


def write_mb(w, pic, fp, mbx, mby, mb, coded, blocks=None):
    """macroblock_layer() of one non-skipped MB; returns its Ctx.

    `coded` is the record after the P_Skip decision; mb_skip_run has
    already been written by the caller. If `blocks` is a list, one
    (kind, nC, levels, code) tuple per residual block is appended, in
    bitstream order (kind: 'L' luma 4x4, 'D' I16 DC, 'A' I16 AC,
    'c' chroma DC, 'a' chroma AC)."""
    cbp = mb.cbp()
    intra_off = 5 if fp.slice_type == "P" else 0
    ctx = Ctx(kind=mb.kind)
    if mb.kind == I4:
        w.ue(intra_off + 0)
        ctx.i4modes = list(mb.i4modes)
        for b in range(16):
            pm = pic.pred_i4(mbx, mby, ctx.i4modes, b)
            m = mb.i4modes[b]
            if m == pm:
                w.u(1, 1)
            else:
                w.u(1, 0)
                w.u(3, m if m < pm else m - 1)
        w.ue(mb.cmode)
    elif mb.kind == I16:
        w.ue(intra_off + i16_mb_type(mb, cbp))
        w.ue(mb.cmode)
    else:
        assert fp.slice_type == "P"
        w.ue(0)                                     # P_L0_16x16
        # num_ref_idx_l0_active_minus1 == 0: no ref_idx_l0
        mvp = pic.mvp(mbx, mby)
        w.se(mb.mv[0] - mvp[0])
        w.se(mb.mv[1] - mvp[1])
        ctx.ref, ctx.mv = 0, tuple(mb.mv)
    if mb.kind != I16:
        w.ue((CBP_INTRA_CODE if mb.kind == I4 else CBP_INTER_CODE)[cbp])
    if cbp or mb.kind == I16:
        w.se(mb.qp_delta)
    else:
        assert mb.qp_delta == 0, "mb_qp_delta not coded for CBP 0"

    def block(kind, nc, levels):
        code = encode_block(levels, nc)
        w.bits(code)
        if blocks is not None:
            blocks.append((kind, nc, list(levels), code))
        return total_coeff(levels)

    # residual(): I16 DC, luma blocks, chroma DC, chroma AC
    if mb.kind == I16:
        block("D", pic.nc_luma(mbx, mby, ctx.tcl, 0), mb.dc)
    for b in range(16):
        if cbp >> (b >> 2) & 1:
            nc = pic.nc_luma(mbx, mby, ctx.tcl, b)
            if mb.kind == I16:
                ctx.tcl[b] = block("A", nc, mb.luma[b][1:])
            else:
                ctx.tcl[b] = block("L", nc, mb.luma[b])
    if cbp >> 4:
        for c in range(2):
            block("c", -1, mb.cdc[c])
    if cbp >> 4 == 2:
        for c in range(2):
            for b in range(4):
                ctx.tcc[c][b] = block("a", pic.nc_chroma(mbx, mby, ctx.tcc, c, b), mb.cac[c][b][1:])
    return ctx


def is_skip(pic, mbx, mby, mb):
    return mb.kind == P16 and mb.cbp() == 0 and tuple(mb.mv) == pic.skip_mv(mbx, mby)


def slice_data(w, fp, mbs, blocks=None, mbinfo=None):
    """7.3.4 slice_data() for one slice covering the picture, mbs in raster
    order. mbinfo (list) receives per MB: (coded type, Ctx)."""
    pic = Picture(fp.mbw, fp.mbh)
    assert len(mbs) == fp.mbw * fp.mbh
    run = 0
    for addr, mb in enumerate(mbs):
        mbx, mby = addr % fp.mbw, addr // fp.mbw
        if fp.slice_type == "P" and is_skip(pic, mbx, mby, mb):
            run += 1
            ctx = Ctx(kind=PSKIP, mv=tuple(mb.mv), ref=0)
            pic.ctx[(mbx, mby)] = ctx
            if mbinfo is not None:
                mbinfo.append((PSKIP, ctx))
            continue
        assert fp.slice_type == "P" or mb.kind != P16
        if fp.slice_type == "P":
            w.ue(run)
            run = 0
        ctx = write_mb(w, pic, fp, mbx, mby, mb, mb, blocks)
        pic.ctx[(mbx, mby)] = ctx
        if mbinfo is not None:
            mbinfo.append((mb.kind, ctx))
    if run:
        w.ue(run)                                   # skip run ending the slice


def slice_rbsp(fp, mbs, blocks=None, mbinfo=None):
    w = BitWriter()
    slice_header(w, fp)
    slice_data(w, fp, mbs, blocks, mbinfo)
    w.trailing()
    return w.rbsp()


def nal(nal_type, rbsp, ref_idc=3):
    """Annex B: 4-byte start code, NAL header, EBSP."""
    return b"\x00\x00\x00\x01" + bytes([(ref_idc << 5) | nal_type]) + ebsp(rbsp)


def slice_nal(fp, mbs, **kw):
    return nal(5 if fp.idr else 1, slice_rbsp(fp, mbs, **kw))


def headers(fp):
    """SPS + PPS for the new core (h264hdr with num_ref_frames 1 and,
    if fp.deblock_off, deblocking_filter_control_present_flag = 1)."""
    return h264hdr.sps(16 * fp.mbw, 16 * fp.mbh, num_ref_frames=1) + h264hdr.pps(deblocking_off=fp.deblock_off)
