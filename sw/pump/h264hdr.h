/* H.264 parameter sets and access unit delimiter written by the PS (PLAN.md §3, Phase 7):
 * the encoder core emits only the slice NAL (docs/h264-core.md §4.3), pump puts an AUD in
 * front of every access unit and SPS + PPS in front of every IDR.
 *
 * Byte-identical to sim/hardh264/h264hdr.py (sps(), pps(), aud(); the make pump-test vectors
 * come from it): Baseline (profile_idc 66, constraint_set0/1 = 1: Constrained Baseline),
 * level_idc 51, SPS/PPS id 0, log2_max_frame_num 4, POC type 2, num_ref_frames, frame
 * cropping to the displayed size (right/bottom), VUI with video_signal_type (video_format 5,
 * video_full_range_flag) and optionally the BT.709 colour description (primaries, transfer,
 * matrix = 1) and the chroma sample location (chroma_loc_info: both fields the same type),
 * no timing/HRD/bitstream restriction; PPS CAVLC, pic_init_qp 26,
 * deblocking_filter_control_present_flag (1 = the slices disable the loop filter).
 * Annex B: every NAL starts with 00 00 00 01; emulation prevention applied. Pure. */
#ifndef PUMP_H264HDR_H
#define PUMP_H264HDR_H
#include <stdint.h>

#define H264_HDR_MAX    64u     /* SPS + PPS for any size this core can code */
#define H264_AUD_LEN    6u

struct h264_hdr_cfg {
	uint16_t width, height;     /* displayed size; coded = rounded up to 16 */
	uint8_t level_idc;          /* 51 */
	uint8_t full_range;         /* VUI video_full_range_flag */
	uint8_t bt709;              /* VUI colour description BT.709 */
	uint8_t num_ref_frames;     /* 1 */
	uint8_t deblocking_off;     /* PPS deblocking_filter_control_present_flag */
	uint8_t chroma_loc;         /* VUI chroma_loc_info_present_flag (0: not signalled) */
	uint8_t chroma_loc_type;    /* chroma_sample_loc_type_top/bottom_field (0..5); the video
	                             * half's 2 x 2 mean is 1 (centre of the 2 x 2 block) */
};

/* SPS NAL into out (>= 40 bytes); returns its length */
unsigned h264_sps(uint8_t *out, const struct h264_hdr_cfg *c);
/* PPS NAL into out (>= 16 bytes); returns its length */
unsigned h264_pps(uint8_t *out, const struct h264_hdr_cfg *c);
/* SPS then PPS into out (H264_HDR_MAX bytes); returns the total length */
unsigned h264_sps_pps(uint8_t *out, const struct h264_hdr_cfg *c);
/* AUD NAL (6 bytes): primary_pic_type 0 for an IDR, 1 (I/P) otherwise */
unsigned h264_aud(uint8_t *out, int idr);

#endif
