/* Host build of pump's stream side (make pump-test): the same ctrl.c, tss.c (mux, rtx),
 * capture.c (synthetic source), synth.c, s302m.c and ts.c as on the board, with sockets
 * instead of the GEM and the host clock instead of the global timer.
 *
 *   pumphost file OUT.ts [--seconds S] [--fs HZ] [--rate BPS] [--delay MS] [--start90 T]
 *       Simulated clock, as fast as possible: the TS of S seconds of a stream (ts format).
 *       --start90 starts the 90 kHz clock at T (e.g. 8589000000 to cross the 33-bit wrap).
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
	if (out) {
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
	        "%u audio blocks, %u samples, late %u, min lead %d ms, behind max %u ms; "
	        "rtx: nacks %u, requested %llu, resent %llu, expired %llu, qfull %llu; "
	        "loss injected: %llu of %llu sends (%llu re-sends)\n",
	        why, (unsigned long long)ts.dgrams, (unsigned long long)m->pkts,
	        (unsigned long long)m->null_pkts, m->blocks, m->samples, m->late,
	        m->blocks ? m->min_lead90 / 90 : 0, ts.max_behind90 / 90, r->nacks,
	        (unsigned long long)r->requested, (unsigned long long)r->resent,
	        (unsigned long long)r->expired, (unsigned long long)r->q_full,
	        (unsigned long long)dropped, (unsigned long long)(sent + dropped),
	        (unsigned long long)sent_retx);
}

/* ---- control port callbacks ---- */
static int once, stops;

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
	capture_start();
	tss_start(&ts, &ops, &src, c->format == CFG_FMT_RTX ? FMT_RTX : FMT_TS, c->ts_rate,
	          c->delay_ms, c->rtx_mbps, NSLOTS, GUARD, capture_now90(), (uint32_t)mono_us(),
	          c->synth_fs);
	sent = dropped = sent_retx = 0;
	active = 1;
	fprintf(stderr, "pumphost: streaming %s to %s:%u, %u b/s\n", ctrl_format_name(c->format),
	        inet_ntoa(dst.sin_addr), c->port, c->ts_rate);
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
	stops++;
}

static unsigned h_status(void *ctx, char *buf, unsigned cap)
{
	(void)ctx;
	int n = snprintf(buf, cap, "streaming=%d seq=%u dgrams=%llu aud_blocks=%u rtx_window=%u "
	                 "nacks=%u resent=%llu expired=%llu", active, ts.rtx.head_seq,
	                 (unsigned long long)ts.dgrams, ts.mux.c.blocks, rtx_window(&ts.rtx),
	                 ts.rtx.c.nacks, (unsigned long long)ts.rtx.c.resent,
	                 (unsigned long long)ts.rtx.c.expired);
	return n < 0 ? 0 : (unsigned)n < cap ? (unsigned)n : cap - 1;
}

static int32_t h_nack(void *ctx, uint32_t first, uint32_t count, uint32_t *expired)
{
	(void)ctx;
	if (!active || ts.fmt != FMT_RTX)
		return -1;
	return (int32_t)rtx_nack(&ts.rtx, first, count, expired);
}

static int run_file(const char *path, double seconds, uint32_t fs, uint32_t rate, uint32_t delay,
                    uint64_t start90)
{
	sim = 1;
	sim90 = start90 & PTS_MASK;
	out = fopen(path, "wb");
	if (!out) {
		perror(path);
		return 1;
	}
	capture_open(CAP_SRC_SYNTH, fs);
	capture_start();
	tss_start(&ts, &ops, &src, FMT_TS, rate, delay, 300, NSLOTS, GUARD, capture_now90(), 1, fs);
	uint64_t steps = (uint64_t)(seconds * 1000);
	for (uint64_t i = 0; i < steps; i++) {
		sim90 = (sim90 + 90) & PTS_MASK;
		capture_poll();
		while (tss_poll(&ts, capture_now90(), (uint32_t)(i * 1000), 256))
			;
	}
	fclose(out);
	out = 0;
	report("end of file");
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
			char reply[1400];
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

int main(int argc, char **argv)
{
	slots = calloc(NSLOTS, DGRAM_STRIDE);
	capture_host_init(ring, sizeof ring, now90);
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
			else { fprintf(stderr, "unknown option %s\n", argv[i]); return 2; }
		}
		return run_file(argv[2], sec, fs, rate, delay, start90);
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
			else { fprintf(stderr, "unknown option %s\n", argv[i]); return 2; }
		}
		return run_udp(bind_ip, port);
	}
	fprintf(stderr, "usage: pumphost file OUT.ts [options] | pumphost udp [options]\n");
	return 2;
}
