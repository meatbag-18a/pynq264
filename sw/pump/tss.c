#include "tss.h"
#include "util.h"

void tss_start(struct tss *s, const struct tss_ops *ops, const struct mux_src *src, int fmt,
               uint32_t ts_rate, uint32_t delay_ms, uint32_t rtx_mbps, uint32_t nslots,
               uint32_t guard, uint64_t now90, uint32_t stream_id, uint32_t audio_hz)
{
	mem_set(s, 0, sizeof *s);
	s->ops = *ops;
	s->fmt = fmt;
	s->stream_id = stream_id;
	mux_init(&s->mux, src, ts_rate, delay_ms, now90);
	if (audio_hz)
		s->mux.aud_hz = audio_hz;      /* the first PMT's rate (expected source rate) */
	rtx_init(&s->rtx, nslots, guard, rtx_mbps);
}

unsigned tss_poll(struct tss *s, uint64_t now90, uint32_t now_us, unsigned budget)
{
	uint8_t pre[RTX_HDR];
	unsigned plen = s->fmt == FMT_RTX ? RTX_HDR : 0;
	unsigned n = 0, room = s->ops.tx_room(s->ops.ctx);
	while (n < budget && n < room) {
		int64_t behind = pts_diff(now90, mux_next_time(&s->mux));
		if (behind < 0)
			break;
		if ((uint64_t)behind > s->max_behind90)
			s->max_behind90 = (uint32_t)behind;
		uint32_t seq = s->rtx.head_seq;
		uint32_t i = rtx_push(&s->rtx);
		mux_datagram(&s->mux, s->ops.slot(s->ops.ctx, i));
		s->ops.slot_written(s->ops.ctx, i);
		if (plen)
			rtx_hdr(pre, seq, s->stream_id, 0);
		s->ops.send(s->ops.ctx, pre, plen, i);
		s->dgrams++;
		s->bytes += plen + TS_DGRAM;
		n++;
	}
	if (s->fmt != FMT_RTX)
		return n;
	while (n < room) {
		uint32_t seq, i;
		if (!rtx_next(&s->rtx, now_us, RTX_HDR + TS_DGRAM, &seq, &i))
			break;
		rtx_hdr(pre, seq, s->stream_id, RTX_F_RETX);
		s->ops.send(s->ops.ctx, pre, RTX_HDR, i);
		s->bytes += RTX_HDR + TS_DGRAM;
		n++;
	}
	return n;
}
