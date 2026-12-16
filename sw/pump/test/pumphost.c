/* Host build of pump's stream side (make pump-test): the same ctrl.c, tss.c (mux, rtx),
 * capture.c (synthetic source), synth.c, s302m.c, ts.c and, for mode A, venc.c, rc.c and
 * h264hdr.c as on the board, with sockets instead of the GEM, the host clock instead of
 * the global timer, and a model of the PL encoder (hostenc below) behind struct venc_hal.
 *
 *   pumphost file OUT.ts [--seconds S] [--fs HZ] [--rate BPS] [--delay MS] [--start90 T]
 *                [mode A options]
 *       Simulated clock, as fast as possible: the TS of S seconds of a stream (ts format).
 *       --start90 starts the 90 kHz clock at T (e.g. 8589000000 to cross the 33-bit wrap).
 *       OUT.ts "-": no file (rate-control simulation only).
 *       --mute A-B[,C-D...] the synthetic source sends no audio from A to B seconds after the
 *                           start (an HDMI source without audio; B may be past the end)
 *       --silence on|off    the mux's silence when the source has no audio (default: on in
 *                           mode A, as pump on the board; off for audio only)
 *   Mode A options (video + audio; --rate is then derived from --bitrate):
 *       --video ES.264      the encoder's output: Annex B slice NALs, one per frame (e.g.
 *                           sim/h264/verilator/tb_core's out.264), looped
 *       --trace TRACE.txt --scenario clip:s,clip:s,...
 *                           frame sizes from a bit-count trace (test/rc_trace.py) at the QP
 *                           the rate control chose: closed-loop rate-control simulation
 *                           (filler bytes, not decodable)
 *       --width W --height H (1920x1080) --bitrate BPS (240000000) --rc cbr|vbr
 *       --qp-min Q --qp-max Q (10, 51) --idr N (10) --range full|limited --enc-pct P (80:
 *       encode time per frame, % of the frame period) --fps 30 --frame-log FILE (per frame:
 *       n idr qp bits rate-control fill, the fill as of the frame before) --check-cbr TOL
 *       (exit 1 unless every scenario segment not padded averages within TOL % of the
 *       target, its 1 s windows within 2 TOL %, and no AU is late, no overflow, no drops)
 *       --check-qp-jumps N (exit 1 if the QP of any coded frame differs from the one before
 *       it by more than N, an IDR vs the P frames on either side included; not counted: the
 *       first IDR period (at least 10 frames) after the start and after a scene cut of the
 *       --scenario, where the timing guarantees may override the step limit)
 *       Prints "rcsim:" lines: rate per 1 s window vs the target, padding, buffer, QPs.
 *   pumphost udp [--ctrl-port 15000] [--bind 127.0.0.1] [--loss P] [--nack-loss P]
 *                [--seed N] [--once]
 *       Real time: the control protocol on UDP ctrl-port; `start` streams to the sender's
 *       IP at the given port, exactly as the board does (both formats). --loss drops that
 *       fraction of outgoing stream datagrams (first sends and re-sends alike), --nack-loss
 *       of incoming nack requests (no reply either). --once exits when the first stream
 *       stops (stop command or keepalive timeout) and prints its counters.
 */
#define _POSIX_C_SOURCE 200809L
#include "capture.h"
#include "ctrl.h"
#include "netmem.h"
#include "tss.h"
#include "venc.h"
#undef IPPROTO_ICMP      /* inet.h's; the system's come next */
#undef IPPROTO_UDP
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define NSLOTS 49152u
#define GUARD  1024u
#define RING   (1u << 20)

static uint8_t *slots;
static uint8_t ring[RING] __attribute__((aligned(64)));
static uint64_t sim90;
static int sim;
static FILE *out;
static int sock = -1;
static struct sockaddr_in dst;
static double loss, nack_loss;
static uint32_t rng = 0x9E3779B9u;
static uint64_t sent, dropped, sent_retx;
static struct tss ts;
static int active;
static const char *mute_spec;
static int silence_opt = -1;            /* -1: as pump (on in mode A) */

/* --mute: whole seconds or fractions, "A-B,C-D" */
static int set_mute(uint32_t fs)
{
	const char *p = mute_spec;
	while (p && *p) {
		char *e;
		double a = strtod(p, &e), b;
		if (*e != '-')
			return -1;
		b = strtod(e + 1, &e);
		if (b <= a || synth_mute(&cap_synth, (uint64_t)(a * fs), (uint64_t)(b * fs)))
			return -1;
		p = *e == ',' ? e + 1 : e;
		if (*e && *e != ',')
			return -1;
	}
	return 0;
}
static uint32_t ts_rate_used;

/* ---- hostenc: a model of the PL encoder behind struct venc_hal ----
 * Frame n is captured at PTS t0 + n * period and complete one period later; the encoder
 * starts it then (or when the previous frame is done), latching the QP and the IDR decision
 * (IDR interval, force IDR), and finishes enc_pct % of a period later; if two newer frames
 * are complete meanwhile, the oldest waiting one is dropped (two input buffers). The slice
 * NAL goes into a ring (8-byte aligned, wrapping, stalls while full) and an index entry is
 * pushed. Content: a NAL file (sizes and types as in the file) or a trace (sizes from the
 * trace at the latched QP and type, filler bytes). */
#define HRING (16u << 20)
#define HIDX 32u
#define TR_QP 52
#define TR_CLIPS 8
#define TR_FR 24
#define SCN_MAX 16

struct tclip {
	char name[24];
	unsigned ni, np;
	uint32_t i[TR_FR][TR_QP], p[TR_FR][TR_QP];
};

static struct hostenc {
	int on, trace;
	/* NAL file */
	uint8_t *file;
	unsigned nf;
	uint32_t fo[4096], fl[4096];
	uint8_t fidr[4096];
	/* trace */
	struct tclip clip[TR_CLIPS];
	unsigned nclip;
	unsigned scn_clip[SCN_MAX];
	uint32_t scn_end[SCN_MAX];        /* frame index where each scenario segment ends */
	unsigned nscn;
	unsigned seg_start, n_idr_in_seg;
	/* PL model */
	uint8_t *ring;
	uint32_t wr, rd;                  /* free-running counts */
	uint64_t t0;
	uint32_t period, enc_ticks;
	unsigned idr_interval;
	unsigned n;                       /* next frame to start */
	int encoding;
	uint64_t enc_end, start_t;
	unsigned cur_n, cur_qp, cur_idr;
	unsigned since_idr, frame_num, idr_pic_id;
	unsigned next_qp, force_idr;
	unsigned dropped_pending;
	struct venc_frame idx[HIDX];
	unsigned ih, it;
	uint32_t ring_stalls, dropped;
	/* stats: bits per second of PTS */
	uint64_t win_bits[4096];
	unsigned nwin;
	uint32_t max_i_bits, sum_p_bits_n;
	uint64_t sum_p_bits;
	unsigned qp_hist[52];
	FILE *log;                        /* --frame-log: n idr qp bits rc_fill per frame */
	uint32_t floor_frames[SCN_MAX];   /* frames at qp_min or padded, per scenario segment */
	uint64_t last_pad;
	unsigned qp_min;
	double check_tol;                 /* --check-cbr: tolerance in % (0 = no check) */
	int check_jump;                   /* --check-qp-jumps: max |dQP| allowed (-1 = no check) */
	unsigned prev_qp, prev_idr;       /* QP steps between consecutive coded frames */
	unsigned max_dqp, max_dqp_cut, max_idr_dqp, n_idr_dqp, n_hiqp, n_jumps;
	int sum_idr_dqp;
} he;
static struct venc venc;

static uint32_t trace_bytes(unsigned n, int idr, unsigned qp)
{
	unsigned s = 0;
	while (s + 1 < he.nscn && n >= he.scn_end[s])
		s++;
	unsigned seg0 = s ? he.scn_end[s - 1] : 0;
	const struct tclip *c = &he.clip[he.scn_clip[s]];
	if (seg0 != he.seg_start) {
		he.seg_start = seg0;
		he.n_idr_in_seg = 0;
	}
	if (idr)
		return c->i[he.n_idr_in_seg++ % c->ni][qp];
	return c->p[(n - seg0) % c->np][qp];
}

static int he_get(void *ctx, struct venc_frame *f)
{
	(void)ctx;
	if (he.ih == he.it)
		return 0;
	*f = he.idx[he.ih % HIDX];
	return 1;
}
static void he_pop(void *ctx) { (void)ctx; if (he.ih != he.it) he.ih++; }
static const uint8_t *he_data(void *ctx, uint32_t off) { (void)ctx; return he.ring + off; }
static void he_release(void *ctx, uint32_t b) { (void)ctx; he.rd += b; }
static void he_set(void *ctx, unsigned qp, int f)
{
	(void)ctx;
	he.next_qp = qp;
	if (f)
		he.force_idr = 1;
}
static int he_busy(void *ctx) { (void)ctx; return he.encoding; }
static const struct venc_hal he_hal = { 0, he_get, he_pop, he_data, he_release, he_set,
                                        he_busy, HRING };

static void he_reset(uint64_t t0, unsigned idr_interval, unsigned fps, unsigned enc_pct)
{
	he.t0 = t0;
	he.period = 90000u / fps;
	he.enc_ticks = he.period * enc_pct / 100u;
	he.idr_interval = idr_interval ? idr_interval : 1;
	he.n = 0;
	he.encoding = 0;
	he.wr = he.rd = 0;
	he.ih = he.it = 0;
	he.since_idr = 0;
	he.idr_pic_id = 0;
	he.force_idr = 1;
	he.seg_start = 0;
	he.n_idr_in_seg = 0;
	he.ring_stalls = he.dropped = 0;
	he.dropped_pending = 0;
	memset(he.win_bits, 0, sizeof he.win_bits);
	he.nwin = 0;
	he.max_i_bits = 0;
	he.sum_p_bits = 0;
	he.sum_p_bits_n = 0;
	memset(he.qp_hist, 0, sizeof he.qp_hist);
	memset(he.floor_frames, 0, sizeof he.floor_frames);
	he.prev_qp = 0xFF;
	he.max_dqp = he.max_dqp_cut = he.max_idr_dqp = he.n_idr_dqp = he.n_hiqp = he.n_jumps = 0;
	he.sum_idr_dqp = 0;
}

static void he_poll(uint64_t now)
{
	for (;;) {
		if (!he.encoding) {
			uint64_t ready = he.t0 + (uint64_t)(he.n + 1) * he.period;   /* frame n complete */
			if (now < ready)
				return;
			/* both input buffers full: drop the oldest waiting frame */
			while (now >= he.t0 + (uint64_t)(he.n + 3) * he.period) {
				he.n++;
				he.dropped++;
				he.dropped_pending++;
			}
			he.encoding = 1;
			he.start_t = now > ready ? now : ready;
			he.enc_end = he.start_t + he.enc_ticks;
			he.cur_n = he.n;
			he.cur_qp = he.next_qp;
			if (he.trace) {
				he.cur_idr = he.force_idr || he.since_idr % he.idr_interval == 0;
			} else {
				he.cur_idr = he.fidr[he.n % he.nf];
			}
			if (he.cur_idr) {
				he.since_idr = 0;
				he.force_idr = 0;
			}
			he.since_idr++;
		}
		if (now < he.enc_end)
			return;
		uint32_t len;
		const uint8_t *src = 0;
		if (he.trace) {
			len = trace_bytes(he.cur_n, he.cur_idr, he.cur_qp);
			if (len < 8)
				len = 8;
		} else {
			unsigned k = he.cur_n % he.nf;
			len = he.fl[k];
			src = he.file + he.fo[k];
		}
		uint32_t need = (len + 7u) & ~7u;
		if (he.it - he.ih >= HIDX || he.wr - he.rd + need > HRING) {
			he.ring_stalls++;          /* the core stalls until the PS releases */
			return;
		}
		uint32_t off = he.wr & (HRING - 1u);
		for (uint32_t i = 0; i < len; i++) {
			uint8_t b;
			if (src)
				b = src[i];
			else
				b = i < 3 ? 0 : i == 3 ? 1 : i == 4 ? (he.cur_idr ? 0x65 : 0x41) : 0x5A;
			he.ring[(off + i) & (HRING - 1u)] = b;
		}
		he.wr += need;
		uint64_t pts = (he.t0 + (uint64_t)he.cur_n * he.period) & PTS_MASK;
		struct venc_frame f = { off, len, pts, (uint8_t)he.cur_idr, (uint8_t)he.cur_qp,
		                        (uint8_t)(he.frame_num & 15), 0, (uint16_t)he.idr_pic_id,
		                        (uint16_t)he.dropped_pending, len * 8u, 0, 0 };
		if (he.cur_idr) {
			f.frame_num = 0;
			f.idr_pic_id = (uint16_t)he.idr_pic_id++;
			he.frame_num = 0;
		}
		he.frame_num++;
		he.dropped_pending = 0;
		he.idx[he.it++ % HIDX] = f;
		unsigned w = (unsigned)((uint64_t)he.cur_n * he.period / 90000u);
		if (w < 4096) {
			he.win_bits[w] += len * 8u;
			if (w + 1 > he.nwin)
				he.nwin = w + 1;
		}
		if (he.cur_idr) {
			if (len * 8u > he.max_i_bits)
				he.max_i_bits = len * 8u;
		} else {
			he.sum_p_bits += len * 8u;
			he.sum_p_bits_n++;
		}
		he.qp_hist[he.cur_qp < 52 ? he.cur_qp : 51]++;
		if (he.prev_qp <= 51) {
			int d = (int)he.cur_qp - (int)he.prev_qp;
			unsigned ad = (unsigned)(d < 0 ? -d : d);
			/* the start and a scene cut in the trace (a segment boundary): their first IDR
			 * period (at least 10 frames) is not normal operation (the model knows nothing / the wrong content,
			 * and the guard and the buffer room may override the step limit there to keep
			 * the stream in time) */
			unsigned sg = 0;
			while (sg + 1 < he.nscn && he.cur_n >= he.scn_end[sg])
				sg++;
			unsigned seg0 = sg ? he.scn_end[sg - 1] : 0;
			int at_cut = he.cur_n - seg0 < (he.idr_interval > 10 ? he.idr_interval : 10u);
			if (he.check_jump >= 0 && ad > (unsigned)he.check_jump)
				he.n_jumps += !at_cut;
			if (at_cut && ad > he.max_dqp_cut)
				he.max_dqp_cut = ad;
			else if (!at_cut && ad > he.max_dqp)
				he.max_dqp = ad;
			if (he.cur_idr && !he.prev_idr) {       /* IDR vs the P frame before it */
				if (ad > he.max_idr_dqp)
					he.max_idr_dqp = ad;
				he.sum_idr_dqp += d;
				he.n_idr_dqp++;
			}
		}
		he.prev_qp = he.cur_qp;
		he.prev_idr = he.cur_idr;
		he.n_hiqp += he.cur_qp >= 45;
		/* a frame at qp_min, or one after which the rate control padded (the content
		 * cannot fill the budget at the QPs allowed: floor or scene-cut guard) */
		if (he.trace && (he.cur_qp <= he.qp_min || venc.rc.st.pad_bits != he.last_pad)) {
			unsigned sg = 0;
			while (sg + 1 < he.nscn && he.cur_n >= he.scn_end[sg])
				sg++;
			he.floor_frames[sg]++;
		}
		he.last_pad = venc.rc.st.pad_bits;
		if (he.log)
			fprintf(he.log, "%u %u %u %u %lld\n", he.cur_n, he.cur_idr, he.cur_qp, len * 8u,
			        (long long)venc.rc.fill);
		he.encoding = 0;
		he.n++;
	}
}

static int load_video(const char *path)
{
	FILE *f = fopen(path, "rb");
	if (!f) {
		perror(path);
		return -1;
	}
	fseek(f, 0, SEEK_END);
	long n = ftell(f);
	fseek(f, 0, SEEK_SET);
	he.file = malloc((size_t)n);
	if (fread(he.file, 1, (size_t)n, f) != (size_t)n) {
		fclose(f);
		return -1;
	}
	fclose(f);
	/* frames = NALs of type 1 or 5 (start codes 00 00 00 01 / 00 00 01) */
	long st = -1;
	for (long i = 0; i + 3 <= n; i++) {
		int sc = (i + 4 <= n && !he.file[i] && !he.file[i + 1] && !he.file[i + 2] &&
		          he.file[i + 3] == 1);
		if (sc || i + 3 == n) {
			long end = sc ? i : n;
			if (st >= 0 && he.nf < 4096) {
				unsigned t = he.file[st + 4] & 0x1F;
				if (t == 1 || t == 5) {
					he.fo[he.nf] = (uint32_t)st;
					he.fl[he.nf] = (uint32_t)(end - st);
					he.fidr[he.nf] = t == 5;
					he.nf++;
				}
			}
			if (sc) {
				st = i;
				i += 3;
			}
		}
	}
	if (!he.nf || !he.fidr[0]) {
		fprintf(stderr, "%s: no slice NALs, or the first is not an IDR\n", path);
		return -1;
	}
	return 0;
}

static int load_trace(const char *path, const char *scenario, unsigned fps)
{
	FILE *f = fopen(path, "r");
	if (!f) {
		perror(path);
		return -1;
	}
	char line[2048];
	while (fgets(line, sizeof line, f)) {
		char name[24], t;
		unsigned k;
		int used;
		if (line[0] == '#' || sscanf(line, "%23s %c %u%n", name, &t, &k, &used) != 3)
			continue;
		unsigned c;
		for (c = 0; c < he.nclip && strcmp(he.clip[c].name, name); c++)
			;
		if (c == he.nclip) {
			if (he.nclip == TR_CLIPS)
				continue;
			snprintf(he.clip[he.nclip++].name, sizeof he.clip[0].name, "%s", name);
		}
		struct tclip *cl = &he.clip[c];
		uint32_t *row = t == 'I' ? (cl->ni < TR_FR ? cl->i[cl->ni++] : 0)
		                         : (cl->np < TR_FR ? cl->p[cl->np++] : 0);
		const char *s = line + used;
		for (int q = 0; row && q < TR_QP; q++) {
			char *e;
			row[q] = (uint32_t)strtoul(s, &e, 10);
			s = e;
		}
	}
	fclose(f);
	/* scenario: clip:seconds,... */
	const char *s = scenario;
	uint32_t end = 0;
	while (*s && he.nscn < SCN_MAX) {
		char name[24];
		double sec;
		int used;
		if (sscanf(s, "%23[^:]:%lf%n", name, &sec, &used) != 2)
			break;
		unsigned c;
		for (c = 0; c < he.nclip && strcmp(he.clip[c].name, name); c++)
			;
		if (c == he.nclip || !he.clip[c].ni || !he.clip[c].np) {
			fprintf(stderr, "scenario: clip %s not in the trace\n", name);
			return -1;
		}
		end += (uint32_t)(sec * fps + 0.5);
		he.scn_clip[he.nscn] = c;
		he.scn_end[he.nscn++] = end;
		s += used;
		if (*s == ',')
			s++;
	}
	if (!he.nscn) {
		fprintf(stderr, "scenario: nothing usable in \"%s\"\n", scenario);
		return -1;
	}
	he.trace = 1;
	return 0;
}

static const struct mux_vsrc vsrc = { &venc, venc_get, venc_release };

/* mode A on top of a started tss: encoder model, venc, video in the mux */
static void mode_a_start(const struct ctrl_cfg *c, uint32_t delay_ms, uint16_t w, uint16_t h,
                         unsigned fps, unsigned enc_pct, uint64_t t0)
{
	he_reset(t0, c->idr, fps, enc_pct);
	he.qp_min = c->qp_min;
	struct venc_cfg vc = { c->bitrate, c->rc, c->qp_min, c->qp_max, c->idr, c->full_range, w, h,
	                       delay_ms };
	venc_start(&venc, &he_hal, &vc);
	mux_set_video(&ts.mux, &vsrc, c->rc == CFG_RC_VBR);
}

static double dabs(double x) { return x < 0 ? -x : x; }

/* rate statistics of a mode A run; returns 1 if --check-cbr failed */
static int rc_report(const struct ctrl_cfg *c, unsigned fps)
{
	const struct rc_stats *st = &venc.rc.st;
	const struct mux_counters *m = &ts.mux.c;
	double lo = 1e18, hi = 0, sum = 0;
	unsigned nw = 0;
	for (unsigned i = 1; i + 1 < he.nwin; i++) {      /* whole seconds after the first */
		double r = (double)he.win_bits[i];
		lo = r < lo ? r : lo;
		hi = r > hi ? r : hi;
		sum += r;
		nw++;
	}
	double tot = (double)st->bits * fps / (st->frames ? st->frames : 1);
	unsigned qlo = 99, qhi = 0;
	double qs = 0;
	unsigned qn = 0;
	for (unsigned q = 0; q < 52; q++)
		if (he.qp_hist[q]) {
			qlo = q < qlo ? q : qlo;
			qhi = q;
			qs += (double)q * he.qp_hist[q];
			qn += he.qp_hist[q];
		}
	double meanp = he.sum_p_bits_n ? (double)he.sum_p_bits / he.sum_p_bits_n : 0;
	int bad = 0;
	double budget = (double)c->bitrate / fps;
	fprintf(stderr, "rcsim: target %.3f Mb/s %s, IDR %u, QP %u-%u: %u frames, video %.3f Mb/s "
	        "(%.2f %% of target), padding %.2f %% of the budget\n",
	        c->bitrate / 1e6, c->rc == CFG_RC_VBR ? "vbr" : "cbr", c->idr, c->qp_min, c->qp_max,
	        (unsigned)st->frames, tot / 1e6, 100.0 * tot / c->bitrate,
	        100.0 * (double)st->pad_bits / (budget * (st->frames ? st->frames : 1)));
	if (nw)
		fprintf(stderr, "rcsim: 1 s windows (%u, after the first): min %.2f %%, max %.2f %%, "
		        "mean %.2f %% of target\n", nw, 100.0 * lo / c->bitrate, 100.0 * hi / c->bitrate,
		        100.0 * sum / nw / c->bitrate);
	fprintf(stderr, "rcsim: QP %u..%u mean %.1f; largest IDR %.2f x budget, %.2f x mean P; "
	        "buffer max %.1f %% of %u kbit; capped %u, at floor %u, overflow %u; input drops %u, "
	        "ring stalls %u\n", qlo, qhi, qn ? qs / qn : 0, he.max_i_bits / budget,
	        meanp > 0 ? he.max_i_bits / meanp : 0, 100.0 * st->max_fill / venc.rc.c.buf_bits,
	        (unsigned)(venc.rc.c.buf_bits / 1000u), (unsigned)st->capped, (unsigned)st->at_floor,
	        (unsigned)st->overflow, (unsigned)he.dropped, (unsigned)he.ring_stalls);
	for (unsigned k = 0; he.trace && k < he.nscn; k++) {
		unsigned f0 = k ? he.scn_end[k - 1] : 0, f1 = he.scn_end[k];
		unsigned w0 = (f0 + fps - 1) / fps + 1, w1 = f1 / fps;   /* whole s, not the first */
		double a = 1e18, b = 0, t = 0;
		unsigned nn = 0;
		for (unsigned i = w0; i < w1 && i < he.nwin; i++) {
			double r = (double)he.win_bits[i];
			a = r < a ? r : a;
			b = r > b ? r : b;
			t += r;
			nn++;
		}
		int free = he.floor_frames[k] * 10u < f1 - f0;    /* < 10 % of frames at qp_min */
		if (nn)
			fprintf(stderr, "rcsim:   %-10s %5.1f-%5.1f s: 1 s windows after its first second: "
			        "mean %6.2f %%, min %6.2f %%, max %6.2f %% of target%s\n",
			        he.clip[he.scn_clip[k]].name, (double)f0 / fps, (double)f1 / fps,
			        100.0 * t / nn / c->bitrate, 100.0 * a / c->bitrate, 100.0 * b / c->bitrate,
			        free ? "" : " (padded: QP at qp_min or the scene-cut guard)");
		double tol = he.check_tol / 100.0;
		if (tol > 0 && nn && free && (dabs(t / nn / c->bitrate - 1) > tol ||
		                              dabs(a / c->bitrate - 1) > 2 * tol ||
		                              dabs(b / c->bitrate - 1) > 2 * tol)) {
			fprintf(stderr, "rcsim: CHECK FAILED: segment %u off the target by more than "
			        "%.1f %% (mean) / %.1f %% (1 s windows)\n", k, he.check_tol, 2 * he.check_tol);
			bad = 1;
		}
	}
	fprintf(stderr, "rcsim: scene-cut guard raised %u frames\n", (unsigned)st->guarded);
	fprintf(stderr, "rcsim: QP steps: max |dQP| frame to frame %u (in the IDR period after the "
	        "start or a scene cut: %u), IDR - previous P: max |dQP| %u, mean %+.2f; frames at QP >= 45: %u\n",
	        he.max_dqp, he.max_dqp_cut, he.max_idr_dqp,
	        he.n_idr_dqp ? (double)he.sum_idr_dqp / he.n_idr_dqp : 0.0, he.n_hiqp);
	if (he.check_jump >= 0 && he.n_jumps) {
		fprintf(stderr, "rcsim: CHECK FAILED: %u QP steps larger than %d\n", he.n_jumps,
		        he.check_jump);
		bad = 1;
	}
	fprintf(stderr, "rcsim: TS %u b/s: %llu packets, %llu video, %llu null (%.2f %%), %llu nulls "
	        "dropped (VBR); video AUs %u, late %u, min PTS - PCR at an AU's end %d ms, max at its "
	        "start %d ms\n", ts_rate_used, (unsigned long long)m->pkts,
	        (unsigned long long)m->v_pkts, (unsigned long long)m->null_pkts,
	        100.0 * (double)m->null_pkts / (double)(m->pkts ? m->pkts : 1),
	        (unsigned long long)m->null_dropped, (unsigned)m->v_aus, (unsigned)m->v_late,
	        m->v_aus ? m->v_min_lead90 / 90 : 0, m->v_aus ? m->v_max_lead90 / 90 : 0);
	if (he.check_tol > 0 && (m->v_late || st->overflow || he.dropped || !m->v_aus)) {
		fprintf(stderr, "rcsim: CHECK FAILED: late AUs, buffer overflow or input drops\n");
		bad = 1;
	}
	if (he.check_tol > 0 || he.check_jump >= 0)
		fprintf(stderr, "rcsim: check %s\n", bad ? "FAIL" : "PASS");
	return bad;
}

static double frand(void)
{
	rng ^= rng << 13;
	rng ^= rng >> 17;
	rng ^= rng << 5;
	return rng / 4294967296.0;
}

static uint64_t mono_us(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return (uint64_t)t.tv_sec * 1000000u + (uint64_t)t.tv_nsec / 1000u;
}

static uint64_t now90(void)
{
	return sim ? sim90 : mono_us() * 9u / 100u;
}

static uint8_t *slot_ptr(void *ctx, uint32_t i) { (void)ctx; return slots + (size_t)i * DGRAM_STRIDE; }
static void slot_written(void *ctx, uint32_t i) { (void)ctx; (void)i; }
static unsigned tx_room(void *ctx) { (void)ctx; return 256; }

static void send_dg(void *ctx, const uint8_t *pre, unsigned plen, uint32_t i)
{
	uint8_t b[RTX_HDR + TS_DGRAM];
	(void)ctx;
	if (sim) {
		if (out)
			fwrite(slot_ptr(0, i), 1, TS_DGRAM, out);
		return;
	}
	if (plen && (pre[5] & RTX_F_RETX))
		sent_retx++;
	if (loss > 0 && frand() < loss) {
		dropped++;
		return;
	}
	memcpy(b, pre, plen);
	memcpy(b + plen, slot_ptr(0, i), TS_DGRAM);
	if (sendto(sock, b, plen + TS_DGRAM, 0, (struct sockaddr *)&dst, sizeof dst) < 0 &&
	    errno != ENOBUFS && errno != EAGAIN)
		perror("sendto");
	sent++;
}

static const struct tss_ops ops = { 0, slot_ptr, slot_written, tx_room, send_dg };
static const struct mux_src src = { 0, capture_get, capture_release };

static void report(const char *why)
{
	const struct mux_counters *m = &ts.mux.c;
	const struct rtx_counters *r = &ts.rtx.c;
	fprintf(stderr, "pumphost: stream stopped (%s): %llu datagrams, %llu TS packets (%llu null), "
	        "%u audio blocks, %u samples, silence %u blocks %u samples %u runs %u jumps, "
	        "late %u, min lead %d ms, behind max %u ms; "
	        "rtx: nacks %u, requested %llu, resent %llu, expired %llu, qfull %llu; "
	        "loss injected: %llu of %llu sends (%llu re-sends)\n",
	        why, (unsigned long long)ts.dgrams, (unsigned long long)m->pkts,
	        (unsigned long long)m->null_pkts, m->blocks, m->samples, m->sil_blocks,
	        m->sil_samples, m->sil_runs, m->sil_jumps, m->late,
	        m->blocks || m->sil_blocks ? m->min_lead90 / 90 : 0, ts.max_behind90 / 90, r->nacks,
	        (unsigned long long)r->requested, (unsigned long long)r->resent,
	        (unsigned long long)r->expired, (unsigned long long)r->q_full,
	        (unsigned long long)dropped, (unsigned long long)(sent + dropped),
	        (unsigned long long)sent_retx);
}

/* ---- control port callbacks ---- */
static int once, stops, video_on;
static uint16_t he_w = 1920, he_h = 1080;

static const char *h_start(void *ctx, uint32_t ip, const uint8_t mac[6], const struct ctrl_cfg *c)
{
	(void)ctx;
	(void)mac;
	if (c->format == CFG_FMT_TEST)
		return "no-test-stream-on-host";
	const char *why = capture_open(c->source == CFG_SRC_PL ? CAP_SRC_PL : CAP_SRC_SYNTH,
	                               c->synth_fs);
	if (why)
		return why;
	memset(&dst, 0, sizeof dst);
	dst.sin_family = AF_INET;
	dst.sin_addr.s_addr = htonl(ip);
	dst.sin_port = htons(c->port);
	int mode_a = c->mode == CFG_MODE_A;
	if (mode_a && !he.on)
		return "no-encoder-design";
	uint32_t delay = c->delay_ms ? c->delay_ms : venc_delay_auto(mode_a);
	ts_rate_used = c->ts_rate;
	if (mode_a) {
		struct venc_cfg vc = { c->bitrate, c->rc, c->qp_min, c->qp_max, c->idr, c->full_range,
		                       he_w, he_h, delay };
		struct venc_plan pl;
		venc_plan(&vc, &pl);
		ts_rate_used = pl.ts_rate;
	}
	if (set_mute(c->synth_fs))
		return "bad-mute-option";
	capture_start();
	tss_start(&ts, &ops, &src, c->format == CFG_FMT_RTX ? FMT_RTX : FMT_TS, ts_rate_used,
	          delay, c->rtx_mbps, NSLOTS, GUARD, capture_now90(), (uint32_t)mono_us(),
	          c->synth_fs);
	if (mode_a)
		mode_a_start(c, delay, he_w, he_h, 30, 80, capture_now90());
	mux_set_silence(&ts.mux, silence_opt < 0 ? mode_a : silence_opt);
	video_on = mode_a;
	sent = dropped = sent_retx = 0;
	active = 1;
	fprintf(stderr, "pumphost: streaming %s to %s:%u, %u b/s%s\n", ctrl_format_name(c->format),
	        inet_ntoa(dst.sin_addr), c->port, ts_rate_used, mode_a ? ", mode A" : "");
	return 0;
}

static void h_stop(void *ctx, const char *why)
{
	(void)ctx;
	if (!active)
		return;
	active = 0;
	capture_stop();
	report(why);
	if (video_on)
		fprintf(stderr, "pumphost: video: %u AUs (%u IDR), late %u, min lead %d ms\n",
		        (unsigned)ts.mux.c.v_aus, (unsigned)ts.mux.c.v_idrs, (unsigned)ts.mux.c.v_late,
		        ts.mux.c.v_aus ? ts.mux.c.v_min_lead90 / 90 : 0);
	stops++;
}

static unsigned h_status(void *ctx, char *buf, unsigned cap)
{
	(void)ctx;
	int n = snprintf(buf, cap, "streaming=%d seq=%u dgrams=%llu aud_blocks=%u "
	                 "aud_silence_blocks=%u rtx_window=%u "
	                 "nacks=%u resent=%llu expired=%llu ts_rate_used=%u", active, ts.rtx.head_seq,
	                 (unsigned long long)ts.dgrams, ts.mux.c.blocks, ts.mux.c.sil_blocks,
	                 rtx_window(&ts.rtx),
	                 ts.rtx.c.nacks, (unsigned long long)ts.rtx.c.resent,
	                 (unsigned long long)ts.rtx.c.expired, ts_rate_used);
	unsigned k = n < 0 ? 0 : (unsigned)n < cap ? (unsigned)n : cap - 1;
	if (video_on && k + 2 < cap) {
		buf[k++] = ' ';
		k += venc_status(&venc, buf + k, cap - k);
	}
	return k;
}

static int32_t h_nack(void *ctx, uint32_t first, uint32_t count, uint32_t *expired)
{
	(void)ctx;
	if (!active || ts.fmt != FMT_RTX)
		return -1;
	return (int32_t)rtx_nack(&ts.rtx, first, count, expired);
}

static int run_file(const char *path, double seconds, uint32_t fs, uint32_t rate, uint32_t delay,
                    uint64_t start90, const struct ctrl_cfg *vc, unsigned fps, unsigned enc_pct)
{
	sim = 1;
	sim90 = start90 & PTS_MASK;
	if (strcmp(path, "-")) {
		out = fopen(path, "wb");
		if (!out) {
			perror(path);
			return 1;
		}
	}
	int mode_a = vc != 0;
	if (!delay)
		delay = venc_delay_auto(mode_a);
	ts_rate_used = rate;
	if (mode_a) {
		struct venc_cfg c = { vc->bitrate, vc->rc, vc->qp_min, vc->qp_max, vc->idr,
		                      vc->full_range, he_w, he_h, delay };
		struct venc_plan pl;
		venc_plan(&c, &pl);
		ts_rate_used = pl.ts_rate;
	}
	capture_open(CAP_SRC_SYNTH, fs);
	if (set_mute(fs)) {
		fprintf(stderr, "bad --mute %s\n", mute_spec);
		return 2;
	}
	capture_start();
	tss_start(&ts, &ops, &src, FMT_TS, ts_rate_used, delay, 300, NSLOTS, GUARD, capture_now90(),
	          1, fs);
	if (mode_a)
		mode_a_start(vc, delay, he_w, he_h, fps, enc_pct, capture_now90());
	mux_set_silence(&ts.mux, silence_opt < 0 ? mode_a : silence_opt);
	uint64_t steps = (uint64_t)(seconds * 1000);
	for (uint64_t i = 0; i < steps; i++) {
		sim90 = (sim90 + 90) & PTS_MASK;
		capture_poll();
		if (mode_a) {
			/* the encoder model's clock runs unwrapped from the stream start */
			he_poll(he.t0 + (i + 1) * 90);
			venc_poll(&venc);
		}
		while (tss_poll(&ts, capture_now90(), (uint32_t)(i * 1000), 256))
			if (mode_a)
				venc_poll(&venc);
	}
	if (out)
		fclose(out);
	out = 0;
	report("end of file");
	if (mode_a)
		return rc_report(vc, fps);
	return 0;
}

static int run_udp(const char *bind_ip, unsigned ctrl_port)
{
	struct ctrl ctl;
	static const struct ctrl_ops cops = { 0, h_start, h_stop, h_status, h_nack };
	ctrl_init(&ctl, &cops);
	int cs = socket(AF_INET, SOCK_DGRAM, 0);
	sock = socket(AF_INET, SOCK_DGRAM, 0);
	struct sockaddr_in a = { 0 };
	a.sin_family = AF_INET;
	a.sin_addr.s_addr = inet_addr(bind_ip);
	a.sin_port = htons(ctrl_port);
	if (bind(cs, (struct sockaddr *)&a, sizeof a) < 0) {
		perror("bind control port");
		return 1;
	}
	int big = 8 << 20;
	setsockopt(sock, SOL_SOCKET, SO_SNDBUF, &big, sizeof big);
	fprintf(stderr, "pumphost: control on %s:%u, loss %.4f, nack loss %.4f\n", bind_ip,
	        ctrl_port, loss, nack_loss);
	for (;;) {
		struct pollfd p = { cs, POLLIN, 0 };
		poll(&p, 1, 1);
		if (p.revents & POLLIN) {
			uint8_t buf[2048];
			char reply[1472];
			struct sockaddr_in from;
			socklen_t fl = sizeof from;
			ssize_t n = recvfrom(cs, buf, sizeof buf, 0, (struct sockaddr *)&from, &fl);
			if (n > 0) {
				struct net_udp_meta m = { ntohl(from.sin_addr.s_addr), ntohl(a.sin_addr.s_addr),
				                          ntohs(from.sin_port), (uint16_t)ctrl_port, { 0 } };
				int is_nack = n >= 4 && memcmp(buf, "nack", 4) == 0;
				if (!(is_nack && nack_loss > 0 && frand() < nack_loss)) {
					unsigned r = ctrl_request(&ctl, &m, buf, (unsigned)n,
					                          (uint32_t)(mono_us() / 1000u), reply, sizeof reply);
					if (r)
						sendto(cs, reply, r, 0, (struct sockaddr *)&from, fl);
				} else if (ctl.streaming && m.src_ip == ctl.peer_ip) {
					ctl.last_ms = (uint32_t)(mono_us() / 1000u);   /* it did arrive */
				}
			}
		}
		ctrl_poll(&ctl, (uint32_t)(mono_us() / 1000u));
		if (active) {
			capture_poll();
			if (video_on) {
				he_poll(he.t0 + ((capture_now90() - he.t0) & PTS_MASK));
				venc_poll(&venc);
			}
			tss_poll(&ts, capture_now90(), (uint32_t)mono_us(), 256);
		}
		if (once && stops) {             /* answer the client's last status, then exit */
			static uint64_t t_stop;
			if (!t_stop)
				t_stop = mono_us();
			else if (mono_us() - t_stop > 1500000u)
				return 0;
		}
	}
}

static int video_opts(int argc, char **argv, int *i, struct ctrl_cfg *vc, int *mode_a,
                      const char **video, const char **trace, const char **scenario,
                      unsigned *fps, unsigned *enc_pct)
{
	const char *o = argv[*i], *v = *i + 1 < argc ? argv[*i + 1] : 0;
	if (!v)
		return 0;
	if (!strcmp(o, "--video")) *video = v, *mode_a = 1;
	else if (!strcmp(o, "--trace")) *trace = v, *mode_a = 1;
	else if (!strcmp(o, "--scenario")) *scenario = v;
	else if (!strcmp(o, "--width")) he_w = (uint16_t)atoi(v);
	else if (!strcmp(o, "--height")) he_h = (uint16_t)atoi(v);
	else if (!strcmp(o, "--bitrate")) vc->bitrate = (uint32_t)atol(v);
	else if (!strcmp(o, "--rc")) vc->rc = !strcmp(v, "vbr") ? CFG_RC_VBR : CFG_RC_CBR;
	else if (!strcmp(o, "--qp-min")) vc->qp_min = (uint8_t)atoi(v);
	else if (!strcmp(o, "--qp-max")) vc->qp_max = (uint8_t)atoi(v);
	else if (!strcmp(o, "--idr")) vc->idr = (uint16_t)atoi(v);
	else if (!strcmp(o, "--range")) vc->full_range = strcmp(v, "limited") != 0;
	else if (!strcmp(o, "--fps")) *fps = (unsigned)atoi(v);
	else if (!strcmp(o, "--enc-pct")) *enc_pct = (unsigned)atoi(v);
	else if (!strcmp(o, "--frame-log")) he.log = fopen(v, "w");
	else if (!strcmp(o, "--check-cbr")) he.check_tol = atof(v);
	else if (!strcmp(o, "--check-qp-jumps")) he.check_jump = atoi(v);
	else if (!strcmp(o, "--mute")) mute_spec = v;
	else if (!strcmp(o, "--silence")) silence_opt = !strcmp(v, "on");
	else return 0;
	(*i)++;
	return 1;
}

static int setup_video(const char *video, const char *trace, const char *scenario, unsigned fps)
{
	he.ring = calloc(1, HRING);
	if (video && load_video(video))
		return -1;
	if (trace && load_trace(trace, scenario ? scenario : "crowd_run:10", fps ? fps : 30))
		return -1;
	he.on = 1;
	return 0;
}

int main(int argc, char **argv)
{
	slots = calloc(NSLOTS, DGRAM_STRIDE);
	he.check_jump = -1;
	capture_host_init(ring, sizeof ring, now90);
	struct ctrl ctl0;
	static const struct ctrl_ops nops = { 0, 0, 0, 0, 0 };
	ctrl_init(&ctl0, &nops);                     /* the control port's defaults */
	struct ctrl_cfg vc = ctl0.cfg;
	int mode_a = 0;
	const char *video = 0, *trace = 0, *scenario = 0;
	unsigned fps = 30, enc_pct = 80;
	if (argc >= 3 && !strcmp(argv[1], "file")) {
		double sec = 10;
		uint32_t fs = 48000, rate = TS_RATE_DEFAULT, delay = DELAY_MS_DEFAULT;
		uint64_t start90 = 0;
		for (int i = 3; i + 1 < argc; i += 2) {
			if (!strcmp(argv[i], "--seconds")) sec = atof(argv[i + 1]);
			else if (!strcmp(argv[i], "--fs")) fs = (uint32_t)atol(argv[i + 1]);
			else if (!strcmp(argv[i], "--rate")) rate = (uint32_t)atol(argv[i + 1]);
			else if (!strcmp(argv[i], "--delay")) delay = (uint32_t)atol(argv[i + 1]);
			else if (!strcmp(argv[i], "--start90")) start90 = strtoull(argv[i + 1], 0, 0);
			else if (video_opts(argc, argv, &i, &vc, &mode_a, &video, &trace, &scenario, &fps,
			                    &enc_pct)) i--;
			else { fprintf(stderr, "unknown option %s\n", argv[i]); return 2; }
		}
		if (mode_a && setup_video(video, trace, scenario, fps))
			return 1;
		return run_file(argv[2], sec, fs, rate, delay, start90, mode_a ? &vc : 0, fps, enc_pct);
	}
	if (argc >= 2 && !strcmp(argv[1], "udp")) {
		const char *bind_ip = "127.0.0.1";
		unsigned port = 15000;
		for (int i = 2; i < argc; i++) {
			if (!strcmp(argv[i], "--once")) { once = 1; continue; }
			if (i + 1 >= argc) { fprintf(stderr, "missing value for %s\n", argv[i]); return 2; }
			if (!strcmp(argv[i], "--ctrl-port")) port = (unsigned)atoi(argv[++i]);
			else if (!strcmp(argv[i], "--bind")) bind_ip = argv[++i];
			else if (!strcmp(argv[i], "--loss")) loss = atof(argv[++i]);
			else if (!strcmp(argv[i], "--nack-loss")) nack_loss = atof(argv[++i]);
			else if (!strcmp(argv[i], "--seed")) rng = (uint32_t)strtoul(argv[++i], 0, 0) | 1;
			else if (video_opts(argc, argv, &i, &vc, &mode_a, &video, &trace, &scenario, &fps,
			                    &enc_pct)) continue;
			else { fprintf(stderr, "unknown option %s\n", argv[i]); return 2; }
		}
		if (mode_a && setup_video(video, trace, scenario, fps))
			return 1;
		return run_udp(bind_ip, port);
	}
	fprintf(stderr, "usage: pumphost file OUT.ts [options] | pumphost udp [options]\n");
	return 2;
}
