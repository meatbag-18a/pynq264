/* Mode A video on the PS (Phase 7): reads the encoder's per-frame index (docs/encoder-
 * interface.md, DRAFT), runs the rate control (rc.c) and hands each access unit to the TS
 * mux (struct mux_vsrc) with the SPS/PPS (h264hdr.c) in front of every IDR. The ARM reads
 * only the index words and the compressed NAL bytes, never pixels.
 *
 * All hardware access goes through struct venc_hal, so the host test feeds it from a NAL
 * file or a bit-count trace (test/pumphost.c) and the board from the PL's registers
 * (venc_pl.c). Pure. */
#ifndef PUMP_VENC_H
#define PUMP_VENC_H
#include <stdint.h>
#include "h264hdr.h"
#include "mux.h"
#include "rc.h"

#define VENC_Q              128u    /* index entries taken from the PL, not yet muxed: the
                                     * frames in the PCR delay (2 s at 60 fps) and then some;
                                     * when full, frames are reported to the rate control
                                     * late and its QPs land on later frames */
#define VENC_LATENCY_MS     100u    /* capture (1 frame) + encode (<= 2 frames at 30 fps) */
#define VENC_DELAY_AUTO_A   500u    /* delay_ms=auto: PCR delay in mode A */
#define VENC_DELAY_AUTO     100u    /* delay_ms=auto: audio only */
#define VENC_AUDIO_TS_BPS   3400000u  /* TS rate kept for audio + PSI + PCR (48 kHz: 3.04) */

/* One index entry (docs/encoder-interface.md) */
struct venc_frame {
	uint32_t off;               /* ring byte offset of the slice NAL (8-byte aligned) */
	uint32_t len;               /* NAL bytes (start code included) */
	uint64_t pts;               /* 33-bit 90 kHz PTS of the frame (capture start) */
	uint8_t idr, qp, frame_num;
	uint8_t err;                /* aborted (watchdog) or bus error: the NAL is not usable */
	uint16_t idr_pic_id;
	uint16_t dropped;           /* input frames dropped before this one (saturating) */
	uint32_t bits;              /* core status: slice bits */
	uint32_t cycles, max_mb_cycles;
};

struct venc_hal {
	void *ctx;
	/* head index entry into *f, not removed (1), or 0 if none; the backend makes the NAL
	 * bytes visible to the CPU (cache invalidation) before returning it */
	int (*get)(void *ctx, struct venc_frame *f);
	void (*pop)(void *ctx);
	/* CPU address of a ring offset */
	const uint8_t *(*data)(void *ctx, uint32_t off);
	/* release ring bytes in order (the PL may reuse them) */
	void (*release)(void *ctx, uint32_t bytes);
	/* QP (and a forced IDR) for the next frame the encoder starts */
	void (*set_next)(void *ctx, unsigned qp, int force_idr);
	/* a frame is being encoded now (its QP is already latched) */
	int (*busy)(void *ctx);
	uint32_t ring_size;         /* bytes, power of two */
};

/* Mode A settings (from the control port, ctrl.h) */
struct venc_cfg {
	uint32_t bitrate;           /* video ES b/s, 1..240 Mb/s */
	uint8_t rc_mode;            /* RC_CBR / RC_VBR */
	uint8_t qp_min, qp_max;
	uint16_t idr_interval;
	uint8_t full_range;
	uint16_t width, height;     /* displayed size (from the encoder) */
	uint32_t delay_ms;          /* PCR delay (already resolved from auto) */
};

/* Numbers derived from the settings: the TS rate that carries `bitrate` of video plus
 * audio, PSI and the per-frame overheads with 1 % to spare, and the rate control's buffer
 * (PCR delay minus capture/encode latency, >= 1 frame at 30 fps). */
struct venc_plan {
	uint32_t ts_rate;
	uint32_t buf_bits;
	uint32_t buf_ms;
};
void venc_plan(const struct venc_cfg *c, struct venc_plan *p);
uint32_t venc_delay_auto(int mode_a);

struct venc_counters {
	uint32_t frames, idrs, err_frames, dropped_in, q_full, ring_bad;
	uint32_t qp_last, qp_min_seen, qp_max_seen;
	uint64_t qp_sum, bytes;
	uint32_t max_cycles;
};

struct venc {
	struct venc_hal hal;
	struct venc_cfg cfg;
	struct rc rc;
	struct h264_hdr_cfg hdr;
	uint8_t hdr_bytes[H264_HDR_MAX];
	uint32_t hdr_len;
	struct venc_frame q[VENC_Q];
	unsigned qh, qt;            /* AU queue: head (next for the mux), tail */
	int held;                   /* the head AU is with the mux */
	unsigned pos;               /* position in the IDR period of the last frame read */
	int have_pts;
	uint64_t last_pts;
	struct venc_counters c;
};

void venc_start(struct venc *v, const struct venc_hal *hal, const struct venc_cfg *cfg);
/* Main loop: read finished frames (rate control, next QP), queue them for the mux */
void venc_poll(struct venc *v);
/* struct mux_vsrc callbacks (ctx = struct venc *) */
int venc_get(void *ctx, struct vid_au *a);
void venc_release(void *ctx);
/* "key=value ..." for status */
unsigned venc_status(const struct venc *v, char *buf, unsigned cap);

#endif
