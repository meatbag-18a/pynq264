#include "h264hdr.h"

/* RBSP bit writer (MSB first) into a small buffer */
struct bw {
	uint8_t b[48];
	unsigned n;                 /* bits written */
};

static void u(struct bw *w, unsigned bits, uint32_t v)
{
	while (bits--) {
		unsigned i = w->n >> 3;
		if (!(w->n & 7))
			w->b[i] = 0;
		if (v >> bits & 1)
			w->b[i] |= (uint8_t)(0x80u >> (w->n & 7));
		w->n++;
	}
}

static void ue(struct bw *w, uint32_t v)
{
	uint32_t x = v + 1;
	unsigned len = 0;
	while (x >> len > 1)
		len++;
	u(w, len, 0);
	u(w, len + 1, x);
}

static void se(struct bw *w, int32_t v)
{
	ue(w, v > 0 ? 2u * (uint32_t)v - 1 : 2u * (uint32_t)-v);
}

static void trailing(struct bw *w)
{
	u(w, 1, 1);
	while (w->n & 7)
		u(w, 1, 0);
}

/* start code, NAL header, RBSP with emulation prevention */
static unsigned nal(uint8_t *out, unsigned ref_idc, unsigned type, const struct bw *w)
{
	unsigned k = 0, zeros = 0;
	out[k++] = 0;
	out[k++] = 0;
	out[k++] = 0;
	out[k++] = 1;
	out[k++] = (uint8_t)(ref_idc << 5 | type);
	for (unsigned i = 0; i < w->n >> 3; i++) {
		uint8_t b = w->b[i];
		if (zeros >= 2 && b <= 3) {
			out[k++] = 3;
			zeros = 0;
		}
		out[k++] = b;
		zeros = b == 0 ? zeros + 1 : 0;
	}
	return k;
}

unsigned h264_sps(uint8_t *out, const struct h264_hdr_cfg *c)
{
	struct bw w = { { 0 }, 0 };
	unsigned mbw = (c->width + 15u) / 16u, mbh = (c->height + 15u) / 16u;
	unsigned crop_r = (mbw * 16u - c->width) / 2u, crop_b = (mbh * 16u - c->height) / 2u;
	u(&w, 8, 66);               /* profile_idc: Baseline */
	u(&w, 1, 1);                /* constraint_set0_flag */
	u(&w, 1, 1);                /* constraint_set1_flag: Constrained Baseline */
	u(&w, 2, 0);                /* constraint_set2/3 */
	u(&w, 4, 0);                /* reserved_zero_4bits */
	u(&w, 8, c->level_idc);
	ue(&w, 0);                  /* seq_parameter_set_id */
	ue(&w, 0);                  /* log2_max_frame_num_minus4 */
	ue(&w, 2);                  /* pic_order_cnt_type */
	ue(&w, c->num_ref_frames);
	u(&w, 1, 0);                /* gaps_in_frame_num_value_allowed_flag */
	ue(&w, mbw - 1);
	ue(&w, mbh - 1);
	u(&w, 1, 1);                /* frame_mbs_only_flag */
	u(&w, 1, 1);                /* direct_8x8_inference_flag */
	if (crop_r || crop_b) {
		u(&w, 1, 1);            /* frame_cropping_flag */
		ue(&w, 0);
		ue(&w, crop_r);
		ue(&w, 0);
		ue(&w, crop_b);
	} else {
		u(&w, 1, 0);
	}
	u(&w, 1, 1);                /* vui_parameters_present_flag */
	u(&w, 1, 0);                /* aspect_ratio_info_present_flag */
	u(&w, 1, 0);                /* overscan_info_present_flag */
	u(&w, 1, 1);                /* video_signal_type_present_flag */
	u(&w, 3, 5);                /* video_format: unspecified */
	u(&w, 1, c->full_range ? 1 : 0);
	u(&w, 1, c->bt709 ? 1 : 0); /* colour_description_present_flag */
	if (c->bt709) {
		u(&w, 8, 1);            /* colour_primaries: BT.709 */
		u(&w, 8, 1);            /* transfer_characteristics: BT.709 */
		u(&w, 8, 1);            /* matrix_coefficients: BT.709 */
	}
	u(&w, 1, c->chroma_loc ? 1 : 0);   /* chroma_loc_info_present_flag */
	if (c->chroma_loc) {
		ue(&w, c->chroma_loc_type); /* chroma_sample_loc_type_top_field */
		ue(&w, c->chroma_loc_type); /* chroma_sample_loc_type_bottom_field */
	}
	u(&w, 1, 0);                /* timing_info_present_flag */
	u(&w, 1, 0);                /* nal_hrd_parameters_present_flag */
	u(&w, 1, 0);                /* vcl_hrd_parameters_present_flag */
	u(&w, 1, 0);                /* pic_struct_present_flag */
	u(&w, 1, 0);                /* bitstream_restriction_flag */
	trailing(&w);
	return nal(out, 3, 7, &w);
}

unsigned h264_pps(uint8_t *out, const struct h264_hdr_cfg *c)
{
	struct bw w = { { 0 }, 0 };
	ue(&w, 0);                  /* pic_parameter_set_id */
	ue(&w, 0);                  /* seq_parameter_set_id */
	u(&w, 1, 0);                /* entropy_coding_mode_flag: CAVLC */
	u(&w, 1, 0);                /* bottom_field_pic_order_in_frame_present_flag */
	ue(&w, 0);                  /* num_slice_groups_minus1 */
	ue(&w, 0);                  /* num_ref_idx_l0_default_active_minus1 */
	ue(&w, 0);                  /* num_ref_idx_l1_default_active_minus1 */
	u(&w, 1, 0);                /* weighted_pred_flag */
	u(&w, 2, 0);                /* weighted_bipred_idc */
	se(&w, 0);                  /* pic_init_qp_minus26 */
	se(&w, 0);                  /* pic_init_qs_minus26 */
	se(&w, 0);                  /* chroma_qp_index_offset */
	u(&w, 1, c->deblocking_off ? 1 : 0);   /* deblocking_filter_control_present_flag */
	u(&w, 1, 0);                /* constrained_intra_pred_flag */
	u(&w, 1, 0);                /* redundant_pic_cnt_present_flag */
	trailing(&w);
	return nal(out, 3, 8, &w);
}

unsigned h264_sps_pps(uint8_t *out, const struct h264_hdr_cfg *c)
{
	unsigned n = h264_sps(out, c);
	return n + h264_pps(out + n, c);
}

unsigned h264_aud(uint8_t *out, int idr)
{
	struct bw w = { { 0 }, 0 };
	u(&w, 3, idr ? 0 : 1);      /* primary_pic_type */
	trailing(&w);
	return nal(out, 0, 9, &w);
}
