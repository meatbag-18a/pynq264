#include "rtx.h"
#include "util.h"

void rtx_hdr(uint8_t *p, uint32_t seq, uint32_t stream_id, unsigned flags)
{
	put32(p, RTX_MAGIC);
	p[4] = RTX_VERSION;
	p[5] = (uint8_t)flags;
	put16(p + 6, RTX_HDR);
	put32(p + 8, seq);
	put32(p + 12, stream_id);
}

void rtx_init(struct rtx *r, uint32_t nslots, uint32_t guard, uint32_t mbps)
{
	mem_set(r, 0, sizeof *r);
	r->nslots = nslots;
	r->guard = guard < nslots ? guard : nslots - 1;
	r->mbps = mbps ? mbps : 1;
	r->tokens = RTX_BURST_BYTES;
}

uint32_t rtx_push(struct rtx *r)
{
	uint32_t s = r->head_slot;
	r->head_slot = s + 1 == r->nslots ? 0 : s + 1;
	r->head_seq++;
	if (r->filled < r->nslots)
		r->filled++;
	return s;
}

uint32_t rtx_window(const struct rtx *r)
{
	uint32_t max = r->nslots - r->guard;
	return r->filled < max ? r->filled : max;
}

int rtx_lookup(const struct rtx *r, uint32_t seq, uint32_t *slot)
{
	uint32_t d = r->head_seq - seq;          /* 1 = the last one sent */
	if (d == 0 || d > rtx_window(r))
		return 0;
	*slot = (r->head_slot + r->nslots - d % r->nslots) % r->nslots;
	return 1;
}

uint32_t rtx_pending(const struct rtx *r)
{
	uint32_t n = 0;
	for (unsigned i = r->qh; i != r->qt; i++)
		n += r->q[i % RTX_QN].count;
	return n;
}

uint32_t rtx_nack(struct rtx *r, uint32_t first, uint32_t count, uint32_t *expired)
{
	r->c.nacks++;
	r->c.requested += count;
	/* clip to the window [head - window, head) */
	uint32_t w = rtx_window(r);
	uint32_t lo = r->head_seq - w;
	uint32_t off = first - lo;               /* position of first in the window */
	uint32_t ex = 0;
	if (off >= w) {                          /* starts outside: before lo or at/after head */
		uint32_t back = lo - first;          /* how far before the window */
		if (back <= 0x80000000u && back < count) {
			ex = back;                       /* the tail reaches into the window */
			first = lo;
			count -= back;
			off = 0;
		} else {
			*expired += count;
			r->c.expired += count;
			return 0;
		}
	}
	if (count > w - off) {
		ex += count - (w - off);
		count = w - off;
	}
	*expired += ex;
	r->c.expired += ex;
	if (count == 0)
		return 0;
	if (r->qt - r->qh >= RTX_QN) {
		r->c.q_full += count;
		return 0;
	}
	r->q[r->qt % RTX_QN] = (struct rtx_range){ first, count };
	r->qt++;
	r->c.queued += count;
	return count;
}

int rtx_next(struct rtx *r, uint32_t now_us, unsigned bytes, uint32_t *seq, uint32_t *slot)
{
	if (!r->have_us) {
		r->have_us = 1;
		r->last_us = now_us;
	}
	uint32_t dt = now_us - r->last_us;
	if (dt) {
		uint64_t add = (uint64_t)dt * r->mbps / 8u;     /* Mb/s x us = bits */
		uint64_t t = r->tokens + add;
		r->tokens = t > RTX_BURST_BYTES ? RTX_BURST_BYTES : (uint32_t)t;
		r->last_us = now_us;
	}
	while (r->qh != r->qt) {
		struct rtx_range *q = &r->q[r->qh % RTX_QN];
		if (q->count == 0) {
			r->qh++;
			continue;
		}
		uint32_t s;
		if (!rtx_lookup(r, q->first, &s)) {  /* the window moved past it meanwhile */
			r->c.expired++;
			q->first++;
			q->count--;
			continue;
		}
		if (r->tokens < bytes)
			return 0;
		r->tokens -= bytes;
		*seq = q->first;
		*slot = s;
		q->first++;
		q->count--;
		r->c.resent++;
		return 1;
	}
	return 0;
}
