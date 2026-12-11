#include "mux.h"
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

static void packet(struct mux *m, uint8_t *p)
{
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
		ts_pmt(p, m->cc_pmt++, m->pmt_ver, m->aud_hz);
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
	} else {
		ts_null(p);
		m->c.null_pkts++;
	}
	m->c.pkts++;
	m->t += m->q;
	m->acc += m->r;
	if (m->acc >= m->rate) {
		m->acc -= m->rate;
		m->t++;
	}
}

void mux_datagram(struct mux *m, uint8_t *out)
{
	for (unsigned i = 0; i < TS_PER_DGRAM; i++)
		packet(m, out + i * TS_PKT);
}
