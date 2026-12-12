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
	rtx_tests();
	synth_tests();
}
