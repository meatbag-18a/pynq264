#include "rc.h"
#include "util.h"

/* round(256 * log2(1 + i/16)) and round(65536 * 2^(i/16)), i = 0..16 */
static const uint16_t log_tab[17] = { 0, 22, 44, 63, 82, 100, 118, 134, 150, 165, 179, 193, 207,
                                      220, 232, 244, 256 };
static const uint32_t exp_tab[17] = { 65536, 68438, 71468, 74632, 77936, 81386, 84990, 88752,
                                      92682, 96785, 101070, 105545, 110218, 115098, 120194,
                                      125515, 131072 };

int32_t rc_log2_q8(uint64_t x)
{
	if (x == 0)
		x = 1;
	int n = 63;
	while (!(x >> n))
		n--;
	/* mantissa in [1, 2) as 16 fractional bits */
	uint32_t m = n >= 16 ? (uint32_t)(x >> (n - 16)) : (uint32_t)(x << (16 - n));
	m &= 0xFFFF;
	uint32_t i = m >> 12, f = m & 0xFFF;
	int32_t frac = (int32_t)(log_tab[i] + (((uint32_t)(log_tab[i + 1] - log_tab[i]) * f + 2048) >> 12));
	return n * 256 + frac;
}

uint64_t rc_exp2_q8(int32_t l)
{
	if (l < 0)
		return 1;
	uint32_t n = (uint32_t)l >> 8, f = (uint32_t)l & 255;
	if (n > 40)
		n = 40;
	uint32_t i = f >> 4, g = f & 15;
	uint64_t m = exp_tab[i] + (((uint64_t)(exp_tab[i + 1] - exp_tab[i]) * g + 8) >> 4);
	return (m << n) >> 16;
}

void rc_init(struct rc *r, const struct rc_cfg *c)
{
	mem_set(r, 0, sizeof *r);
	r->c = *c;
	if (r->c.idr_interval == 0)
		r->c.idr_interval = 1;
	if (r->c.qp_max > 51)
		r->c.qp_max = 51;
	if (r->c.qp_min > r->c.qp_max)
		r->c.qp_min = r->c.qp_max;
	if (r->c.buf_bits == 0)
		r->c.buf_bits = 1;
	r->period90 = 3000;
	/* starting guess: P frames 0.5 bit/pixel at QP 26, IDR 2.5x, x2.5 per 6 QP */
	r->m[0].s = 56;
	r->m[0].a = rc_log2_q8((uint64_t)(c->mbs ? c->mbs : 8160) * 128u) + 56 * 26;
	r->m[1].a = 338;            /* log2(2.5) */
	r->last_qp = 0xFF;
}

uint32_t rc_budget(const struct rc *r)
{
	uint64_t b = (uint64_t)r->c.bitrate * r->period90 / 90000u;
	return b > 0xFFFFFFFFu ? 0xFFFFFFFFu : b ? (uint32_t)b : 1u;
}

uint64_t rc_predict(const struct rc *r, int idr, unsigned qp)
{
	/* an IDR is the P prediction at the same QP times the IDR/P ratio: one slope for both,
	 * so a wrong slope only errs over the distance from the QPs the model was fitted at */
	int32_t l = r->m[0].a - r->m[0].s * (int32_t)qp + (idr ? r->m[1].a : 0);
	return rc_exp2_q8(l);
}

void rc_flush_inflight(struct rc *r)
{
	r->n_inflight = 0;
}

void rc_prev_qp(struct rc *r, unsigned qp)
{
	r->last_qp = (uint8_t)(qp > 51 ? 51 : qp);
}

void rc_keep_inflight(struct rc *r, unsigned n)
{
	if (r->n_inflight > n)
		r->n_inflight = (uint8_t)n;
}

static void push_inflight(struct rc *r, uint64_t p)
{
	if (r->n_inflight == RC_INFLIGHT) {
		for (unsigned i = 1; i < RC_INFLIGHT; i++)
			r->inflight[i - 1] = r->inflight[i];
		r->n_inflight--;
	}
	r->inflight[r->n_inflight++] = p > 0xFFFFFFFFu ? 0xFFFFFFFFu : (uint32_t)p;
}

void rc_add_inflight(struct rc *r, int idr, unsigned qp)
{
	push_inflight(r, rc_predict(r, idr, qp));
}

unsigned rc_next_qp(struct rc *r, int idr, unsigned pos)
{
	const struct rc_cfg *c = &r->c;
	int64_t B = rc_budget(r);
	int64_t buf = c->buf_bits;
	/* fill projected over the frames in flight */
	int64_t fp = r->fill;
	for (unsigned i = 0; i < r->n_inflight; i++) {
		fp -= B;
		if (fp < 0)
			fp = 0;
		fp += r->inflight[i];
	}
	unsigned k = c->idr_interval > pos ? c->idr_interval - pos : 1u;
	if (k > RC_HORIZON)
		k = RC_HORIZON;
	int64_t target = c->mode == RC_VBR ? buf * 3 / 4 : buf / 2;
	int64_t T = (int64_t)k * B + target - fp;
	if (T < (int64_t)k * B / 8)
		T = (int64_t)k * B / 8;
	unsigned q = c->qp_min;
	while (q < c->qp_max) {
		uint64_t tot = rc_predict(r, idr, q) + (uint64_t)(k - 1) * rc_predict(r, 0, q);
		if ((int64_t)tot <= T)
			break;
		q++;
	}
	if (r->last_qp <= 51) {
		unsigned lo = r->last_qp > RC_QP_STEP ? r->last_qp - RC_QP_STEP : 0;
		unsigned hi = r->last_qp + RC_QP_STEP;
		if (q < lo)
			q = lo < c->qp_min ? c->qp_min : lo;
		if (q > hi)
			q = hi > c->qp_max ? c->qp_max : hi;
	}
	/* the frame cap (within the step limit and qp_max: it shapes the rate, a frame over it
	 * is still in time) and the buffer room (up to 51: the stream must stay in time whatever
	 * the QP limits say) */
	int64_t after = fp > B ? fp - B : 0;
	int64_t room = buf - after;
	/* scene-cut guard: a worst-case frame fits in the room left after the frames in flight */
	int guarded = 0;
	int32_t lw = rc_log2_q8((uint64_t)(c->mbs ? c->mbs : 8160) * RC_WORST_BPMB);
	while (q < c->qp_max && room > 0 && (int64_t)rc_exp2_q8(lw - (int32_t)q * 64 / 3) > room) {
		q++;
		guarded = 1;
	}
	if (room < B / 4)
		room = B / 4;
	int64_t cap = (int64_t)c->icap_q2 * B / 4;
	unsigned cap_hi = r->last_qp <= 51 ? (unsigned)r->last_qp + RC_QP_STEP : 51u;
	if (cap_hi > c->qp_max)
		cap_hi = c->qp_max;
	int raised = 0;
	while (q < cap_hi && cap > 0 && (int64_t)rc_predict(r, idr, q) > cap) {
		q++;
		raised = 1;
	}
	while (q < 51 && (int64_t)rc_predict(r, idr, q) > room) {
		q++;
		raised = 1;
	}
	if (raised)
		r->st.capped++;
	if (guarded)
		r->st.guarded++;
	push_inflight(r, rc_predict(r, idr, q));
	r->last_qp = (uint8_t)q;
	return q;
}

static void refit(struct rc_model *m, unsigned qp, int32_t l)
{
	if (m->seen) {
		int d = (int)qp - (int)m->last_qp;
		if (d >= 2 || d <= -2) {
			/* clamp the observation first: a content change that coincides with a QP step
			 * (a still picture after the IDR, then motion) moves s by at most 1/4 of the
			 * range instead of to a limit in one frame */
			int32_t s_obs = (m->last_l - l) / d;
			s_obs = s_obs < RC_S_MIN ? RC_S_MIN : s_obs > RC_S_MAX ? RC_S_MAX : s_obs;
			int32_t s = (3 * m->s + s_obs) / 4;
			m->s = s < RC_S_MIN ? RC_S_MIN : s > RC_S_MAX ? RC_S_MAX : s;
		}
	}
	m->last_l = l;
	m->last_qp = (uint8_t)qp;
}

void rc_update(struct rc *r, int idr, unsigned qp, uint32_t bits, uint32_t period90)
{
	if (period90)
		r->period90 = period90;
	if (r->n_inflight) {
		for (unsigned i = 1; i < r->n_inflight; i++)
			r->inflight[i - 1] = r->inflight[i];
		r->n_inflight--;
	}
	int64_t B = rc_budget(r);
	r->fill -= B;
	if (r->fill < 0) {
		r->st.pad_bits += (uint64_t)-r->fill;
		r->fill = 0;
	}
	r->fill += bits;
	r->st.frames++;
	r->st.bits += bits;
	if (r->fill > r->st.max_fill)
		r->st.max_fill = r->fill > 0xFFFFFFFF ? 0xFFFFFFFFu : (uint32_t)r->fill;
	if (r->fill > (int64_t)r->c.buf_bits)
		r->st.overflow++;
	if (bits > r->st.max_frame_bits)
		r->st.max_frame_bits = bits;
	if (qp <= r->c.qp_min)
		r->st.at_floor++;

	int32_t l = rc_log2_q8(bits < 64 ? 64 : bits);
	if (!idr) {
		struct rc_model *m = &r->m[0];
		refit(m, qp, l);
		int32_t a_obs = l + m->s * (int32_t)qp;
		m->a = m->seen ? m->a + (a_obs - m->a) * 3 / 4 : a_obs;
		m->seen = 1;
		/* the first P frame after an IDR: the IDR/P ratio is the smaller of the IDR vs the
		 * P model before it (right unless the IDR was a scene cut) and vs this P frame
		 * (right at a cut, too large when the P after an IDR of a still picture is nearly
		 * free). The smaller one: an IDR predicted too large is raised (pumping), one
		 * predicted too small only costs the P frames after it a little. */
		if (r->idr_pending) {
			struct rc_model *mi = &r->m[1];
			int32_t obs = mi->last_l + m->s * (int32_t)mi->last_qp - m->a;
			mi->a = obs < r->idr_pre ? obs : r->idr_pre;
			mi->a = mi->a < 0 ? 0 : mi->a > RC_D_MAX ? RC_D_MAX : mi->a;
		}
		r->idr_pending = 0;
	} else {
		/* Until the next P frame tells content from IDR/P ratio, the IDR's surprise is
		 * read as mostly content (scene cuts land on IDRs too): 3/4 of the error moves
		 * the P model, 1/4 the IDR/P offset (which stays within 1x..64x) */
		struct rc_model *m = &r->m[1];
		int32_t err = l + r->m[0].s * (int32_t)qp - r->m[0].a - m->a;
		r->idr_pre = l + r->m[0].s * (int32_t)qp - r->m[0].a;
		if (m->seen) {
			r->m[0].a += err * 3 / 4;
			m->a += err / 4;
		} else {
			m->a += err;
		}
		m->a = m->a < 0 ? 0 : m->a > RC_D_MAX ? RC_D_MAX : m->a;
		m->seen = 1;
		m->last_l = l;
		m->last_qp = (uint8_t)qp;
		r->idr_pending = 1;
	}
}
