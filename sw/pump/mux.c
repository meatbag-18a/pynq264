#include "mux.h"
#include "h264hdr.h"
#include "synth.h"
#include "util.h"

void mux_init(struct mux *m, const struct mux_src *src, uint32_t rate, uint32_t delay_ms,
              uint64_t t0)
{
	mem_set(m, 0, sizeof *m);
	m->src = *src;
	m->rate = rate ? rate : 1;
	m->delay90 = delay_ms * 90u;
	m->t0 = t0 & PTS_MASK;
	uint64_t step = (uint64_t)TS_PKT_BITS * 90000u;   /* 90 kHz ticks x rate per packet */
	m->q = (uint32_t)(step / m->rate);
	m->r = (uint32_t)(step % m->rate);
	m->aud_hz = 48000;
	m->psi = 1;
	m->c.min_lead90 = 0x7FFFFFFF;
	m->c.v_min_lead90 = 0x7FFFFFFF;
	m->c.v_max_lead90 = -0x7FFFFFFF;
}

void mux_set_video(struct mux *m, const struct mux_vsrc *vsrc, int drop_nulls)
{
	m->video = 1;
	m->vsrc = *vsrc;
	m->drop_nulls = drop_nulls;
}

static int32_t clamp32(int64_t v)
{
	return v < -0x7FFFFFFF ? -0x7FFFFFFF : v > 0x7FFFFFFF ? 0x7FFFFFFF : (int32_t)v;
}

/* Next access unit: PES header, AUD, SPS/PPS into vpre; the slice spans. 1 if there is one. */
static int fetch_video(struct mux *m, uint64_t pcr)
{
	struct vid_au a;
	if (!m->vsrc.get || !m->vsrc.get(m->vsrc.ctx, &a))
		return 0;
	uint32_t hl = a.hdr ? a.hdr_len : 0;
	if (hl > MUX_VPRE_MAX - PES_HDR_LEN - 3 - H264_AUD_LEN)
		hl = 0;                         /* cannot happen (H264_HDR_MAX); stay safe */
	/* stuffing: first packet's adaptation field (2 bytes with the RAI) + prefix = 0 mod 4 */
	unsigned base = (a.idr ? 2u : 0u) + PES_HDR_LEN + H264_AUD_LEN + hl;
	unsigned stuff = (4u - (base & 3u)) & 3u;
	unsigned k = pes_header_video(m->vpre, a.pts, stuff);
	k += h264_aud(m->vpre + k, a.idr);
	if (hl)
		mem_copy(m->vpre + k, a.hdr, hl);
	m->vpre_len = k + hl;
	m->vpre_off = 0;
	m->vp[0] = a.p[0];
	m->vp[1] = a.p[1];
	m->vn[0] = a.p[0] ? a.n[0] : 0;
	m->vn[1] = a.p[1] ? a.n[1] : 0;
	m->vseg = 0;
	m->voff = 0;
	m->v_pts = a.pts & PTS_MASK;
	m->v_idr = a.idr;
	m->v_first = 1;
	m->v_active = 1;
	m->c.v_aus++;
	m->c.v_bytes += m->vn[0] + m->vn[1];
	if (a.idr)
		m->c.v_idrs++;
	int32_t lead = clamp32(pts_diff(m->v_pts, pcr));
	if (lead > m->c.v_max_lead90)
		m->c.v_max_lead90 = lead;
	return 1;
}

static uint32_t video_left(const struct mux *m)
{
	uint32_t n = m->vpre_len - m->vpre_off;
	for (unsigned i = m->vseg; i < 2; i++)
		n += m->vn[i] - (i == m->vseg ? m->voff : 0);
	return n;
}

static void video_packet(struct mux *m, uint8_t *p, uint64_t pcr)
{
	uint32_t rem = video_left(m);
	unsigned af = m->v_first && m->v_idr ? 2u : 0u;
	if (rem < 184u - af)
		af = 184u - rem;                /* stuffing in the last packet */
	ts_header(p, PID_VIDEO, m->v_first, af ? 3 : 1, m->cc_vid++);
	if (af) {
		p[4] = (uint8_t)(af - 1);
		if (af > 1) {
			p[5] = m->v_first && m->v_idr ? 0x40 : 0x00;   /* random_access_indicator */
			mem_set(p + 6, 0xFF, af - 2);
		}
	}
	uint8_t *d = p + 4 + af;
	uint32_t take = 184u - af;
	uint32_t n = m->vpre_len - m->vpre_off;
	if (n) {
		if (n > take)
			n = take;
		mem_copy(d, m->vpre + m->vpre_off, n);
		m->vpre_off += n;
		d += n;
		take -= n;
	}
	while (take && m->vseg < 2) {
		uint32_t left = m->vn[m->vseg] - m->voff;
		uint32_t c = left < take ? left : take;
		mem_copy(d, m->vp[m->vseg] + m->voff, c);
		d += c;
		take -= c;
		m->voff += c;
		if (m->voff == m->vn[m->vseg]) {
			m->vseg++;
			m->voff = 0;
		}
	}
	m->v_first = 0;
	m->c.v_pkts++;
	if (video_left(m) == 0) {
		int32_t lead = clamp32(pts_diff(m->v_pts, pcr));
		if (lead <= 0)
			m->c.v_late++;
		if (lead < m->c.v_min_lead90)
			m->c.v_min_lead90 = lead;
		m->v_active = 0;
		m->vsrc.release(m->vsrc.ctx);
	}
}

uint64_t mux_next_time(const struct mux *m)
{
	return (m->t0 + m->t) & PTS_MASK;
}

unsigned mux_pes(uint8_t *pes, const struct aud_block *b, unsigned *samples)
{
	unsigned n0 = b->n[0], n1 = b->n[1];
	if (n0 > MUX_MAX_SAMPLES)
		n0 = MUX_MAX_SAMPLES;
	if (n0 + n1 > MUX_MAX_SAMPLES)
		n1 = MUX_MAX_SAMPLES - n0;
	unsigned n = n0 + n1;
	unsigned k = PES_HDR_LEN;
	k += s302m_header(pes + k, n);
	k += s302m_pack(pes + k, b->w[0], n0);
	k += s302m_pack(pes + k, b->w[1], n1);
	pes_header(pes, PES_SID_PRIVATE1, k - PES_HDR_LEN, b->pts);
	*samples = n;
	return k;
}

/* Next block into the PES buffer. Returns 1 if there is PES data to send. */
static int fetch(struct mux *m)
{
	struct aud_block b;
	while (m->src.get && m->src.get(m->src.ctx, &b)) {
		uint32_t hz = fs_hz_of(b.fs_code);
		uint32_t n = b.n[0] + b.n[1];
		if (m->have_seq && ((m->last_seq + 1) & 0x7F) != b.seq)
			m->c.seq_gaps++;
		m->have_seq = 1;
		m->last_seq = b.seq;
		if (b.disc)
			m->c.disc++;
		m->c.dropped_samples += b.dropped;
		if (!hz || n == 0) {           /* SMPTE 302M carries 32/44.1/48 kHz here only */
			m->c.skipped_fs++;
			m->src.release(m->src.ctx);
			continue;
		}
		if (n > MUX_MAX_SAMPLES)
			m->c.truncated++;
		unsigned got;
		m->pes_len = mux_pes(m->pes, &b, &got);
		m->pes_off = 0;
		m->src.release(m->src.ctx);
		m->c.blocks++;
		m->c.samples += got;
		int64_t lead = pts_diff(b.pts, (mux_next_time(m) - m->delay90) & PTS_MASK);
		if (lead < 0)
			m->c.late++;
		if (lead < m->c.min_lead90)
			m->c.min_lead90 = lead < -0x7FFFFFFF ? -0x7FFFFFFF : (int32_t)lead;
		if (hz != m->aud_hz) {          /* new PMT version before the new rate's first PES */
			m->aud_hz = hz;
			m->pmt_ver = (uint8_t)((m->pmt_ver + 1) & 0x1F);
			m->psi = 1;
			m->c.rate_changes++;
		}
		return 1;
	}
	return 0;
}

/* One packet; returns 1 if it is a null packet */
static int packet(struct mux *m, uint8_t *p)
{
	int null = 0;
	uint64_t pcr = (mux_next_time(m) - m->delay90) & PTS_MASK;
	uint64_t since = m->t - m->last_pcr_t;
	if (m->psi == 0 && m->t >= m->next_psi)
		m->psi = 1;
	if (m->pes_off >= m->pes_len)
		(void)fetch(m);                 /* may schedule PSI (rate change) */
	if (m->psi == 1) {
		ts_pat(p, m->cc_pat++);
		m->psi = 2;
		m->c.psi_pkts++;
	} else if (m->psi == 2) {
		ts_pmt(p, m->cc_pmt++, m->pmt_ver, m->aud_hz, m->video);
		m->psi = 0;
		m->next_psi = m->t + MUX_PSI_90;
		m->c.psi_pkts++;
	} else if (m->pes_off < m->pes_len) {
		int with_pcr = !m->pcr_valid || since >= MUX_PCR_90;
		m->pes_off += ts_pes_packet(p, PID_AUDIO, m->cc_aud++, m->pes, m->pes_len, m->pes_off,
		                            with_pcr ? (int64_t)pcr : -1);
		m->c.aud_pkts++;
		if (with_pcr) {
			m->pcr_valid = 1;
			m->last_pcr_t = m->t;
			m->c.pcrs++;
		}
	} else if (!m->pcr_valid || since >= MUX_PCR_MAX_90) {
		ts_pcr_only(p, PID_AUDIO, (m->cc_aud - 1u) & 0xF, pcr);
		m->pcr_valid = 1;
		m->last_pcr_t = m->t;
		m->c.pcrs++;
		m->c.pcr_pkts++;
	} else if (m->video && (m->v_active || fetch_video(m, pcr))) {
		video_packet(m, p, pcr);
	} else {
		ts_null(p);
		m->c.null_pkts++;
		null = 1;
	}
	m->c.pkts++;
	m->t += m->q;
	m->acc += m->r;
	if (m->acc >= m->rate) {
		m->acc -= m->rate;
		m->t++;
	}
	return null;
}

void mux_datagram(struct mux *m, uint8_t *out)
{
	uint64_t t_first = m->t;
	for (unsigned i = 0; i < TS_PER_DGRAM;) {
		if (packet(m, out + i * TS_PKT) && m->drop_nulls && m->t - t_first < MUX_VBR_SPAN_90) {
			m->c.null_pkts--;
			m->c.pkts--;
			m->c.null_dropped++;
			continue;
		}
		i++;
	}
}
