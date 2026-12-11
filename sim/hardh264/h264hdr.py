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

The PS writes the same bytes in the real system (PLAN.md section 3).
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


def sps(width, height, level_idc=51, full_range=True, bt709=True, num_ref_frames=1):
    """width/height: displayed size; coded size is rounded up to 16."""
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
    w.u(1, 0)           # chroma_loc_info_present_flag
    w.u(1, 0)           # timing_info_present_flag
    w.u(1, 0)           # nal_hrd_parameters_present_flag
    w.u(1, 0)           # vcl_hrd_parameters_present_flag
    w.u(1, 0)           # pic_struct_present_flag
    w.u(1, 0)           # bitstream_restriction_flag
    w.trailing()
    return nal(7, w.bytes())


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
    a = ap.parse_args()
    sys.stdout.buffer.write(sps(a.width, a.height, num_ref_frames=a.num_ref_frames)
                            + pps(deblocking_off=a.deblocking_off))
