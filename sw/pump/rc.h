/* Frame-level rate control for mode A (PLAN.md §3 "Rate control", Phase 7). Pure integer
 * C (no floating point on the PS), host-simulated on recorded bit counts of the encoder core
 * (test/pumphost.c rcsim, docs/phases/07-results.md).
 *
 * Model: log2(P bits) = a - s * qp, an IDR = the P prediction at the same QP times the
 * IDR/P ratio (log2: d, kept within 1x..64x), all in Q8 fixed point. One slope for both
 * types, and the IDR anchored to the P frames' working point: a slope that is off then only
 * errs over the few QPs between the frames, not over the QP 0 intercept (with two slopes,
 * the IDR was predicted from the P model's QP 0 intercept, so a P slope off by s at QP 23
 * misjudged IDRs by 23 * s: x150 on the first board recording). After each P frame `a`
 * moves 3/4 of the way to the observation and, when the QP moved by >= 2 since the last P,
 * `s` 1/4 of the way to the observed slope, which is clamped to [1/8, 7/16] log2 per QP
 * (x1.41 to x3.6 per 6 QP) first: content that changes with the QP step (a still picture,
 * then motion) moves s a quarter of the range, not to a limit. An IDR's surprise moves the
 * P model 3/4, d 1/4 (a scene cut on an IDR reads as content); the first P frame after it
 * then sets d to the smaller of the IDR vs the P model before it (right unless the IDR was
 * a cut) and vs that P frame (right at a cut; too large when the P after an IDR of a still
 * picture is nearly free). Erring small is the safe side: an IDR predicted too large gets a
 * raised QP (visible pumping), one predicted too small costs the following P frames a little.
 *
 * Virtual buffer: the video elementary stream into a channel of `bitrate` b/s,
 * fill = max(0, fill - bitrate * frame period) + frame bits. The clamp at 0 is the part of
 * the budget nobody used (TS null packets). The buffer size (buf_bits) comes from the PCR
 * delay minus the capture + encode latency (tsnet.c), so a frame that leaves the buffer in
 * time also reaches the decoder before its PTS.
 *
 * QP for the next frame: the QP that makes the frames remaining in the IDR period (at most
 * 30) spend their budget and bring the projected fill to the target (CBR: 1/2 of the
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
 *     at 20 Mb/s with the 400 ms buffer it holds easy content at QP >= ~23 (computed for
 *     delay_ms=900, an 800 ms buffer: QP >= ~11). It applies to IDRs as to P frames (a cut is as likely
 *     on an IDR, and an exemption would put IDRs below their P frames: pumping the other
 *     way). It depends on the fill only, so it moves slowly, except right after a cut: an
 *     IDR of hard content coded at the easy content's QP fills much of the buffer, and the
 *     next 1-2 frames jump (by up to 17 QP in the 20-50 Mb/s trace simulations);
 *   - raised, within the step limit, until the predicted size of this frame is <= the frame
 *     cap (icap_q2 / 4 times the per-frame budget: an IDR <= ~4x a mean P frame at CBR). The
 *     cap shapes the rate; a frame over it is still in time, so it does not override the
 *     step limit (it used to, and with a mispredicted IDR it sent IDRs to QP 51);
 *   - raised until the predicted size is <= the room left in the buffer (up to 51).
 *   The guard and the room are the timing guarantees and override the step limit.
 *   The CBR fill target is 1/2 of the buffer (was 1/4): the PCR delay is paid anyway, and
 *   the fuller buffer absorbs hard stretches: in the trace simulations (rc_matrix.sh) the
 *   same mean QP, the highest QPs lower (mixed scenario 100 Mb/s 30 fps: max 32 -> 25),
 *   fewer frames at QP >= 45, at the cost of less room, so the guard binds more often.
 * Frames in flight (QP already chosen, bits not yet reported: the encoder latches the next
 * QP when it starts a frame, so the decision for frame n+2 is made while frame n+1 encodes)
 * enter the projection with their predicted sizes. venc_poll decides once per poll and
 * keeps exactly the frame being encoded in flight (rc_keep_inflight / rc_flush_inflight):
 * a superseded decision left in counted the frame just reported twice, and the step limit
 * is taken from the frame the next one follows (rc_prev_qp).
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
	int32_t a;                  /* Q8: log2(bits) at QP 0 (P); IDR: log2 IDR/P ratio */
	int32_t s;                  /* Q8: log2 bits per QP (P only: IDRs use the P slope) */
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
	uint8_t idr_pending;        /* an IDR was reported, its first P frame not yet */
	int32_t idr_pre;            /* that IDR's log2 IDR/P ratio vs the P model before it */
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
/* Forget frames in flight (stream restart, aborted frame, encoder idle) */
void rc_flush_inflight(struct rc *r);
/* Keep the oldest n frames in flight (the rest were decisions superseded before their frame
 * started) */
void rc_keep_inflight(struct rc *r, unsigned n);
/* The QP of the frame the next one follows (the reference of the step limit; default: the
 * last QP decided) */
void rc_prev_qp(struct rc *r, unsigned qp);
/* per-frame budget at the current frame period */
uint32_t rc_budget(const struct rc *r);
/* predicted bits of a frame (model) */
uint64_t rc_predict(const struct rc *r, int idr, unsigned qp);

/* Q8 fixed-point log2 / exp2 (pure helpers, host-tested) */
int32_t rc_log2_q8(uint64_t x);         /* x >= 1 */
uint64_t rc_exp2_q8(int32_t l);         /* 2^(l/256), l < 40 * 256 */

#endif
