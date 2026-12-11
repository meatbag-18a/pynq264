#include "stream.h"
#include "app.h"
#include "cache.h"
#include "fmt.h"
#include "gem.h"
#include "netmem.h"
#include "phy.h"
#include "timer.h"
#include "tput.h"
#include "uart.h"
#include "util.h"

#define BATCH           64u     /* frames queued per stream_poll call (one kick) */
#define CTRL_RESERVE    8u      /* descriptors left free for ARP/ICMP/control replies */
#define ARP_RETRY_MS    250u
#define ARP_GIVEUP_MS   3000u

enum { IDLE = 0, RESOLVING, RUNNING };

static struct {
	int state;
	struct stream_cfg cfg;
	uint8_t mac[6];
	uint32_t seq, off, plen;
	uint64_t t0_us, t_end_us;          /* start, end (0 = none) */
	uint64_t bytes;                    /* UDP payload bytes queued */
	uint32_t frames, ring_full;
	uint32_t resolve_t0, arp_t;
	/* per-second report */
	uint64_t rep_us, rep_bytes;
	uint32_t rep_frames;
	uint32_t hw_tx0;
	/* last finished run, for `status` */
	unsigned last_mbps10;
} st;

void stream_init(void)
{
	uint32_t *w = (uint32_t *)PATTERN_BASE;
	for (uint32_t i = 0; i < PATTERN_BYTES / 4; i++)
		w[i] = tput_word(i);
	dcache_clean_range(PATTERN_BASE, PATTERN_BYTES);   /* the GEM reads DDR, not the caches */
}

int stream_active(void) { return st.state != IDLE; }
enum stream_origin stream_origin(void) { return st.cfg.origin; }

static unsigned mbps10(uint64_t bytes, uint64_t us)
{
	return us ? (unsigned)(bytes * 80u / us) : 0;     /* tenths of Mb/s */
}

void stream_start(const struct stream_cfg *cfg)
{
	char ipb[16];
	if (st.state != IDLE)
		stream_stop("restarted");
	st.cfg = *cfg;
	st.cfg.mac = 0;
	if (st.cfg.len < TPUT_HDR)
		st.cfg.len = TPUT_HDR;
	if (st.cfg.len > UDP_MAX_PAYLOAD)
		st.cfg.len = UDP_MAX_PAYLOAD;
	st.plen = st.cfg.len - TPUT_HDR;
	st.seq = st.off = 0;
	st.bytes = 0;
	st.frames = st.ring_full = 0;
	printf("stream: to %s:%u, %u-byte datagrams, rate cap %u Mb/s (0 = none), %u s (0 = until"
	       " stopped)\n", fmt_ip(ipb, cfg->ip), (unsigned)cfg->port, (unsigned)st.cfg.len,
	       (unsigned)cfg->mbps, (unsigned)cfg->seconds);
	if (cfg->mac) {
		mem_copy(st.mac, cfg->mac, 6);
		st.state = RESOLVING;          /* becomes RUNNING on the next poll */
		arp_learn(&netif, cfg->ip, cfg->mac);
	} else {
		st.state = RESOLVING;
	}
	st.resolve_t0 = now_ms();
	st.arp_t = st.resolve_t0 - ARP_RETRY_MS;
}

void stream_stop(const char *why)
{
	if (st.state == IDLE)
		return;
	int was_running = st.state == RUNNING;
	enum stream_origin o = st.cfg.origin;
	st.state = IDLE;
	if (was_running) {
		uint64_t us = timer_us() - st.t0_us;
		uint64_t t = timer_us();          /* let the queued frames out before counting */
		while (gem_tx_pending() && timer_us() - t < 100000u)
			gem_tx_reclaim();
		gem_stats_poll();
		st.last_mbps10 = mbps10(st.bytes, us);
		printf("stream stopped (%s): %u datagrams, %llu payload bytes in %u.%03u s = %u.%u Mb/s"
		       " UDP payload; GEM frames_tx %u, ring full %u, TX errors ahb %u underrun %u\n",
		       why, (unsigned)st.frames, (unsigned long long)st.bytes, (unsigned)(us / 1000000u),
		       (unsigned)(us / 1000u % 1000u), st.last_mbps10 / 10, st.last_mbps10 % 10,
		       (unsigned)(gem_c.hw_tx_frames - st.hw_tx0), (unsigned)st.ring_full,
		       (unsigned)gem_c.tx_err_ahb, (unsigned)gem_c.txsr_underrun);
	} else {
		printf("stream stopped (%s) before it started\n", why);
	}
	if (o == ORIGIN_CTRL)
		ctrl_stream_ended(&ctl);
}

static void report(uint64_t now)
{
	uint64_t dus = now - st.rep_us;
	unsigned r = mbps10(st.bytes - st.rep_bytes, dus);
	uint32_t df = st.frames - st.rep_frames;
	printf("stream %u s: %u.%u Mb/s UDP payload, %u datagrams/s, seq %u, ring full %u\n",
	       (unsigned)((now - st.t0_us) / 1000000u), r / 10, r % 10,
	       (unsigned)((uint64_t)df * 1000000u / (dus ? dus : 1)), (unsigned)st.seq,
	       (unsigned)st.ring_full);
	st.rep_us = now;
	st.rep_bytes = st.bytes;
	st.rep_frames = st.frames;
}

void stream_poll(void)
{
	if (st.state == IDLE)
		return;
	if (!phy.link.up) {
		stream_stop("link down");
		return;
	}
	if (st.state == RESOLVING) {
		const uint8_t *m = arp_lookup(&netif, st.cfg.ip);
		uint32_t t = now_ms();
		if (m) {
			mem_copy(st.mac, m, 6);
			st.state = RUNNING;
			gem_stats_poll();
			st.hw_tx0 = gem_c.hw_tx_frames;
			st.t0_us = st.rep_us = timer_us();
			st.t_end_us = st.cfg.seconds ? st.t0_us + (uint64_t)st.cfg.seconds * 1000000u : 0;
			st.rep_bytes = 0;
			st.rep_frames = 0;
		} else if (t - st.resolve_t0 > ARP_GIVEUP_MS) {
			stream_stop("no ARP reply from the destination");
			return;
		} else if (t - st.arp_t >= ARP_RETRY_MS) {
			st.arp_t = t;
			arp_send_request(&netif, st.cfg.ip);
			return;
		} else {
			return;
		}
	}

	uint64_t now = timer_us();
	if (st.t_end_us && now >= st.t_end_us) {
		stream_stop("time");
		return;
	}
	if (now - st.rep_us >= 1000000u && st.cfg.origin == ORIGIN_UART)
		report(now);

	unsigned n = 0;
	uint32_t t_us = (uint32_t)now;
	while (n < BATCH) {
		if (st.cfg.mbps && st.bytes * 8u > (now - st.t0_us) * st.cfg.mbps)
			break;                             /* ahead of the rate cap */
		if (gem_tx_free() < 2 + CTRL_RESERVE) {
			st.ring_full++;
			break;
		}
		uint8_t *h = gem_tx_hdr(st.plen ? 1 : 0);
		if (!h)
			break;
		net_udp_headers(&netif, h, st.mac, st.cfg.ip, STREAM_SPORT, st.cfg.port, st.cfg.len);
		tput_hdr(h + UDP_HDRS, st.seq, st.off, t_us);
		struct gem_seg seg = { PATTERN_BASE + st.off, st.plen };
		gem_tx_commit(UDP_HDRS + TPUT_HDR, &seg, st.plen ? 1 : 0);
		st.off = tput_next_offset(st.off, st.plen, PATTERN_BYTES);
		st.seq++;
		st.frames++;
		st.bytes += st.cfg.len;
		n++;
	}
	if (n)
		gem_tx_kick();
}

unsigned stream_status(char *buf, unsigned cap)
{
	char ipb[16];
	int n;
	if (st.state != RUNNING)
		n = fmt_snprintf(buf, cap, "streaming=%d last_mbps=%u.%u",
		                 st.state == IDLE ? 0 : 2, st.last_mbps10 / 10,
		                 st.last_mbps10 % 10);
	else
		n = fmt_snprintf(buf, cap, "streaming=1 dst=%s:%u len=%u seq=%u bytes=%llu mbps=%u.%u",
		                 fmt_ip(ipb, st.cfg.ip),
		                 (unsigned)st.cfg.port, (unsigned)st.cfg.len, (unsigned)st.seq,
		                 (unsigned long long)st.bytes,
		                 mbps10(st.bytes, timer_us() - st.t0_us) / 10,
		                 mbps10(st.bytes, timer_us() - st.t0_us) % 10);
	return n < 0 ? 0 : (unsigned)n < cap ? (unsigned)n : cap - 1;
}
