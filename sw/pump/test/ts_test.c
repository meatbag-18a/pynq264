/* Host test of the Phase 5 stream code (make pump-test): TS/PES/PCR/302M bytes against the
 * independent Python model (ts_model.py -> ts_vectors.h), mux scheduling and PCR/PSI rules,
 * the rtx window and NACK queue, and the synthetic source's ring format. */
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "capture.h"
#include "mux.h"
#include "rtx.h"
#include "s302m.h"
#include "synth.h"
#include "ts.h"
#include "ts_vectors.h"

extern int fails, checks;

#define CHECK(what, cond) do {                                                 \
	checks++;                                                                  \
	if (!(cond)) { fails++; printf("FAIL %s (%s:%d)\n", what, __FILE__, __LINE__); } \
} while (0)

#define EQU(what, want, got) do {                                              \
	unsigned long long w_ = (want), g_ = (got);                                \
	checks++;                                                                  \
	if (w_ != g_) { fails++; printf("FAIL %s: want %llu (0x%llx) got %llu (0x%llx)\n", what, w_, w_, g_, g_); } \
} while (0)

static void bytes_eq(const char *what, const uint8_t *want, unsigned nw, const uint8_t *got,
                     unsigned ng)
{
	checks++;
	if (nw != ng || memcmp(want, got, nw)) {
		fails++;
		printf("FAIL %s: length want %u got %u", what, nw, ng);
		for (unsigned i = 0; i < nw && i < ng; i++)
			if (want[i] != got[i]) {
				printf(", first difference at byte %u: want 0x%02x got 0x%02x", i, want[i],
				       got[i]);
				break;
			}
		printf("\n");
	}
}

static void vector_tests(void)
{
	uint8_t p[188 * 12];
	EQU("CRC-32/MPEG-2 of 123456789", V_CRC_123456789, ts_crc32((const uint8_t *)"123456789", 9));
	ts_pat(p, 3);
	bytes_eq("PAT", v_pat_cc3, sizeof v_pat_cc3, p, 188);
	ts_pmt(p, 5, 2, 44100, 0);
	bytes_eq("PMT", v_pmt_cc5_v2_44k, sizeof v_pmt_cc5_v2_44k, p, 188);
	EQU("PMT CRC over the section is 0", 0, ts_crc32(p + 5, 3 + (((p[6] & 15) << 8) | p[7])));
	ts_null(p);
	bytes_eq("null packet", v_null, sizeof v_null, p, 188);
	ts_pcr_only(p, PID_AUDIO, 9, 0x1FFFFFFFFull);
	bytes_eq("PCR-only packet", v_pcr_only, sizeof v_pcr_only, p, 188);
	ts_put_pcr(p, 0x123456789ull, 0);
	bytes_eq("PCR field", v_pcr_field, sizeof v_pcr_field, p, 6);
	ts_put_pts(p, 0x1ABCDEF01ull);
	bytes_eq("PTS field", v_pts_field, sizeof v_pts_field, p, 5);

	/* PES of a 192-sample block split over the ring end, and of a 5-sample block with every
	 * flag combination the generator made (V/U/C/parity/ECC/B) */
	uint8_t pes[PES_MAX];
	unsigned ns;
	struct aud_block b = { 0x1ABCDEF01ull, 3, 0, 0, 0, { v_blk192, v_blk192 + 100 }, { 100, 92 } };
	unsigned n = mux_pes(pes, &b, &ns);
	bytes_eq("PES 192 samples (302M)", v_pes192, sizeof v_pes192, pes, n);
	EQU("samples", 192, ns);
	struct aud_block b5 = { 12345, 3, 0, 0, 0, { v_blk5, 0 }, { 5, 0 } };
	n = mux_pes(pes, &b5, &ns);
	bytes_eq("PES 5 samples, flags (302M V/U/C/F)", v_pes5, sizeof v_pes5, pes, n);

	/* packetization: PCR in the first packet, stuffing in the last */
	unsigned off = 0, k = 0, cc = 14;
	while (off < sizeof v_pes192) {
		off += ts_pes_packet(p + 188 * k, PID_AUDIO, cc, v_pes192, sizeof v_pes192, off,
		                     k == 0 ? (int64_t)0x100000000ll : -1);
		cc = (cc + 1) & 15;
		k++;
	}
	bytes_eq("TS packets of the 192-sample PES", v_ts192, sizeof v_ts192, p, 188 * k);
	off = k = 0;
	while (off < sizeof v_pes5) {
		off += ts_pes_packet(p + 188 * k, PID_AUDIO, 2 + k, v_pes5, sizeof v_pes5, off, -1);
		k++;
	}
	bytes_eq("TS packet of the 5-sample PES", v_ts5, sizeof v_ts5, p, 188 * k);
	off = k = 0;
	while (off < sizeof v_pes_af1) {
		off += ts_pes_packet(p + 188 * k, PID_AUDIO, k, v_pes_af1, sizeof v_pes_af1, off, -1);
		k++;
	}
	bytes_eq("TS: 1-byte adaptation field", v_ts_af1, sizeof v_ts_af1, p, 188 * k);
	off = k = 0;
	while (off < sizeof v_pes_af2) {
		off += ts_pes_packet(p + 188 * k, PID_AUDIO, k, v_pes_af2, sizeof v_pes_af2, off, -1);
		k++;
	}
	bytes_eq("TS: 2-byte adaptation field", v_ts_af2, sizeof v_ts_af2, p, 188 * k);
}

/* ---- mux with a scripted source ---- */
static struct aud_block q[8];
static unsigned qn, qh;
static int s_get(void *ctx, struct aud_block *b)
{
	(void)ctx;
	if (qh == qn)
		return 0;
	*b = q[qh];
	return 1;
}
static void s_rel(void *ctx) { (void)ctx; qh++; }

static unsigned pid_of(const uint8_t *p) { return (p[1] & 0x1Fu) << 8 | p[2]; }

static void mux_tests(void)
{
	static struct mux m;
	static const struct mux_src src = { 0, s_get, s_rel };
	uint8_t d[TS_DGRAM];
	const uint64_t t0 = PTS_MASK - 5000;           /* crosses the 33-bit wrap */
	const uint32_t rate = 4000000;
	qn = qh = 0;
	mux_init(&m, &src, rate, 100, t0);
	EQU("first packet time", t0, mux_next_time(&m));
	mux_datagram(&m, d);
	EQU("packet 0 = PAT", PID_PAT, pid_of(d));
	EQU("packet 1 = PMT", PID_PMT, pid_of(d + 188));
	EQU("packet 2 = PCR only (no audio yet)", PID_AUDIO, pid_of(d + 376));
	EQU("  adaptation only", 0x20, d[376 + 3] & 0x30);
	EQU("packet 3 = null", PID_NULL, pid_of(d + 564));
	/* time after 7 packets: 7 * 1504 * 90000 / 4e6 = 236.88 ticks */
	EQU("time after 1 datagram", (t0 + 236) & PTS_MASK, mux_next_time(&m));
	for (int i = 1; i < 1000; i++)
		mux_datagram(&m, d);
	EQU("time after 1000 datagrams (exact rational)",
	    (t0 + 1000ull * 7 * 1504 * 90000 / rate) & PTS_MASK, mux_next_time(&m));
	/* 7000 packets = 2.632 s: PSI every 100 ms (27 x 2), PCR-only every ~30 ms (80 packets
	 * of 0.376 ms = 30.08 ms) */
	EQU("PSI packets", 2 * 27, m.c.psi_pkts);
	CHECK("PCR-only every ~30 ms without audio", m.c.pcr_pkts >= 86 && m.c.pcr_pkts <= 89);
	EQU("no audio packets", 0, m.c.aud_pkts);

	/* audio: a 44.1 kHz block makes a new PMT version first, then its PES with a PCR */
	static uint64_t w[192];
	for (int i = 0; i < 192; i++)
		w[i] = (uint64_t)i * 0x10001u;
	uint64_t now = mux_next_time(&m);
	q[0] = (struct aud_block){ (now + 100) & PTS_MASK, 2, 5, 0, 0, { w, 0 }, { 192, 0 } };
	q[1] = (struct aud_block){ (now + 492) & PTS_MASK, 2, 6, 0, 0, { w, 0 }, { 192, 0 } };
	q[2] = (struct aud_block){ (now + 884) & PTS_MASK, 0, 8, 1, 7, { w, 0 }, { 192, 0 } };
	q[3] = (struct aud_block){ (now + 900) & PTS_MASK, 3, 9, 0, 0, { w, 0 }, { 192, 0 } };
	qn = 4;
	uint64_t pcrs0 = m.c.pcrs;
	uint8_t seen[4 * TS_DGRAM];
	for (int i = 0; i < 4; i++)
		mux_datagram(&m, seen + i * TS_DGRAM);
	EQU("PAT before the new rate", PID_PAT, pid_of(seen));
	EQU("PMT next", PID_PMT, pid_of(seen + 188));
	EQU("PMT version 1", 1, (seen[188 + 10] >> 1) & 0x1F);
	CHECK("PMT carries 44100", seen[188 + 5 + 29] == 0x00 && seen[188 + 5 + 30] == 0x00 &&
	      seen[188 + 5 + 31] == 0xAC && seen[188 + 5 + 32] == 0x44);
	EQU("then the PES start", 0x40 | (PID_AUDIO >> 8), seen[376 + 1]);
	CHECK("PCR counted", m.c.pcrs > pcrs0);
	EQU("blocks", 3, m.c.blocks);                   /* fs code 0 skipped */
	EQU("skipped (fs code 0)", 1, m.c.skipped_fs);
	EQU("discontinuity counted", 1, m.c.disc);
	EQU("seq gaps (6 -> 8)", 1, m.c.seq_gaps);
	EQU("dropped samples", 7, m.c.dropped_samples);
	EQU("rate changes (48k -> 44.1k -> 48k)", 2, m.c.rate_changes);
	CHECK("no block late (delay 100 ms)", m.c.late == 0);
	/* continuity counters per PID over these datagrams */
	int last[0x2000];
	memset(last, -1, sizeof last);
	int cc_bad = 0;
	for (unsigned i = 0; i < 4 * TS_PER_DGRAM; i++) {
		const uint8_t *p = seen + 188 * i;
		unsigned pid = pid_of(p), cc = p[3] & 15, pay = p[3] & 0x10;
		if (pid == PID_NULL)
			continue;
		if (last[pid] >= 0 && cc != (pay ? (unsigned)(last[pid] + 1) & 15 : (unsigned)last[pid]))
			cc_bad++;
		last[pid] = (int)cc;
	}
	EQU("continuity counters", 0, cc_bad);
	CHECK("lead PTS - PCR about delay", m.c.min_lead90 > 8000 && m.c.min_lead90 <= 9100);

	/* late block: PTS behind the PCR */
	q[0] = (struct aud_block){ (mux_next_time(&m) - 9100) & PTS_MASK, 3, 10, 0, 0, { w, 0 }, { 10, 0 } };
	qn = 1;
	qh = 0;
	mux_datagram(&m, d);
	EQU("late block counted", 1, m.c.late);
}

/* ---- silence (mux_set_silence): audio PES of the mux's datagrams ---- */
#define SPES_MAX 1024
static struct { uint64_t pts; unsigned n, zero, vucf_ok; } spes[SPES_MAX];
static unsigned nspes;

/* Collect the audio PES starts of a datagram: PTS, sample count, all-zero (first packet) */
static void collect_pes(const uint8_t *d)
{
	for (unsigned i = 0; i < TS_PER_DGRAM; i++) {
		const uint8_t *p = d + 188 * i;
		if (pid_of(p) != PID_AUDIO || !(p[1] & 0x40))
			continue;
		unsigned o = 4 + ((p[3] & 0x20) ? 1u + p[4] : 0u);
		const uint8_t *e = p + o;
		uint64_t pts = (uint64_t)(e[9] >> 1 & 7) << 30 | (uint64_t)e[10] << 22 |
		               (uint64_t)(e[11] >> 1) << 15 | (uint64_t)e[12] << 7 | e[13] >> 1;
		unsigned size = (unsigned)e[14] << 8 | e[15];
		unsigned zero = 1, vucf_ok = 1;
		/* the pairs in this packet: L/R bits zero; F (bit 0 of the L nibble) on pair 0 only */
		for (unsigned k = 0; o + 18 + 7 * (k + 1) <= 188 && k < size / 7; k++) {
			uint64_t v = 0;
			for (int b = 0; b < 7; b++)
				v = v << 8 | e[18 + 7 * k + b];
			if ((v >> 32 & 0xFFFFFF) || (v >> 4 & 0xFFFFFF))
				zero = 0;
			if ((v >> 28 & 0xD) != (k == 0 ? 1u : 0u) || (v & 0xD))   /* V, U = 0; F */
				vucf_ok = 0;
		}
		if (nspes < SPES_MAX) {
			spes[nspes].pts = pts;
			spes[nspes].n = size / 7;
			spes[nspes].zero = zero;
			spes[nspes].vucf_ok = vucf_ok;
			nspes++;
		}
	}
}

/* Datagrams until the packet clock is at t (or the scripted queue is drained) */
static void run_to(struct mux *m, uint64_t t)
{
	uint8_t d[TS_DGRAM];
	while (pts_diff(t, mux_next_time(m)) > 0) {
		mux_datagram(m, d);
		collect_pes(d);
	}
}

/* PES i continues PES i - 1 (at hz) within tol ticks */
static int contiguous(unsigned i, uint32_t hz, unsigned tol)
{
	int64_t want = (int64_t)(spes[i - 1].n * 90000ull / hz);
	int64_t d = pts_diff(spes[i].pts, spes[i - 1].pts) - want;
	return d >= -(int64_t)tol && d <= (int64_t)tol;
}

static void silence_tests(void)
{
	static struct mux m;
	static const struct mux_src src = { 0, s_get, s_rel };
	static uint64_t w[192];
	const uint64_t t0 = PTS_MASK - 50000;          /* crosses the 33-bit wrap */
	for (int i = 0; i < 192; i++)
		w[i] = (uint64_t)(i + 1) * 0x10001u | (i == 0 ? AUDW_B : 0);
	qn = qh = 0;
	nspes = 0;
	mux_init(&m, &src, 4000000, 500, t0);
	mux_set_silence(&m, 1);
	EQU("silence: grace 100 ms (delay 500 ms)", 9000, m.sil_grace90);
	/* no source audio: nothing within grace + one block, then 48 kHz silence from t0 */
	run_to(&m, (t0 + 9000 + 360 - 300) & PTS_MASK);   /* a datagram is 237 ticks */
	EQU("silence: none before the grace has passed", 0, m.c.sil_blocks);
	run_to(&m, (t0 + 90000) & PTS_MASK);
	CHECK("silence: ~1 s - 104 ms of blocks", m.c.sil_blocks >= 224 && m.c.sil_blocks <= 226);
	EQU("silence: one run", 1, m.c.sil_runs);
	EQU("silence: first PES at t0", t0, nspes ? spes[0].pts : 0);
	unsigned bad = 0, nz = 0, vb = 0;
	for (unsigned i = 0; i < nspes; i++) {
		bad += i && !contiguous(i, 48000, 0);
		nz += !spes[i].zero;
		vb += !spes[i].vucf_ok;
	}
	EQU("silence: PES contiguous at 48 kHz (exact)", 0, bad);
	EQU("silence: samples zero", 0, nz);
	EQU("silence: V/U 0, F on the first sample", 0, vb);
	EQU("silence: 192 samples per PES", 192, spes[1].n);
	EQU("silence: none late", 0, m.c.late);
	CHECK("silence: lead about delay - grace - block", m.c.min_lead90 > 9000 * 4 - 400 &&
	      m.c.min_lead90 <= 45000 - 9000 - 360 + 10);
	EQU("silence: no real blocks counted", 0, m.c.blocks);

	/* a 44.1 kHz source starts: its first block (PTS 4.35 ms ago) after a gap behind the
	 * silence: the gap is filled at 48 kHz, then the PMT changes, then the real PES */
	uint64_t now = mux_next_time(&m);
	uint64_t pr = (now - 392) & PTS_MASK;
	unsigned n0 = nspes;
	q[0] = (struct aud_block){ pr, 2, 0, 0, 0, { w, 0 }, { 192, 0 } };
	q[1] = (struct aud_block){ (pr + 391) & PTS_MASK, 2, 1, 0, 0, { w, 0 }, { 192, 0 } };
	qn = 2;
	qh = 0;
	run_to(&m, (now + 9000) & PTS_MASK);   /* ~26 fill PES take ~80 ms at 4 Mb/s */
	EQU("transition: both real blocks muxed", 2, m.c.blocks);
	unsigned ir = 0;
	for (unsigned i = n0; i < nspes; i++)
		if (spes[i].pts == pr)
			ir = i;
	CHECK("transition: the real PES with its own PTS", ir > n0);
	bad = nz = 0;
	for (unsigned i = n0; i < ir; i++) {
		bad += !contiguous(i, 48000, 1);
		nz += !spes[i].zero;
	}
	EQU("transition: gap fill contiguous (48 kHz, +-1 tick)", 0, bad);
	EQU("transition: gap fill is silence", 0, nz);
	CHECK("transition: real PES continues the fill (+-1 tick)", ir && contiguous(ir, 48000, 1));
	CHECK("transition: real PES not zero", ir && !spes[ir].zero);
	CHECK("transition: second real PES contiguous",
	      ir && ir + 1 < nspes && contiguous(ir + 1, 44100, 0));
	EQU("transition: PMT rate change once", 1, m.c.rate_changes);
	EQU("transition: PMT rate 44100", 44100, m.aud_hz);
	EQU("transition: no jump", 0, m.c.sil_jumps);

	/* the source stops: silence again, at the last rate (44.1 kHz), from the real end */
	unsigned n1 = nspes;
	uint32_t runs = m.c.sil_runs;
	run_to(&m, (now + 45000) & PTS_MASK);
	EQU("stop: a new run", runs + 1, m.c.sil_runs);
	EQU("stop: silence at 44.1 kHz", 44100, m.sil_hz);
	CHECK("stop: silence after the real PES", n1 && nspes > n1 + 50 && contiguous(n1, 44100, 1));
	bad = nz = 0;
	for (unsigned i = n1; i < nspes; i++) {
		bad += i > n1 && !contiguous(i, 44100, 1);   /* 391.84 ticks per block */
		nz += !spes[i].zero;
	}
	EQU("stop: contiguous (44.1 kHz, +-1 tick)", 0, bad);
	EQU("stop: zero", 0, nz);
	EQU("stop: still one rate change", 1, m.c.rate_changes);

	/* a real block that overlaps the silence already sent (should not happen: it would be
	 * > 100 ms late): sent unchanged, counted */
	now = mux_next_time(&m);
	q[0] = (struct aud_block){ (m.a_end - 2000) & PTS_MASK, 2, 2, 0, 0, { w, 0 }, { 192, 0 } };
	qn = 1;
	qh = 0;
	run_to(&m, (now + 100) & PTS_MASK);
	EQU("overlap: counted as a jump", 1, m.c.sil_jumps);
	EQU("overlap: the real block is still sent", 3, m.c.blocks);
	EQU("no PES late", 0, m.c.late);

	/* off (audio-only default): no silence at all */
	static struct mux m2;
	qn = qh = 0;
	mux_init(&m2, &src, 4000000, 500, t0);
	nspes = 0;
	run_to(&m2, (t0 + 90000) & PTS_MASK);
	EQU("silence off: no audio PES", 0, nspes);
	EQU("silence off: no silence", 0, m2.c.sil_blocks);
	/* a short PCR delay limits the grace to half of it */
	mux_init(&m2, &src, 4000000, 40, t0);
	mux_set_silence(&m2, 1);
	EQU("silence: grace = delay / 2 (delay 40 ms)", 1800, m2.sil_grace90);
}

static void rtx_tests(void)
{
	static struct rtx r;
	uint32_t slot, seq, ex = 0;
	rtx_init(&r, 100, 10, 100);
	EQU("empty window", 0, rtx_window(&r));
	CHECK("nothing to look up", !rtx_lookup(&r, 0, &slot));
	EQU("nack before anything is sent", 0, rtx_nack(&r, 0, 5, &ex));
	EQU("  expired", 5, ex);
	for (int i = 0; i < 50; i++)
		EQU("slots in order", (unsigned)i, rtx_push(&r));
	EQU("window 50", 50, rtx_window(&r));
	CHECK("lookup 49", rtx_lookup(&r, 49, &slot) && slot == 49);
	CHECK("lookup 50 (not sent)", !rtx_lookup(&r, 50, &slot));
	for (int i = 0; i < 100; i++)
		rtx_push(&r);
	EQU("window capped at slots - guard", 90, rtx_window(&r));
	CHECK("lookup 149 -> slot 49", rtx_lookup(&r, 149, &slot) && slot == 49);
	CHECK("lookup 60 = oldest in window -> slot 60", rtx_lookup(&r, 60, &slot) && slot == 60);
	CHECK("lookup 59 expired", !rtx_lookup(&r, 59, &slot));
	ex = 0;
	EQU("nack 55..64: 5 queued", 5, rtx_nack(&r, 55, 10, &ex));
	EQU("  5 expired", 5, ex);
	ex = 0;
	EQU("nack 145..154: 5 queued (150.. not sent)", 5, rtx_nack(&r, 145, 10, &ex));
	EQU("  5 expired", 5, ex);
	ex = 0;
	EQU("nack in the future", 0, rtx_nack(&r, 1000, 3, &ex));
	EQU("  3 expired", 3, ex);
	EQU("pending", 10, rtx_pending(&r));
	/* rate limit: 100 Mb/s = 12.5 bytes/us; the bucket starts full (64 x 1400 B) */
	unsigned sent = 0;
	while (rtx_next(&r, 0, 1332, &seq, &slot))
		sent++;
	EQU("burst then empty", 10, sent);
	EQU("resent", 10, r.c.resent);
	/* expiry while queued: queue the oldest, then move the window */
	ex = 0;
	rtx_nack(&r, 60, 2, &ex);
	rtx_push(&r);
	CHECK("first expired, second sent", rtx_next(&r, 1000000, 1332, &seq, &slot) && seq == 61);
	EQU("expired while queued", 1 + 5 + 5 + 3 + 5, r.c.expired);
	/* rate: drain the bucket, then 1332 bytes need ~107 us at 100 Mb/s */
	rtx_init(&r, 1000, 10, 100);
	for (int i = 0; i < 500; i++)
		rtx_push(&r);
	ex = 0;
	rtx_nack(&r, 0, 400, &ex);
	unsigned t = 0, n = 0;
	while (rtx_next(&r, t, 1332, &seq, &slot))
		n++;
	EQU("bucket depth in datagrams", RTX_BURST_BYTES / 1332, n);
	CHECK("not yet after 50 us", !rtx_next(&r, t + 50, 1332, &seq, &slot));
	CHECK("after 110 us", rtx_next(&r, t + 110, 1332, &seq, &slot));
	/* queue full */
	rtx_init(&r, 1000, 10, 100);
	for (int i = 0; i < 500; i++)
		rtx_push(&r);
	for (unsigned i = 0; i < RTX_QN; i++)
		rtx_nack(&r, i, 1, &ex);
	EQU("queue full -> not queued", 0, rtx_nack(&r, 100, 2, &ex));
	EQU("q_full counted", 2, r.c.q_full);
	/* sequence numbers across 2^32 */
	rtx_init(&r, 100, 10, 100);
	r.head_seq = 0xFFFFFFF0u;
	for (int i = 0; i < 32; i++)
		rtx_push(&r);
	CHECK("lookup across the wrap", rtx_lookup(&r, 0xFFFFFFFEu, &slot) && slot == 14);
	ex = 0;
	EQU("nack across the wrap", 8, rtx_nack(&r, 0xFFFFFFFCu, 8, &ex));
	EQU("  none expired", 0, ex);
	uint8_t h[RTX_HDR];
	rtx_hdr(h, 0x01020304u, 0xA0B0C0D0u, RTX_F_RETX);
	static const uint8_t hw[RTX_HDR] = { 'P', 'M', 'T', 'S', 1, 1, 0, 16, 1, 2, 3, 4,
	                                     0xA0, 0xB0, 0xC0, 0xD0 };
	bytes_eq("rtx header", hw, RTX_HDR, h, RTX_HDR);
}

/* ---- synthetic source: ring format, release, drops ---- */
static uint64_t clk90;
static uint64_t host_clk(void) { return clk90; }
static uint8_t ring[1 << 20] __attribute__((aligned(64)));

static uint64_t word_at(const uint8_t *r, uint32_t off)
{
	uint64_t w = 0;
	for (int i = 7; i >= 0; i--)
		w = w << 8 | r[off + i];
	return w;
}

static void synth_tests(void)
{
	static struct synth s;
	static uint8_t small[8 * 193 * 3];          /* three blocks */
	struct cap_index e;
	synth_init(&s, small, sizeof small, 48000);
	synth_start(&s, PTS_MASK - 100);             /* crosses the wrap */
	EQU("nothing before 4 ms", 0, synth_run(&s, PTS_MASK - 100 + 359, 100));
	EQU("first block at 4 ms", 1, synth_run(&s, PTS_MASK - 100 + 360, 100));
	CHECK("index entry", synth_peek(&s, &e) && e.off == 0 && e.words == 193 &&
	      e.pts == PTS_MASK - 100 && e.fs_code == 3 && e.seq == 0 && !e.disc);
	uint64_t h = word_at(small, 0);
	EQU("header word", aud_header_word(&e, 1), h);
	EQU("  bit 63", 1, h >> 63);
	EQU("  B on first", 1, h >> 37 & 1);
	EQU("  fs", 3, h >> 33 & 7);
	EQU("  PTS", PTS_MASK - 100, h & PTS_MASK);
	uint32_t xl = 0x1234567u + 48000, xr = 0x7654321u + 48000;
	uint64_t w0 = word_at(small, 8);
	EQU("sample 0 L", (uint32_t)synth_sample(synth_xorshift(&xl)) & 0xFFFFFF, w0 & 0xFFFFFF);
	EQU("sample 0 R", (uint32_t)synth_sample(synth_xorshift(&xr)) & 0xFFFFFF, w0 >> 24 & 0xFFFFFF);
	EQU("sample 0 B flag", 1, w0 >> 48 & 1);
	EQU("sample 1 no B", 0, word_at(small, 16) >> 48 & 1);
	EQU("C bit of sample 2 (CS byte 0 bit 2)", 1, word_at(small, 24) >> 51 & 1);
	/* fill: 2 more fit, then drops; release one and the next is written with disc */
	EQU("3 blocks by 16 ms", 3, synth_run(&s, PTS_MASK - 100 + 4 * 360, 100));
	EQU("one dropped (ring full)", 1, s.dropped_blocks);
	synth_pop(&s);
	synth_release(&s, 193 * 8);
	EQU("next block written", 1, synth_run(&s, PTS_MASK - 100 + 5 * 360, 100));
	struct cap_index f;
	synth_peek(&s, &f);
	EQU("second entry pts", (PTS_MASK - 100 + 360) & PTS_MASK, f.pts);
	synth_pop(&s);
	synth_peek(&s, &f);
	synth_pop(&s);
	synth_peek(&s, &f);
	CHECK("after the drop: disc, dropped 192, seq continues, wrapped to offset 0",
	      f.disc && f.dropped == 192 && f.seq == 3 && f.off == 0);
	EQU("its PTS skips the dropped block", (PTS_MASK - 100 + 4 * 360) & PTS_MASK, f.pts);

	/* capture.c over the synthetic source, ring wrap inside a block */
	capture_host_init(ring, 193 * 8 * 5 + 64, host_clk);
	clk90 = 1000;
	CHECK("open synth", capture_open(CAP_SRC_SYNTH, 44100) == 0);
	capture_start();
	struct aud_block b;
	unsigned blocks = 0, wrapped = 0, samples = 0;
	uint32_t l = 0x1234567u + 44100;
	int bad = 0;
	for (int t = 0; t < 2000; t++) {
		clk90 += 90;
		capture_poll();
		while (capture_get(0, &b)) {
			if (b.n[1])
				wrapped++;
			for (int sp = 0; sp < 2; sp++)
				for (uint32_t i = 0; i < b.n[sp]; i++)
					if ((b.w[sp][i] & 0xFFFFFF) !=
					    ((uint32_t)synth_sample(synth_xorshift(&l)) & 0xFFFFFF))
						bad++;
			samples += b.n[0] + b.n[1];
			blocks++;
			capture_release(0);
		}
	}
	EQU("2 s at 44.1 kHz in blocks of 192", 88200 / 192, blocks);
	CHECK("blocks wrapped the ring", wrapped > 10);
	EQU("samples in sequence across wraps", 0, bad);
	EQU("no drops", 0, cap_synth.dropped_blocks);
	EQU("no header mismatch", 0, cap_stats.hdr_mismatch);
}

void ts_tests(void)
{
	vector_tests();
	mux_tests();
	silence_tests();
	rtx_tests();
	synth_tests();
}
