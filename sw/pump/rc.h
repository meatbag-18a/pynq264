/* Frame-level rate control for mode A (PLAN.md §3 "Rate control", Phase 7). Pure integer
 * C (no floating point on the PS), host-simulated on recorded bit counts of the encoder core
 * (test/pumphost.c rcsim, docs/phases/07-results.md).
 *
 * Model: per frame type (IDR, P) log2(bits) = a - s * qp, kept in Q8 fixed point. After each
 * frame the encoder's actual bit count (st_bits) refits `a` (P: 3/4 of the way to the
 * observation; IDR: 3/4 of its error moves the P model, 1/4 the IDR/P offset, which is kept
 * within 1x..64x, so a scene cut on an IDR reads as content and content changes seen in P
 * frames carry to the next IDR) and, when the QP moved by >= 2 since the last frame of that type, the slope
 * `s` (1/4 of the way, clamped to [1/8, 7/16] log2 per QP: x1.41 to x3.6 per 6 QP).
 *
 * Virtual buffer: the video elementary stream into a channel of `bitrate` b/s,
 * fill = max(0, fill - bitrate * frame period) + frame bits. The clamp at 0 is the part of
 * the budget nobody used (TS null packets). The buffer size (buf_bits) comes from the PCR
 * delay minus the capture + encode latency (tsnet.c), so a frame that leaves the buffer in
 * time also reaches the decoder before its PTS.
 *
 * QP for the next frame: the QP that makes the frames remaining in the IDR period (at most
 * 30) spend their budget and bring the projected fill to the target (CBR: 1/4 of the
 * buffer, VBR: 3/4), one QP for the whole remaining period (so I and P frames get the same
 * QP), then:
 *   - limited to qp_min .. qp_max (qp_min is the quality floor: at the floor the unused budget
 *     becomes padding);
 *   - limited to +-RC_QP_STEP from the previous frame's QP (no pumping);
 *   - scene-cut guard: at least the QP at which one frame of worst-case content (a prior,
 *     RC_WORST_BPMB bits per macroblock at QP 0, halving every 12 QP: about the noisiest
 *     1080p content of the Phase 6b corpus) fits in the room left in the buffer after the
 *     frames in flight. The model cannot see a cut from easy to hard content coming; this
 *     keeps the frames coded at the easy content's QP in time. At 240 Mb/s it never binds;
 *     at 20 Mb/s with the 400 ms buffer it holds easy content at QP >= ~23 (a larger
 *     delay_ms relaxes it);
 *   - raised until the predicted size of this frame is <= the frame cap (icap_q2 / 4 times
 *     the per-frame budget: an IDR <= ~4x a mean P frame at CBR, bounding the per-frame
 *     encode cycles) and <= the room left in the buffer. These two override the step limit.
 * Frames in flight (QP already chosen, bits not yet reported: the encoder latches the next
 * QP when it starts a frame, so the decision for frame n+2 is made while frame n+1 encodes)
 * enter the projection with their predicted sizes.
 *
 * CBR vs capped VBR: the same controller with a different fill target; in VBR the TS
 * multiplexer also leaves the null packets out of the datagrams (mux.c), so the wire rate
 * follows the content, capped at the TS rate. In both, `bitrate` is the video elementary
 * stream rate (the H.264 Level 5.1 MaxBR quantity) and the TS rate is derived from it. */
#ifndef PUMP_RC_H
#define PUMP_RC_H
#include <stdint.h>

#define RC_CBR          0
#define RC_VBR          1
#define RC_QP_STEP      4       /* max QP change from one frame to the next (normal case) */
#define RC_HORIZON      30u     /* frames looked ahead (an IDR period, at most this) */
#define RC_INFLIGHT     4u
#define RC_S_MIN        32      /* slope limits, Q8 log2 per QP */
#define RC_S_MAX        112
#define RC_D_MAX        (6 * 256)   /* IDR/P size ratio at one QP: at most 64 (log2, Q8) */
#define RC_WORST_BPMB   3600u   /* scene-cut guard prior: bits/MB at QP 0, /2 per 12 QP */

struct rc_cfg {
	uint32_t bitrate;           /* video ES b/s: CBR target, VBR cap */
	uint8_t mode;               /* RC_CBR / RC_VBR */
	uint8_t qp_min, qp_max;     /* 0..51 */
	uint16_t idr_interval;      /* frames per IDR period, 1 = all intra */
	uint32_t buf_bits;          /* virtual buffer size */
	uint16_t icap_q2;           /* frame cap in quarters of the per-frame budget (16 = 4x) */
	uint32_t mbs;               /* macroblocks per frame (initial model) */
};

struct rc_model {
	int32_t a;                  /* Q8: log2(bits) at QP 0 (P); IDR: offset to the P model */
	int32_t s;                  /* Q8: log2 bits per QP */
	int32_t last_l;             /* Q8 log2(bits) of the last frame of this type */
	uint8_t last_qp;
	uint8_t seen;
};

struct rc_stats {
	uint64_t frames, bits, pad_bits;
	uint32_t max_fill;          /* largest fill (bits, after adding a frame) */
	uint32_t capped;            /* frames whose QP was raised by the frame cap or the room */
	uint32_t guarded;           /* frames whose QP was raised by the scene-cut guard */
	uint32_t at_floor;          /* frames coded at qp_min */
	uint32_t overflow;          /* frames that took the fill above buf_bits */
	uint32_t max_frame_bits;
};

struct rc {
	struct rc_cfg c;
	int64_t fill;
	struct rc_model m[2];       /* [0] P, [1] IDR */
	uint8_t last_qp;
	uint8_t n_inflight;
	uint32_t inflight[RC_INFLIGHT];   /* predicted bits of frames in flight, oldest first */
	uint32_t period90;          /* last frame period seen (90 kHz) */
	struct rc_stats st;
};

void rc_init(struct rc *r, const struct rc_cfg *c);
/* QP for the next frame to start: idr, its position in the IDR period (0 = the IDR). The
 * prediction is kept as in flight until rc_update reports the frame. */
unsigned rc_next_qp(struct rc *r, int idr, unsigned pos);
/* A frame finished: its type, QP, size and the time since the previous frame's PTS
 * (90 kHz; 0 = use the last). Drops the oldest in-flight prediction. */
void rc_update(struct rc *r, int idr, unsigned qp, uint32_t bits, uint32_t period90);
/* A frame started with a QP the controller did not choose for it (the encoder latched the
 * previous value): count it as in flight */
void rc_add_inflight(struct rc *r, int idr, unsigned qp);
/* Forget frames in flight (stream restart, aborted frame) */
void rc_flush_inflight(struct rc *r);
/* per-frame budget at the current frame period */
uint32_t rc_budget(const struct rc *r);
/* predicted bits of a frame (model) */
uint64_t rc_predict(const struct rc *r, int idr, unsigned qp);

/* Q8 fixed-point log2 / exp2 (pure helpers, host-tested) */
int32_t rc_log2_q8(uint64_t x);         /* x >= 1 */
uint64_t rc_exp2_q8(int32_t l);         /* 2^(l/256), l < 40 * 256 */

#endif
