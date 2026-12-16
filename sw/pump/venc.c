#include "venc.h"
#include "fmt.h"
#include "util.h"

uint32_t venc_delay_auto(int mode_a)
{
	return mode_a ? VENC_DELAY_AUTO_A : VENC_DELAY_AUTO;
}

void venc_plan(const struct venc_cfg *c, struct venc_plan *p)
{
	uint64_t r = c->bitrate;
	/* 188/184 TS headers, 1 % headroom (the multiplexer drains the encoder's backlog faster
	 * than the rate control's virtual buffer assumes), ~300 bytes per frame (PES header,
	 * AUD, SPS/PPS, last-packet stuffing) at up to 30 frames/s, audio + PSI + PCR */
	uint64_t ts = r + r / 46u + r / 100u + 30u * 300u * 8u + VENC_AUDIO_TS_BPS;
	p->ts_rate = ts > 0xFFFFFFFFu ? 0xFFFFFFFFu : (uint32_t)ts;
	uint32_t ms = c->delay_ms > VENC_LATENCY_MS + 34u ? c->delay_ms - VENC_LATENCY_MS : 34u;
	p->buf_ms = ms;
	uint64_t b = r * ms / 1000u;
	p->buf_bits = b > 0xFFFFFFFFu ? 0xFFFFFFFFu : (uint32_t)b;
}

void venc_start(struct venc *v, const struct venc_hal *hal, const struct venc_cfg *cfg)
{
	struct venc_plan plan;
	mem_set(v, 0, sizeof *v);
	v->hal = *hal;
	v->cfg = *cfg;
	if (v->cfg.idr_interval == 0)
		v->cfg.idr_interval = 1;
	v->hdr.width = cfg->width;
	v->hdr.height = cfg->height;
	v->hdr.level_idc = 51;
	v->hdr.full_range = cfg->full_range;
	v->hdr.bt709 = 1;
	v->hdr.num_ref_frames = 1;
	v->hdr.deblocking_off = 1;
	/* the video half (rtl/fe) makes 4:2:0 by a 2 x 2 mean: chroma at the block's centre,
	 * chroma_sample_loc_type 1 (docs/phases/data/chroma-siting.md); it is the only source */
	v->hdr.chroma_loc = 1;
	v->hdr.chroma_loc_type = 1;
	v->hdr_len = h264_sps_pps(v->hdr_bytes, &v->hdr);
	venc_plan(&v->cfg, &plan);
	struct rc_cfg rc = { cfg->bitrate, cfg->rc_mode, cfg->qp_min, cfg->qp_max,
	                     v->cfg.idr_interval, plan.buf_bits, 16,
	                     ((cfg->width + 15u) / 16u) * ((cfg->height + 15u) / 16u) };
	rc_init(&v->rc, &rc);
	v->c.qp_min_seen = 0xFF;
	/* the encoder starts with an IDR at the QP written before it is enabled */
	unsigned qp = rc_next_qp(&v->rc, 1, 0);
	v->hal.set_next(v->hal.ctx, qp, 1);
	v->c.qp_last = qp;
}

static unsigned qn(const struct venc *v)
{
	return (v->qt - v->qh) & 0xFFFFu;
}

void venc_poll(struct venc *v)
{
	struct venc_frame f;
	unsigned np = 0;
	int got = 0, prev_ok = 0;
	uint8_t prev_qp = 0;
	while (qn(v) < VENC_Q && v->hal.get(v->hal.ctx, &f)) {
		v->hal.pop(v->hal.ctx);
		v->c.dropped_in += f.dropped;
		got = 1;
		prev_ok = !f.err;
		prev_qp = f.qp;
		if (f.err) {
			/* the PL makes the next frame an IDR; the bytes are released in order later */
			v->c.err_frames++;
			rc_flush_inflight(&v->rc);
			np = 0;
		} else {
			uint32_t period = 0;
			if (v->have_pts) {
				uint64_t d = (f.pts - v->last_pts) & PTS_MASK;
				period = d && d < 90000u ? (uint32_t)d : 0;   /* else: keep the last one */
			}
			v->have_pts = 1;
			v->last_pts = f.pts;
			rc_update(&v->rc, f.idr, f.qp, f.bits ? f.bits : f.len * 8u, period);
			v->pos = f.idr ? 0 : v->pos + 1;
			v->c.frames++;
			v->c.idrs += f.idr;
			v->c.bytes += f.len;
			v->c.qp_sum += f.qp;
			if (f.qp < v->c.qp_min_seen)
				v->c.qp_min_seen = f.qp;
			if (f.qp > v->c.qp_max_seen)
				v->c.qp_max_seen = f.qp;
			if (f.cycles > v->c.max_cycles)
				v->c.max_cycles = f.cycles;
			np = v->pos + 1;
		}
		v->q[v->qt % VENC_Q] = f;
		v->qt++;
	}
	/* One decision per poll, after all the frames reported: the next frame to latch a QP is
	 * the one after the frame being encoded, if any. In flight are then exactly the frame
	 * being encoded (it latched the QP decided at the previous poll) or none, and that QP or
	 * the last reported frame's is the step limit's reference. (Deciding per reported frame,
	 * a decision superseded before its frame started stayed in the projection, counting the
	 * frame just reported, an IDR say, twice, and was the step reference for a frame that
	 * followed another QP.) */
	if (got) {
		unsigned N = v->cfg.idr_interval;
		if (v->hal.busy(v->hal.ctx)) {
			if (v->rc.n_inflight == 0)
				rc_add_inflight(&v->rc, np % N == 0, v->c.qp_last);
			else
				rc_keep_inflight(&v->rc, 1);
			np++;
		} else {
			rc_flush_inflight(&v->rc);
			if (prev_ok)
				rc_prev_qp(&v->rc, prev_qp);
		}
		unsigned qp = rc_next_qp(&v->rc, np % N == 0, np % N);
		v->hal.set_next(v->hal.ctx, qp, 0);
		v->c.qp_last = qp;
	}
	if (qn(v) == VENC_Q)
		v->c.q_full++;
}

static uint32_t ring_bytes(uint32_t len)
{
	return (len + 7u) & ~7u;
}

int venc_get(void *ctx, struct vid_au *a)
{
	struct venc *v = ctx;
	while (qn(v)) {
		const struct venc_frame *f = &v->q[v->qh % VENC_Q];
		uint32_t size = v->hal.ring_size;
		if (f->err || f->len == 0 || f->len > size / 2u || (f->off & 7u) || f->off >= size) {
			if (!f->err)
				v->c.ring_bad++;
			v->hal.release(v->hal.ctx, ring_bytes(f->len));
			v->qh++;
			continue;
		}
		a->pts = f->pts;
		a->idr = f->idr;
		a->hdr = f->idr ? v->hdr_bytes : 0;
		a->hdr_len = f->idr ? v->hdr_len : 0;
		a->p[0] = v->hal.data(v->hal.ctx, f->off);
		if (f->off + f->len <= size) {
			a->n[0] = f->len;
			a->p[1] = 0;
			a->n[1] = 0;
		} else {
			a->n[0] = size - f->off;
			a->p[1] = v->hal.data(v->hal.ctx, 0);
			a->n[1] = f->len - a->n[0];
		}
		v->held = 1;
		return 1;
	}
	return 0;
}

void venc_release(void *ctx)
{
	struct venc *v = ctx;
	if (!v->held || !qn(v))
		return;
	v->hal.release(v->hal.ctx, ring_bytes(v->q[v->qh % VENC_Q].len));
	v->qh++;
	v->held = 0;
}

unsigned venc_status(const struct venc *v, char *buf, unsigned cap)
{
	const struct venc_counters *c = &v->c;
	const struct rc_stats *s = &v->rc.st;
	uint64_t budget = (uint64_t)s->frames * rc_budget(&v->rc);
	int n = fmt_snprintf(buf, cap,
	    "v_frames=%u v_idrs=%u v_err=%u v_dropped_in=%u v_bytes=%llu qp=%u qp_avg=%u "
	    "qp_lo=%u qp_hi=%u rc_fill_kbit=%u rc_buf_kbit=%u rc_max_fill_kbit=%u rc_pad_pct=%u "
	    "rc_capped=%u rc_floor=%u rc_overflow=%u v_max_cycles=%u",
	    (unsigned)c->frames, (unsigned)c->idrs, (unsigned)c->err_frames,
	    (unsigned)c->dropped_in, (unsigned long long)c->bytes, (unsigned)c->qp_last,
	    c->frames ? (unsigned)(c->qp_sum / c->frames) : 0u,
	    c->frames ? (unsigned)c->qp_min_seen : 0u, (unsigned)c->qp_max_seen,
	    (unsigned)(v->rc.fill / 1000), (unsigned)(v->rc.c.buf_bits / 1000u),
	    (unsigned)(s->max_fill / 1000u),
	    budget ? (unsigned)(s->pad_bits * 100u / budget) : 0u, (unsigned)s->capped,
	    (unsigned)s->at_floor, (unsigned)s->overflow, (unsigned)c->max_cycles);
	return n < 0 ? 0 : (unsigned)n < cap ? (unsigned)n : cap - 1;
}
