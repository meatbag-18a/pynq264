#include "tsnet.h"
#include "app.h"
#include "cache.h"
#include "capture.h"
#include "fmt.h"
#include "gem.h"
#include "netmem.h"
#include "phy.h"
#include "stream.h"
#include "timer.h"
#include "tss.h"
#include "uart.h"
#include "util.h"

#define BATCH           64u     /* datagrams per poll (one kick) */
#define CTRL_RESERVE    8u      /* descriptors left for ARP/ICMP/control replies */

static struct {
	int active;
	int waiting;                     /* PL source: waiting for the first block (clock) */
	uint32_t wait_t0;
	struct ctrl_cfg cfg;
	uint32_t id;
	uint32_t ip;
	uint16_t port;
	uint8_t mac[6];
	struct tss s;
	uint64_t t0_us;
	uint32_t tx_fail;
	uint32_t n_streams;
} tn;

static uint8_t *slot_ptr(void *ctx, uint32_t i)
{
	(void)ctx;
	return (uint8_t *)(DGRAM_BASE + i * DGRAM_STRIDE);
}

static void slot_written(void *ctx, uint32_t i)
{
	(void)ctx;
	dcache_clean_range(DGRAM_BASE + i * DGRAM_STRIDE, TS_DGRAM);   /* the GEM reads DDR */
}

static unsigned tx_room(void *ctx)
{
	(void)ctx;
	unsigned f = gem_tx_free();
	return f < 2 + CTRL_RESERVE ? 0 : (f - CTRL_RESERVE) / 2;
}

static void send(void *ctx, const uint8_t *pre, unsigned plen, uint32_t i)
{
	(void)ctx;
	uint8_t *h = gem_tx_hdr(1);
	if (!h) {
		tn.tx_fail++;
		return;
	}
	net_udp_headers(&netif, h, tn.mac, tn.ip, STREAM_SPORT, tn.port, plen + TS_DGRAM);
	mem_copy(h + UDP_HDRS, pre, plen);
	struct gem_seg seg = { DGRAM_BASE + i * DGRAM_STRIDE, TS_DGRAM };
	gem_tx_commit(UDP_HDRS + plen, &seg, 1);
}

static const struct tss_ops ops = { 0, slot_ptr, slot_written, tx_room, send };
static const struct mux_src src = { 0, capture_get, capture_release };

int tsnet_active(void) { return tn.active; }

const char *tsnet_start(uint32_t ip, const uint8_t mac[6], const struct ctrl_cfg *cfg)
{
	char ipb[16];
	if (tn.active)
		tsnet_stop("restarted");
	const char *why = capture_open(cfg->source == CFG_SRC_PL ? CAP_SRC_PL : CAP_SRC_SYNTH,
	                               cfg->synth_fs);
	if (why)
		return why;
	tn.ip = ip;
	tn.port = cfg->port;
	mem_copy(tn.mac, mac, 6);
	arp_learn(&netif, ip, mac);
	capture_start();
	tn.n_streams++;
	uint32_t id = (uint32_t)timer_now() ^ tn.n_streams << 24;
	tn.cfg = *cfg;
	tn.id = id;
	tn.t0_us = timer_us();
	tn.tx_fail = 0;
	tn.active = 1;
	tn.waiting = 1;                  /* tsnet_poll starts the mux once the clock is known */
	tn.wait_t0 = now_ms();
	printf("ts stream: to %s:%u, format %s, %u b/s TS, PCR delay %u ms, source %s",
	       fmt_ip(ipb, ip), (unsigned)tn.port, ctrl_format_name(cfg->format),
	       (unsigned)cfg->ts_rate, (unsigned)cfg->delay_ms,
	       cfg->source == CFG_SRC_PL ? "pl" : "synth");
	if (cfg->source != CFG_SRC_PL)
		printf(" %u Hz", (unsigned)cfg->synth_fs);
	printf(", stream id 0x%08x\n", (unsigned)id);
	return 0;
}

void tsnet_report(void)
{
	char b[400];
	unsigned n = tsnet_status(b, sizeof b);
	b[n] = 0;
	printf("ts: %s\n", b);
	n = capture_status(b, sizeof b);
	b[n] = 0;
	printf("    %s\n", b);
}

void tsnet_stop(const char *why)
{
	if (!tn.active)
		return;
	tn.active = 0;
	capture_stop();
	uint64_t t = timer_us();
	while (gem_tx_pending() && timer_us() - t < 100000u)
		gem_tx_reclaim();
	printf("ts stream stopped (%s) after %u s\n", why, (unsigned)((t - tn.t0_us) / 1000000u));
	tsnet_report();
	ctrl_stream_ended(&ctl);
}

void tsnet_poll(void)
{
	if (!tn.active)
		return;
	if (!phy.link.up) {
		tsnet_stop("link down");
		return;
	}
	capture_poll();
	if (tn.waiting) {
		/* PL: the capture clock comes from the first block; without audio after 200 ms,
		 * start on the timer (PCR/PTS lock when audio appears: a clock step then) */
		if (!capture_clock_valid() && now_ms() - tn.wait_t0 < 200u)
			return;
		tn.waiting = 0;
		const struct ctrl_cfg *c = &tn.cfg;
		tss_start(&tn.s, &ops, &src, c->format == CFG_FMT_RTX ? FMT_RTX : FMT_TS, c->ts_rate,
		          c->delay_ms, c->rtx_mbps, DGRAM_SLOTS, DGRAM_GUARD, capture_now90(), tn.id,
		          c->source == CFG_SRC_PL ? 0 : c->synth_fs);
	}
	if (tss_poll(&tn.s, capture_now90(), (uint32_t)timer_us(), BATCH))
		gem_tx_kick();
}

int32_t tsnet_nack(uint32_t first, uint32_t count, uint32_t *expired)
{
	if (!tn.active || tn.cfg.format != CFG_FMT_RTX)
		return -1;
	if (tn.waiting) {
		*expired += count;
		return 0;
	}
	return (int32_t)rtx_nack(&tn.s.rtx, first, count, expired);
}

unsigned tsnet_status(char *buf, unsigned cap)
{
	char ipb[16];
	const struct mux_counters *m = &tn.s.mux.c;
	const struct rtx_counters *r = &tn.s.rtx.c;
	uint64_t us = timer_us() - tn.t0_us;
	int n = fmt_snprintf(buf, cap,
	    "streaming=%d dst=%s:%u format=%s seq=%u bytes=%llu mbps=%u dgrams=%llu ts_pkts=%llu "
	    "null_pkts=%llu aud_blocks=%u aud_samples=%u aud_hz=%u aud_late=%u aud_lead_ms=%d "
	    "aud_skipped=%u aud_disc=%u aud_seq_gaps=%u pcrs=%llu behind_ms=%u tx_fail=%u "
	    "rtx_window=%u nacks=%u nack_dgrams=%llu resent=%llu expired=%llu rtx_qfull=%llu",
	    tn.active, fmt_ip(ipb, tn.ip), (unsigned)tn.port,
	    tn.s.fmt == FMT_RTX ? "rtx" : "ts", (unsigned)tn.s.rtx.head_seq,
	    (unsigned long long)tn.s.bytes, us ? (unsigned)(tn.s.bytes * 8u / us) : 0u,
	    (unsigned long long)tn.s.dgrams, (unsigned long long)m->pkts,
	    (unsigned long long)m->null_pkts, (unsigned)m->blocks, (unsigned)m->samples,
	    (unsigned)tn.s.mux.aud_hz, (unsigned)m->late,
	    m->blocks ? (int)(m->min_lead90 / 90) : 0, (unsigned)m->skipped_fs, (unsigned)m->disc,
	    (unsigned)m->seq_gaps, (unsigned long long)m->pcrs,
	    (unsigned)(tn.s.max_behind90 / 90u), (unsigned)tn.tx_fail,
	    (unsigned)rtx_window(&tn.s.rtx), (unsigned)r->nacks,
	    (unsigned long long)r->requested, (unsigned long long)r->resent,
	    (unsigned long long)r->expired, (unsigned long long)r->q_full);
	return n < 0 ? 0 : (unsigned)n < cap ? (unsigned)n : cap - 1;
}
