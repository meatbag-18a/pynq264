/* Host test of the Phase 7 mode A code (make pump-test): SPS/PPS/AUD bytes against
 * sim/hardh264/h264hdr.py (via ts_model.py -> ts_vectors.h), the video PMT and the video
 * PES/TS packetization against ts_model.py's independent model, VBR null dropping, the rate
 * control on a synthetic encoder model, and venc.c (index entries -> access units) on a
 * scripted HAL. */
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "h264hdr.h"
#include "mux.h"
#include "rc.h"
#include "ts.h"
#include "venc.h"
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

static unsigned pid_of(const uint8_t *p) { return (p[1] & 0x1Fu) << 8 | p[2]; }

/* ---- SPS/PPS/AUD ---- */
static void hdr_tests(void)
{
	uint8_t b[H264_HDR_MAX];
	char what[96];
	for (unsigned i = 0; i < sizeof v_h264 / sizeof v_h264[0]; i++) {
		const struct h264_vec *v = &v_h264[i];
		struct h264_hdr_cfg c = { v->w, v->h, 51, v->full, v->bt709, 1, v->dbk,
		                          v->cl >= 0, (uint8_t)(v->cl >= 0 ? v->cl : 0) };
		unsigned n = h264_sps_pps(b, &c);
		snprintf(what, sizeof what,
		         "SPS+PPS %ux%u full %u bt709 %u dbk-off %u chroma-loc %d = h264hdr.py",
		         v->w, v->h, v->full, v->bt709, v->dbk, v->cl);
		bytes_eq(what, v->b, v->len, b, n);
	}
	EQU("AUD length", H264_AUD_LEN, h264_aud(b, 1));
	bytes_eq("AUD IDR", v_aud_idr, sizeof v_aud_idr, b, 6);
	h264_aud(b, 0);
	bytes_eq("AUD P", v_aud_p, sizeof v_aud_p, b, 6);
}

/* ---- video in the mux ---- */
#define AU_MAX 8
static struct vid_au aus[AU_MAX];
static unsigned au_n, au_h, au_rel;
static uint8_t nal_buf[AU_MAX][5200];
static uint8_t hdr_buf[H264_HDR_MAX];

static int v_get(void *ctx, struct vid_au *a)
{
	(void)ctx;
	if (au_h == au_n)
		return 0;
	*a = aus[au_h];
	return 1;
}
static void v_rel(void *ctx) { (void)ctx; au_h++; au_rel++; }

static void mux_video_tests(void)
{
	static struct mux m;
	static const struct mux_src no_audio = { 0, 0, 0 };
	static const struct mux_vsrc vs = { 0, v_get, v_rel };
	uint8_t p[188];
	ts_pmt(p, 7, 0, 48000, 1);
	bytes_eq("PMT with H.264 = model", v_pmt_video_cc7, sizeof v_pmt_video_cc7, p, 188);
	EQU("PMT with video: CRC over the section is 0", 0,
	    ts_crc32(p + 5, 3 + (((p[6] & 15) << 8) | p[7])));

	struct h264_hdr_cfg hc = { 1920, 1080, 51, 1, 1, 1, 1, 1, 1 };   /* as venc.c */
	unsigned hl = h264_sps_pps(hdr_buf, &hc);
	bytes_eq("SPS+PPS as venc.c writes it = h264hdr.py", v_hdr_venc, sizeof v_hdr_venc,
	         hdr_buf, hl);
	static const uint32_t pts_hi[] = V_VIDEO_AU_PTS_HI;
	au_n = au_h = au_rel = 0;
	for (unsigned k = 0; k < V_VIDEO_AUS; k++) {
		unsigned idr = v_video_au[k][0], n = v_video_au[k][1];
		uint8_t *d = nal_buf[k];
		d[0] = d[1] = d[2] = 0;
		d[3] = 1;
		d[4] = idr ? 0x65 : 0x41;
		for (unsigned i = 0; i < n - 5; i++)
			d[5 + i] = (uint8_t)(((i * 7 + k) & 0xFF) | 1);
		struct vid_au *a = &aus[au_n++];
		memset(a, 0, sizeof *a);
		a->pts = (uint64_t)pts_hi[k] << 32 | v_video_au[k][2];
		a->idr = (uint8_t)idr;
		a->hdr = idr ? hdr_buf : 0;
		a->hdr_len = idr ? hl : 0;
		a->p[0] = d;
		a->n[0] = n;
		if (k == 1 || k == 5) {         /* the ring wraps inside these */
			a->n[0] = 77;
			a->p[1] = d + 77;
			a->n[1] = n - 77;
		}
	}
	mux_init(&m, &no_audio, 20000000, 500, 0);
	mux_set_video(&m, &vs, 0);
	static uint8_t vid[sizeof v_video_ts + 188];
	unsigned nv = 0, rai = 0, pmt_video = 0;
	uint8_t d[TS_DGRAM];
	for (int i = 0; i < 40; i++) {
		mux_datagram(&m, d);
		for (unsigned j = 0; j < TS_PER_DGRAM; j++) {
			const uint8_t *q = d + 188 * j;
			if (pid_of(q) == PID_PMT && q[5 + 12] == STREAM_TYPE_H264)
				pmt_video++;
			if (pid_of(q) != PID_VIDEO)
				continue;
			if ((q[3] & 0x20) && q[4] && (q[5] & 0x40))
				rai++;
			if (nv + 188 <= sizeof vid)
				memcpy(vid + nv, q, 188);
			nv += 188;
		}
	}
	bytes_eq("video TS packets (7 AUs, 2 IDRs, wrapped spans, 1/2-byte stuffing) = model",
	         v_video_ts, sizeof v_video_ts, vid, nv);
	EQU("all AUs released", V_VIDEO_AUS, au_rel);
	EQU("v_aus", V_VIDEO_AUS, m.c.v_aus);
	EQU("v_idrs", 2, m.c.v_idrs);
	EQU("random_access_indicator on the IDRs only", 2, rai);
	CHECK("PMT lists the H.264 stream", pmt_video > 0);
	/* the AUs' PTS are far from this clock: some count as late, by design of the test */

	/* timing: an AU captured 100 ms ago (PTS = now - 100 ms) with the PCR 500 ms behind the
	 * clock reaches the decoder ~400 ms before its PTS */
	mux_init(&m, &no_audio, 20000000, 500, 123456);
	mux_set_video(&m, &vs, 0);
	au_n = au_h = au_rel = 0;
	struct vid_au *a = &aus[au_n++];
	memset(a, 0, sizeof *a);
	a->pts = (mux_next_time(&m) - 100 * 90) & PTS_MASK;
	a->p[0] = nal_buf[5];
	a->n[0] = 5000;
	uint32_t late0 = m.c.v_late;
	for (int i = 0; i < 10; i++)
		mux_datagram(&m, d);
	EQU("AU in time: not late", late0, m.c.v_late);
	CHECK("lead PTS - PCR at the AU's last packet: 400 ms minus the packet time",
	      m.c.v_min_lead90 > 390 * 90 && m.c.v_min_lead90 <= 400 * 90);

	/* VBR: no audio, no video -> the datagrams hold PSI/PCR and few nulls; with a big AU
	 * waiting no nulls at all */
	mux_init(&m, &no_audio, 4000000, 500, 0);
	mux_set_video(&m, &vs, 1);
	au_n = au_h = au_rel = 0;
	uint64_t nulls = 0;
	for (int i = 0; i < 200; i++) {
		mux_datagram(&m, d);
		for (unsigned j = 0; j < TS_PER_DGRAM; j++)
			nulls += pid_of(d + 188 * j) == PID_NULL;
	}
	CHECK("VBR drops null packets", m.c.null_dropped > 0);
	EQU("VBR: null_pkts counts the nulls sent", nulls, m.c.null_pkts);
	/* in 200 datagrams of nominal 4 Mb/s (526 ms) without content, the 10 ms span rule
	 * still sends some nulls; check that most were dropped */
	printf("  VBR without content: %llu nulls dropped, %llu sent\n",
	       (unsigned long long)m.c.null_dropped, (unsigned long long)nulls);
	CHECK("VBR: most nulls dropped (the rest keep datagrams within 10 ms)",
	      m.c.null_dropped > 3 * nulls);
	EQU("VBR: packets sent", 200u * TS_PER_DGRAM, m.c.pkts);
	for (unsigned k = 0; k < 4; k++) {
		a = &aus[au_n++];
		memset(a, 0, sizeof *a);
		a->pts = mux_next_time(&m);
		a->p[0] = nal_buf[5];
		a->n[0] = 5000;
	}
	uint64_t nd = m.c.null_dropped;
	nulls = 0;
	for (int i = 0; i < 10; i++) {
		mux_datagram(&m, d);
		for (unsigned j = 0; j < TS_PER_DGRAM; j++)
			nulls += pid_of(d + 188 * j) == PID_NULL;
	}
	EQU("VBR with video waiting: no nulls", 0, nulls);
	EQU("VBR with video waiting: none dropped either", nd, m.c.null_dropped);
}

/* ---- rate control ---- */

/* synthetic encoder: bits = k * 2^(-qp / 5) for P, ratio x that for an IDR */
static uint32_t syn_bits(double k, double ratio, int idr, unsigned qp)
{
	double b = k * pow(2.0, -(double)qp / 5.0) * (idr ? ratio : 1.0);
	return b > 4e9 ? 4000000000u : (uint32_t)b;
}

struct rc_run {
	double rate;          /* ES b/s over the last frames */
	uint32_t max_i, max_fill, overflow, capped;
	unsigned qp_lo, qp_hi, qp_last;
	uint64_t pad;
};

static void rc_run(struct rc_run *o, const struct rc_cfg *c, double k, double ratio,
                   unsigned frames, unsigned lag)
{
	static struct rc r;
	rc_init(&r, c);
	unsigned qps[8];
	unsigned N = c->idr_interval;
	for (unsigned i = 0; i < lag; i++)
		qps[i] = rc_next_qp(&r, i % N == 0, i % N);
	uint64_t bits_tail = 0;
	unsigned tail = frames / 2;
	memset(o, 0, sizeof *o);
	o->qp_lo = 99;
	for (unsigned n = 0; n < frames; n++) {
		unsigned qp = qps[n % 8];
		int idr = n % N == 0;
		uint32_t b = syn_bits(k, ratio, idr, qp);
		rc_update(&r, idr, qp, b, 3000);
		unsigned f = n + lag;
		qps[f % 8] = rc_next_qp(&r, f % N == 0, f % N);
		if (n >= frames - tail) {
			bits_tail += b;
			if (qp < o->qp_lo)
				o->qp_lo = qp;
			if (qp > o->qp_hi)
				o->qp_hi = qp;
			if (idr && b > o->max_i)
				o->max_i = b;
		}
		o->qp_last = qp;
	}
	o->rate = (double)bits_tail * 30.0 / tail;
	o->max_fill = r.st.max_fill;
	o->overflow = r.st.overflow;
	o->capped = r.st.capped;
	o->pad = r.st.pad_bits;
}

static void rc_tests(void)
{
	/* fixed point */
	double worst = 0, worst_e = 0;
	for (uint64_t x = 1; x < (1ull << 40); x = x * 3 / 2 + 1) {
		double e = fabs(rc_log2_q8(x) - 256.0 * log2((double)x));
		if (e > worst)
			worst = e;
	}
	for (int32_t l = 0; l < 36 * 256; l += 37) {
		double want = pow(2.0, l / 256.0);
		double e = fabs((double)rc_exp2_q8(l) - want) / want;
		if (want > 4096 && e > worst_e)
			worst_e = e;
	}
	CHECK("log2_q8 within 1/256", worst <= 1.0);
	CHECK("exp2_q8 within 0.2 %", worst_e <= 0.002);

	/* CBR at 20 Mb/s, IDR 10, frames ~ k 2^(-qp/5), IDR 3x P: the controller settles near the
	 * budget (rate within 3 %, QP steady), no overflow, with 1 and 2 frames in flight */
	/* (40 Mb/s: the scene-cut guard, tested below, stays at QP ~11, out of the way) */
	struct rc_cfg c = { 40000000, RC_CBR, 0, 51, 10, 40000000u * 4 / 10, 16, 8160 };
	struct rc_run o;
	double k = 1333333.0 * pow(2.0, 26.0 / 5.0);  /* P = budget at QP 26 */
	for (unsigned lag = 1; lag <= 2; lag++) {
		rc_run(&o, &c, k, 3.0, 600, lag);
		char w[80];
		snprintf(w, sizeof w, "CBR lag %u: rate %.4f of the target", lag, o.rate / 40e6);
		CHECK(w, fabs(o.rate / 40e6 - 1.0) < 0.03);
		snprintf(w, sizeof w, "CBR lag %u: QP steady (%u..%u)", lag, o.qp_lo, o.qp_hi);
		CHECK(w, o.qp_hi - o.qp_lo <= 3);
		EQU("CBR: no overflow", 0, o.overflow);
	}
	/* floor: easy content at qp_min 30 -> QP 30, the rest is padding */
	c.qp_min = 30;
	rc_run(&o, &c, k / 64, 3.0, 300, 2);
	EQU("floor: QP stays at qp_min", 30, o.qp_hi);
	CHECK("floor: padding", o.pad > 0 && o.rate < 40e6 * 0.5);
	/* ceiling: hard content at qp_max 30 -> QP 30 and over budget, buffer protection may
	 * raise it past qp_max */
	c.qp_min = 0;
	c.qp_max = 30;
	rc_run(&o, &c, k * 64, 3.0, 300, 2);
	CHECK("ceiling: QP >= qp_max", o.qp_lo >= 30);
	/* frame cap: IDR 12x P, all P at the converged QP -> the IDR's QP is raised towards the
	 * 4x cap, but by at most RC_QP_STEP over the P frame before it (the cap shapes the rate,
	 * it does not override the step limit): 5.7x at one QP for all -> 4.55x at P + 4 */
	c.qp_max = 51;
	rc_run(&o, &c, k, 12.0, 600, 2);
	char w[96];
	snprintf(w, sizeof w, "cap: largest IDR %.2f x budget (cap 4x, within the step)",
	         o.max_i / 1333333.0);
	CHECK(w, o.max_i <= 1333333u * 5u);
	snprintf(w, sizeof w, "cap: QP %u..%u within RC_QP_STEP", o.qp_lo, o.qp_hi);
	CHECK(w, o.qp_hi - o.qp_lo <= RC_QP_STEP);
	CHECK("cap: counted", o.capped > 0);
	/* all intra */
	c.idr_interval = 1;
	rc_run(&o, &c, k, 3.0, 300, 2);
	CHECK("all-intra: rate within 3 %", fabs(o.rate / 40e6 - 1.0) < 0.03);
	/* VBR: same steady state for hard content (cap), floor for easy content */
	c.idr_interval = 10;
	c.mode = RC_VBR;
	rc_run(&o, &c, k, 3.0, 600, 2);
	CHECK("VBR: hard content held at the cap (rate within 3 %)", fabs(o.rate / 40e6 - 1.0) < 0.03);
	EQU("VBR: no overflow", 0, o.overflow);
	c.qp_min = 20;
	rc_run(&o, &c, k / 64, 3.0, 300, 2);
	EQU("VBR: easy content at the quality floor", 20, o.qp_hi);
	/* scene-cut guard: 1080p (8160 MBs) at 20 Mb/s, 400 ms buffer: easy content is held at
	 * the QP where a worst-case frame (3600 bits/MB at QP 0, /2 per 12 QP) fits the buffer */
	c.mode = RC_CBR;
	c.qp_min = 0;
	c.bitrate = 20000000;
	c.buf_bits = 8000000;
	rc_run(&o, &c, k / 256, 3.0, 300, 2);
	double qg = 12.0 * log2(8160.0 * 3600 / 8e6);
	snprintf(w, sizeof w, "guard: easy content at QP %u..%u (guard ~%.1f)", o.qp_lo, o.qp_hi, qg);
	CHECK(w, o.qp_lo >= (unsigned)qg && o.qp_hi <= (unsigned)qg + 2);
}

/* ---- venc on a scripted HAL ---- */
#define RING 65536u
static uint8_t ring[RING];
static struct venc_frame hq[8];
static unsigned hq_n, hq_h;
static uint64_t released;
static unsigned next_qp, next_force, n_set, busy;

static int h_get(void *ctx, struct venc_frame *f)
{
	(void)ctx;
	if (hq_h == hq_n)
		return 0;
	*f = hq[hq_h];
	return 1;
}
static void h_pop(void *ctx) { (void)ctx; hq_h++; }
static const uint8_t *h_data(void *ctx, uint32_t off) { (void)ctx; return ring + off; }
static void h_release(void *ctx, uint32_t b) { (void)ctx; released += b; }
static void h_set(void *ctx, unsigned qp, int f) { (void)ctx; next_qp = qp; next_force = f; n_set++; }
static int h_busy(void *ctx) { (void)ctx; return (int)busy; }

static void venc_tests(void)
{
	static struct venc v;
	static const struct venc_hal hal = { 0, h_get, h_pop, h_data, h_release, h_set, h_busy, RING };
	struct venc_cfg c = { 20000000, RC_CBR, 10, 51, 10, 1, 1920, 1080, 500 };
	hq_n = hq_h = 0;
	released = 0;
	n_set = 0;
	venc_start(&v, &hal, &c);
	EQU("start: first QP written with force IDR", 1, n_set);
	EQU("start: force IDR", 1, next_force);
	struct venc_plan pl;
	venc_plan(&c, &pl);
	EQU("plan: buffer = 400 ms of 20 Mb/s", 8000000, pl.buf_bits);
	CHECK("plan: TS rate = video + 3.4 % + audio",
	      pl.ts_rate > 20000000u + 3400000u && pl.ts_rate < 20700000u + 3500000u);
	/* IDR wrapping at the ring end, a P, an aborted frame, a P */
	uint32_t off = RING - 4096, len0 = 6000;
	hq[hq_n++] = (struct venc_frame){ off, len0, 1000, 1, 30, 0, 0, 0, 0, len0 * 8, 0, 0 };
	off = (off + ((len0 + 7) & ~7u)) % RING;
	hq[hq_n++] = (struct venc_frame){ off, 1001, 4000, 0, 31, 1, 0, 0, 0, 8008, 0, 0 };
	off = (off + 1008) % RING;
	hq[hq_n++] = (struct venc_frame){ off, 40, 7000, 0, 31, 2, 1, 0, 0, 0, 0, 0 };
	off = (off + 40) % RING;
	hq[hq_n++] = (struct venc_frame){ off, 333, 10000, 0, 32, 3, 0, 0, 2, 2664, 0, 0 };
	busy = 1;
	venc_poll(&v);
	EQU("all index entries taken", 4, hq_h);
	EQU("one QP written per poll (4 entries in one poll, after the first QP)", 2, n_set);
	EQU("frames counted (not the aborted one)", 3, v.c.frames);
	EQU("aborted frames counted", 1, v.c.err_frames);
	EQU("input drops counted", 2, v.c.dropped_in);
	struct vid_au a;
	CHECK("AU 0", venc_get(&v, &a));
	EQU("AU 0 IDR", 1, a.idr);
	EQU("AU 0 has SPS+PPS", v.hdr_len, a.hdr_len);
	CHECK("AU 0 SPS bytes", a.hdr && a.hdr[4] == 0x67);
	bytes_eq("venc SPS+PPS (chroma type 1) = h264hdr.py", v_hdr_venc, sizeof v_hdr_venc,
	         v.hdr_bytes, v.hdr_len);
	EQU("AU 0 wraps: first span", 4096, a.n[0]);
	EQU("AU 0 wraps: second span", len0 - 4096, a.n[1]);
	CHECK("AU 0 spans point into the ring", a.p[0] == ring + RING - 4096 && a.p[1] == ring);
	EQU("nothing released while the mux holds it", 0, released);
	venc_release(&v);
	EQU("AU 0 released (rounded to 8)", 6000, released);
	CHECK("AU 1", venc_get(&v, &a));
	EQU("AU 1 P: no SPS/PPS", 0, a.hdr_len);
	EQU("AU 1 one span", 1001, a.n[0]);
	EQU("AU 1 PTS", 4000, a.pts);
	venc_release(&v);
	CHECK("AU 3 (the aborted one is skipped)", venc_get(&v, &a));
	EQU("aborted frame's bytes released in order", 6000 + 1008 + 40, released);
	EQU("AU 3 PTS", 10000, a.pts);
	venc_release(&v);
	EQU("all released", 6000 + 1008 + 40 + 336, released);
	CHECK("queue empty", !venc_get(&v, &a));
	char st[600];
	unsigned n = venc_status(&v, st, sizeof st);
	CHECK("status text", n > 50 && strstr(st, "v_frames=3 v_idrs=1 v_err=1 v_dropped_in=2"));
}

void video_tests(void)
{
	hdr_tests();
	mux_video_tests();
	rc_tests();
	venc_tests();
}
