"""SPS/PPS writer matching what hardh264's h264header assumes.

h264header hard-codes these slice-header choices, so the parameter sets
must agree with them:
  - seq/pic parameter set id 0;
  - log2_max_frame_num_minus4 = 0 (frame_num is u(4));
  - pic_order_cnt_type = 2 (no POC fields in the slice header);
  - pic_init_qp = 26 (slice_qp_delta = QP - 26), CAVLC;
  - deblocking_filter_control_present_flag = 0: the slice header carries no
    deblocking fields, so the decoder's loop filter is ON. For intra-only
    streams that is harmless (intra prediction uses unfiltered samples) and
    the decoder's unfiltered output equals the encoder reconstruction.

Options for the new core (Phase 6b, which codes P slices with the loop
filter off): `--num-ref-frames N` (default 1) and `--deblocking-off`
(deblocking_filter_control_present_flag = 1; every slice then carries
disable_deblocking_filter_idc = 1). Without options the output is the old
core's, byte for byte.

VUI options (Phase 7): `--limited-range` (video_full_range_flag = 0; the
default is full range) and `--no-colour-desc` (no colour description; the
default signals BT.709 primaries, transfer and matrix), `--chroma-loc T`
(chroma_loc_info_present_flag = 1, chroma_sample_loc_type_top_field =
_bottom_field = T; not signalled by default, so the regression's headers stay
as they were). The PS signals T = 1, the siting of the video half's 2 x 2
chroma mean (docs/phases/data/chroma-siting.md).

The PS writes the same bytes in the real system (PLAN.md section 3):
sw/pump/h264hdr.c, checked byte for byte against this file by make
pump-test (sw/pump/test/ts_model.py). aud() is the access unit delimiter
that pump puts in front of every access unit in the TS.
"""


class BitWriter:
    def __init__(self):
        self.bits = []

    def u(self, n, v):
        for i in range(n - 1, -1, -1):
            self.bits.append((v >> i) & 1)

    def ue(self, v):
        v += 1
        n = v.bit_length()
        self.u(n - 1, 0)
        self.u(n, v)

    def se(self, v):
        self.ue(2 * v - 1 if v > 0 else -2 * v)

    def trailing(self):
        self.bits.append(1)
        while len(self.bits) % 8:
            self.bits.append(0)

    def bytes(self):
        out = bytearray()
        for i in range(0, len(self.bits), 8):
            b = 0
            for bit in self.bits[i:i + 8]:
                b = (b << 1) | bit
            out.append(b)
        return bytes(out)


def ebsp(rbsp):
    """Insert emulation-prevention bytes."""
    out = bytearray()
    zeros = 0
    for b in rbsp:
        if zeros >= 2 and b <= 3:
            out.append(3)
            zeros = 0
        out.append(b)
        zeros = zeros + 1 if b == 0 else 0
    return bytes(out)


def nal(nal_type, rbsp, ref_idc=3):
    return b"\x00\x00\x00\x01" + bytes([(ref_idc << 5) | nal_type]) + ebsp(rbsp)


def sps(width, height, level_idc=51, full_range=True, bt709=True, num_ref_frames=1,
        chroma_loc=None):
    """width/height: displayed size; coded size is rounded up to 16. chroma_loc: None (not
    signalled) or the chroma_sample_loc_type (0..5) of both fields."""
    mbw = (width + 15) // 16
    mbh = (height + 15) // 16
    w = BitWriter()
    w.u(8, 66)          # profile_idc: Baseline
    # constraint_set0 (Baseline conformance) and set1 (Main-decodable): the
    # stream uses no FMO/ASO/redundant slices, so it is Constrained Baseline.
    w.u(1, 1)
    w.u(1, 1)
    w.u(1, 0)
    w.u(1, 0)
    w.u(4, 0)
    w.u(8, level_idc)
    w.ue(0)             # seq_parameter_set_id
    w.ue(0)             # log2_max_frame_num_minus4
    w.ue(2)             # pic_order_cnt_type
    w.ue(num_ref_frames)
    w.u(1, 0)           # gaps_in_frame_num_value_allowed_flag
    w.ue(mbw - 1)
    w.ue(mbh - 1)
    w.u(1, 1)           # frame_mbs_only_flag
    w.u(1, 1)           # direct_8x8_inference_flag
    crop_r = (mbw * 16 - width) // 2
    crop_b = (mbh * 16 - height) // 2
    if crop_r or crop_b:
        w.u(1, 1)
        w.ue(0)
        w.ue(crop_r)
        w.ue(0)
        w.ue(crop_b)
    else:
        w.u(1, 0)
    w.u(1, 1)           # vui_parameters_present_flag
    w.u(1, 0)           # aspect_ratio_info_present_flag
    w.u(1, 0)           # overscan_info_present_flag
    w.u(1, 1)           # video_signal_type_present_flag
    w.u(3, 5)           # video_format: unspecified
    w.u(1, 1 if full_range else 0)
    w.u(1, 1 if bt709 else 0)   # colour_description_present_flag
    if bt709:
        w.u(8, 1)       # colour_primaries BT.709
        w.u(8, 1)       # transfer_characteristics BT.709
        w.u(8, 1)       # matrix_coefficients BT.709
    w.u(1, 0 if chroma_loc is None else 1)  # chroma_loc_info_present_flag
    if chroma_loc is not None:
        w.ue(chroma_loc)    # chroma_sample_loc_type_top_field
        w.ue(chroma_loc)    # chroma_sample_loc_type_bottom_field
    w.u(1, 0)           # timing_info_present_flag
    w.u(1, 0)           # nal_hrd_parameters_present_flag
    w.u(1, 0)           # vcl_hrd_parameters_present_flag
    w.u(1, 0)           # pic_struct_present_flag
    w.u(1, 0)           # bitstream_restriction_flag
    w.trailing()
    return nal(7, w.bytes())


def aud(idr):
    """Access unit delimiter: primary_pic_type 0 (I) for an IDR, 1 (I or P) otherwise."""
    w = BitWriter()
    w.u(3, 0 if idr else 1)
    w.trailing()
    return nal(9, w.bytes(), ref_idc=0)


def pps(deblocking_off=False):
    w = BitWriter()
    w.ue(0)             # pic_parameter_set_id
    w.ue(0)             # seq_parameter_set_id
    w.u(1, 0)           # entropy_coding_mode_flag: CAVLC
    w.u(1, 0)           # pic_order_present_flag
    w.ue(0)             # num_slice_groups_minus1
    w.ue(0)             # num_ref_idx_l0_active_minus1
    w.ue(0)             # num_ref_idx_l1_active_minus1
    w.u(1, 0)           # weighted_pred_flag
    w.u(2, 0)           # weighted_bipred_idc
    w.se(0)             # pic_init_qp_minus26
    w.se(0)             # pic_init_qs_minus26
    w.se(0)             # chroma_qp_index_offset
    w.u(1, 1 if deblocking_off else 0)  # deblocking_filter_control_present_flag
    w.u(1, 0)           # constrained_intra_pred_flag
    w.u(1, 0)           # redundant_pic_cnt_present_flag
    w.trailing()
    return nal(8, w.bytes())


if __name__ == "__main__":
    import argparse
    import sys
    ap = argparse.ArgumentParser(description="print SPS+PPS (Annex B) for a W x H stream")
    ap.add_argument("width", type=int)
    ap.add_argument("height", type=int)
    ap.add_argument("--num-ref-frames", type=int, default=1)
    ap.add_argument("--deblocking-off", action="store_true",
                    help="PPS deblocking_filter_control_present_flag = 1 (slices disable the filter)")
    ap.add_argument("--limited-range", action="store_true",
                    help="VUI video_full_range_flag = 0 (default: full range)")
    ap.add_argument("--no-colour-desc", action="store_true",
                    help="VUI without the BT.709 colour description")
    ap.add_argument("--chroma-loc", type=int, choices=range(6), metavar="T",
                    help="VUI chroma_sample_loc_type T for both fields (the PS writes 1)")
    a = ap.parse_args()
    sys.stdout.buffer.write(sps(a.width, a.height, num_ref_frames=a.num_ref_frames,
                                full_range=not a.limited_range, bt709=not a.no_colour_desc,
                                chroma_loc=a.chroma_loc)
                            + pps(deblocking_off=a.deblocking_off))
