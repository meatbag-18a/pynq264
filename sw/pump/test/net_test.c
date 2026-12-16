/* Host test of sw/pump's network logic (make pump-test): inet.c against reference packets made
 * by gen_vectors.py (independent Python implementation), the control protocol, ring and
 * descriptor math, MII decoding, GEM clock divisors, parsers and MAC derivation. */
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "clk.h"
#include "ctrl.h"
#include "inet.h"
#include "mii.h"
#include "ring.h"
#include "tput.h"
#include "util.h"
#include "vectors.h"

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

static const uint8_t board_mac[6] = { 0x02, 0x5a, 0x31, 0x00, 0x00, 0x01 };
static const uint8_t pc_mac[6] = { 0x00, 0xe0, 0x4c, 0x68, 0x0a, 0x0b };
#define BOARD_IP 0xC0A802FEu
#define PC_IP    0xC0A80264u

/* captured TX frames */
static uint8_t out[8][1600];
static unsigned out_len[8], n_out;

static int cap_tx(void *ctx, const uint8_t *f, unsigned len)
{
	(void)ctx;
	if (n_out < 8) {
		memcpy(out[n_out], f, len);
		out_len[n_out] = len;
	}
	n_out++;
	return 0;
}

static void dump(const char *what, const uint8_t *p, unsigned n)
{
	printf("  %s (%u):", what, n);
	for (unsigned i = 0; i < n; i++)
		printf("%s%02x", i % 32 ? " " : "\n   ", p[i]);
	printf("\n");
}

#define FRAME_EQ(what, want) do {                                              \
	checks++;                                                                  \
	if (n_out != 1 || out_len[0] != sizeof(want) || memcmp(out[0], want, sizeof(want))) { \
		fails++;                                                               \
		printf("FAIL %s: %u frames out\n", what, n_out);                       \
		dump("want", want, sizeof(want));                                      \
		if (n_out) dump("got", out[0], out_len[0]);                            \
	}                                                                          \
} while (0)

/* ---- control protocol with stub actions ---- */
static struct ctrl ctl;
static int started, stopped;
static uint32_t st_ip;
static uint16_t st_port;
static char stop_why[64];
static const char *start_err;

static int st_fmt;
static const char *s_start(void *ctx, uint32_t ip, const uint8_t mac[6], const struct ctrl_cfg *cfg)
{
	(void)ctx;
	(void)mac;
	if (start_err)
		return start_err;
	started++;
	st_ip = ip;
	st_port = cfg->port;
	st_fmt = cfg->format;
	return 0;
}
static uint32_t nack_first, nack_count, nack_calls;
static int32_t s_nack(void *ctx, uint32_t first, uint32_t count, uint32_t *expired)
{
	(void)ctx;
	nack_first = first;
	nack_count = count;
	nack_calls++;
	if (count > 100) {              /* pretend only 100 are in the window */
		*expired += count - 100;
		return 100;
	}
	return (int32_t)count;
}
static void s_stop(void *ctx, const char *why)
{
	(void)ctx;
	stopped++;
	snprintf(stop_why, sizeof stop_why, "%s", why);
}
static unsigned s_status(void *ctx, char *buf, unsigned cap)
{
	(void)ctx;
	return (unsigned)snprintf(buf, cap, "link=up");
}

static struct net nt;
static uint32_t now;

static int udp_rx(void *ctx, const struct net_udp_meta *m, const uint8_t *d, unsigned len)
{
	char r[600];
	(void)ctx;
	if (m->dst_port != CTRL_PORT)
		return 0;
	unsigned n = ctrl_request(&ctl, m, d, len, now, r, sizeof r);
	if (n)
		net_udp_send(&nt, m->src_mac, m->src_ip, CTRL_PORT, m->src_port, (const uint8_t *)r, n);
	return 1;
}

static void input(const uint8_t *f, unsigned len)
{
	n_out = 0;
	nt.now_ms = now;
	net_input(&nt, f, len);
}

static const char *req(uint32_t ip, const char *cmd)
{
	static char r[600];
	struct net_udp_meta m = { ip, BOARD_IP, 40000, CTRL_PORT, { 0 } };
	unsigned n = ctrl_request(&ctl, &m, (const uint8_t *)cmd, (unsigned)strlen(cmd), now, r,
	                          sizeof r - 1);
	r[n] = 0;
	return r;
}

#define REPLY(cmd_ip, cmd, want) do {                                          \
	const char *g_ = req(cmd_ip, cmd);                                         \
	checks++;                                                                  \
	if (strcmp(g_, want)) { fails++; printf("FAIL ctrl \"%s\": want \"%s\" got \"%s\"\n", cmd, want, g_); } \
} while (0)

static void ctrl_tests(void)
{
	static const struct ctrl_ops ops = { 0, s_start, s_stop, s_status, s_nack };
	ctrl_init(&ctl, &ops);
	started = stopped = 0;
	now = 1000;
	REPLY(PC_IP, "status", "ok status link=up port=5004 format=ts source=synth ts_rate=4000000 rtx_mbps=300 delay_ms=auto synth_fs=48000 mode=audio bitrate=240000000 rc=cbr qp_min=10 qp_max=51 idr=10 range=full frames=half in_range=auto");
	REPLY(PC_IP, "status\r\n", "ok status link=up port=5004 format=ts source=synth ts_rate=4000000 rtx_mbps=300 delay_ms=auto synth_fs=48000 mode=audio bitrate=240000000 rc=cbr qp_min=10 qp_max=51 idr=10 range=full frames=half in_range=auto");
	REPLY(PC_IP, "keepalive", "err idle");
	REPLY(PC_IP, "stop", "ok stop idle");
	REPLY(PC_IP, "bogus", "err unknown-command");
	REPLY(PC_IP, "", "err bad-request");
	REPLY(PC_IP, "start 0", "err bad-port");
	REPLY(PC_IP, "start 70000", "err bad-port");
	REPLY(PC_IP, "start 12x", "err bad-port");
	start_err = "link-down";
	REPLY(PC_IP, "start", "err link-down");
	start_err = 0;
	EQU("no start yet", 0, started);
	REPLY(PC_IP, "start", "ok start 192.168.2.100:5004 ts");
	EQU("started", 1, started);
	EQU("start ip", PC_IP, st_ip);
	EQU("start default port", 5004, st_port);
	REPLY(PC_IP, "start 6000", "ok start 192.168.2.100:6000 ts");
	EQU("restart port", 6000, st_port);
	REPLY(PC_IP + 1, "keepalive", "err not-owner");
	now += 4000;
	REPLY(PC_IP, "keepalive", "ok keepalive");
	now += 4000;
	EQU("no timeout 4 s after keepalive", 0, ctrl_poll(&ctl, now));
	now += 1001;
	EQU("timeout 5 s after keepalive", 1, ctrl_poll(&ctl, now));
	EQU("timeout stopped", 1, stopped);
	CHECK("timeout reason", strcmp(stop_why, "keepalive timeout") == 0);
	EQU("timeouts counted", 1, ctl.n_timeouts);
	REPLY(PC_IP, "keepalive", "err idle");
	REPLY(PC_IP, "start", "ok start 192.168.2.100:5004 ts");
	now += 3000;
	REPLY(PC_IP, "status", "ok status link=up port=5004 format=ts source=synth ts_rate=4000000 rtx_mbps=300 delay_ms=auto synth_fs=48000 mode=audio bitrate=240000000 rc=cbr qp_min=10 qp_max=51 idr=10 range=full frames=half in_range=auto"); /* any request from the peer counts */
	now += 3000;
	EQU("status kept it alive", 0, ctrl_poll(&ctl, now));
	REPLY(PC_IP, "stop", "ok stop");
	EQU("stopped by command", 2, stopped);
	EQU("idle after stop", 0, ctrl_poll(&ctl, now + 100000));
	REPLY(PC_IP, "help", "ok help status | set key=value ... | start [port] [ts|rtx|test] | stop | keepalive | nack first [count] ...");
	/* timer wrap-around */
	now = 0xFFFFF000u;
	REPLY(PC_IP, "start", "ok start 192.168.2.100:5004 ts");
	now += 0x2000;                                      /* 8 s later, wrapped */
	EQU("timeout across the 32-bit wrap", 1, ctrl_poll(&ctl, now));

	/* Phase 5: set, start formats, nack */
	ctrl_init(&ctl, &ops);
	now = 1000;
	REPLY(PC_IP, "set", "err bad-request");
	REPLY(PC_IP, "set bogus=1", "err bad-key");
	REPLY(PC_IP, "set port", "err bad-request");
	REPLY(PC_IP, "set port=0", "err bad-value port");
	REPLY(PC_IP, "set format=mp4", "err bad-value format");
	REPLY(PC_IP, "set ts_rate=1000", "err bad-value ts_rate");
	REPLY(PC_IP, "set ts_rate=900000001", "err bad-value ts_rate");
	REPLY(PC_IP, "set synth_fs=96000", "err bad-value synth_fs");
	REPLY(PC_IP, "set port=6000 ts_rate=x", "err bad-value ts_rate");
	EQU("set is all or nothing", 5004, ctl.cfg.port);
	REPLY(PC_IP, "set port=6000 format=rtx ts_rate=20000000 rtx_mbps=100 delay_ms=250 "
	      "synth_fs=44100 source=pl",
	      "ok set port=6000 format=rtx source=pl ts_rate=20000000 rtx_mbps=100 delay_ms=250 "
	      "synth_fs=44100 mode=audio bitrate=240000000 rc=cbr qp_min=10 qp_max=51 idr=10 range=full frames=half in_range=auto");
	REPLY(PC_IP, "set source=synth", "ok set port=6000 format=rtx source=synth ts_rate=20000000 "
	      "rtx_mbps=100 delay_ms=250 synth_fs=44100 mode=audio bitrate=240000000 rc=cbr qp_min=10 qp_max=51 idr=10 range=full frames=half in_range=auto");
	/* Phase 7: mode A keys */
	REPLY(PC_IP, "set mode=b", "err bad-value mode (mode b is parked)");
	REPLY(PC_IP, "set mode=x", "err bad-value mode");
	REPLY(PC_IP, "set bitrate=999999", "err bad-value bitrate");
	REPLY(PC_IP, "set bitrate=241M", "err bad-value bitrate");
	REPLY(PC_IP, "set bitrate=5000000000", "err bad-value bitrate");
	REPLY(PC_IP, "set bitrate=M", "err bad-value bitrate");
	REPLY(PC_IP, "set rc=abr", "err bad-value rc");
	REPLY(PC_IP, "set qp_min=52", "err bad-value qp_min");
	REPLY(PC_IP, "set qp_max=-1", "err bad-value qp_max");
	REPLY(PC_IP, "set qp_min=30 qp_max=20", "err bad-value qp_min>qp_max");
	REPLY(PC_IP, "set idr=0", "err bad-value idr");
	REPLY(PC_IP, "set idr=601", "err bad-value idr");
	REPLY(PC_IP, "set range=tv", "err bad-value range");
	REPLY(PC_IP, "set delay_ms=9", "err bad-value delay_ms");
	EQU("mode A errors change nothing", CFG_MODE_AUDIO, ctl.cfg.mode);
	REPLY(PC_IP, "set mode=a bitrate=20M rc=vbr qp_min=18 qp_max=40 idr=1 range=limited "
	      "delay_ms=auto",
	      "ok set port=6000 format=rtx source=synth ts_rate=20000000 rtx_mbps=100 delay_ms=auto "
	      "synth_fs=44100 mode=a bitrate=20000000 rc=vbr qp_min=18 qp_max=40 idr=1 range=limited frames=half in_range=auto");
	REPLY(PC_IP, "set frames=all", "ok set port=6000 format=rtx source=synth ts_rate=20000000 rtx_mbps=100 "
	      "delay_ms=auto synth_fs=44100 mode=a bitrate=20000000 rc=vbr qp_min=18 qp_max=40 idr=1 range=limited frames=all in_range=auto");
	REPLY(PC_IP, "set frames=60", "err bad-value frames");
	REPLY(PC_IP, "set frames=half", "ok set port=6000 format=rtx source=synth ts_rate=20000000 rtx_mbps=100 "
	      "delay_ms=auto synth_fs=44100 mode=a bitrate=20000000 rc=vbr qp_min=18 qp_max=40 idr=1 range=limited frames=half in_range=auto");
	REPLY(PC_IP, "set in_range=full", "ok set port=6000 format=rtx source=synth ts_rate=20000000 rtx_mbps=100 "
	      "delay_ms=auto synth_fs=44100 mode=a bitrate=20000000 rc=vbr qp_min=18 qp_max=40 idr=1 range=limited frames=half in_range=full");
	EQU("in_range=full", CFG_IN_RANGE_FULL, ctl.cfg.in_range);
	REPLY(PC_IP, "set in_range=limited", "ok set port=6000 format=rtx source=synth ts_rate=20000000 rtx_mbps=100 "
	      "delay_ms=auto synth_fs=44100 mode=a bitrate=20000000 rc=vbr qp_min=18 qp_max=40 idr=1 range=limited frames=half in_range=limited");
	EQU("in_range=limited", CFG_IN_RANGE_LIM, ctl.cfg.in_range);
	REPLY(PC_IP, "set in_range=yes", "err bad-value in_range");
	REPLY(PC_IP, "set in_range=", "err bad-value in_range");
	EQU("bad in_range changes nothing", CFG_IN_RANGE_LIM, ctl.cfg.in_range);
	REPLY(PC_IP, "set in_range=auto", "ok set port=6000 format=rtx source=synth ts_rate=20000000 rtx_mbps=100 "
	      "delay_ms=auto synth_fs=44100 mode=a bitrate=20000000 rc=vbr qp_min=18 qp_max=40 idr=1 range=limited frames=half in_range=auto");
	EQU("in_range=auto", CFG_IN_RANGE_AUTO, ctl.cfg.in_range);
	REPLY(PC_IP, "set bitrate=500k", "err bad-value bitrate");
	REPLY(PC_IP, "set bitrate=1500k idr=30 rc=cbr range=full mode=audio delay_ms=250",
	      "ok set port=6000 format=rtx source=synth ts_rate=20000000 rtx_mbps=100 delay_ms=250 "
	      "synth_fs=44100 mode=audio bitrate=1500000 rc=cbr qp_min=18 qp_max=40 idr=30 range=full frames=half in_range=auto");
	REPLY(PC_IP, "set bitrate=240000000 qp_min=51 qp_max=51",
	      "ok set port=6000 format=rtx source=synth ts_rate=20000000 rtx_mbps=100 delay_ms=250 "
	      "synth_fs=44100 mode=audio bitrate=240000000 rc=cbr qp_min=51 qp_max=51 idr=30 range=full frames=half in_range=auto");
	REPLY(PC_IP, "set qp_min=10 qp_max=51 idr=10",
	      "ok set port=6000 format=rtx source=synth ts_rate=20000000 rtx_mbps=100 delay_ms=250 "
	      "synth_fs=44100 mode=audio bitrate=240000000 rc=cbr qp_min=10 qp_max=51 idr=10 range=full frames=half in_range=auto");
	REPLY(PC_IP, "nack 5", "err idle");
	REPLY(PC_IP, "start", "ok start 192.168.2.100:6000 rtx");
	EQU("start uses set format", CFG_FMT_RTX, st_fmt);
	REPLY(PC_IP, "start 7000 ts", "ok start 192.168.2.100:7000 ts");
	EQU("start format arg", CFG_FMT_TS, st_fmt);
	EQU("start port arg", 7000, st_port);
	EQU("start args don't change the settings", 6000, ctl.cfg.port);
	REPLY(PC_IP, "nack 5", "err not-rtx");
	REPLY(PC_IP, "start test", "ok start 192.168.2.100:6000 test");
	REPLY(PC_IP, "start rtx", "ok start 192.168.2.100:6000 rtx");
	REPLY(PC_IP, "start ts 7000", "err bad-port");
	REPLY(PC_IP, "start rtx rtx", "err bad-format");
	REPLY(PC_IP, "start 7000 mp4", "err bad-format");
	REPLY(PC_IP, "start 7000 rtx", "ok start 192.168.2.100:7000 rtx");
	REPLY(PC_IP + 1, "nack 5", "err not-owner");
	nack_calls = 0;
	REPLY(PC_IP, "nack 5", "ok nack queued=1 expired=0");
	EQU("nack first", 5, nack_first);
	EQU("nack default count", 1, nack_count);
	REPLY(PC_IP, "nack 4294967295 3", "ok nack queued=3 expired=0");
	EQU("nack 32-bit first", 0xFFFFFFFFu, nack_first);
	REPLY(PC_IP, "nack 10 2 20 500 30 0", "ok nack queued=102 expired=400");
	EQU("nack ranges (count 0 skipped)", 4, nack_calls);
	REPLY(PC_IP, "nack 10 2 20", "err bad-request");
	REPLY(PC_IP, "nack x", "err bad-request");
	REPLY(PC_IP, "nack", "err bad-request");
	REPLY(PC_IP, "nack 1 1 2 1 3 1 4 1 5 1 6 1 7 1 8 1 9 1 10 1 11 1 12 1 13 1 14 1 15 1 16 1 17 1",
	      "err bad-request");
	now += 4900;
	REPLY(PC_IP, "nack 1", "ok nack queued=1 expired=0");
	now += 4900;
	EQU("a nack counts as keepalive", 0, ctrl_poll(&ctl, now));
	REPLY(PC_IP, "stop", "ok stop");
}

static void inet_tests(void)
{
	/* checksum */
	EQU("wikipedia IPv4 header checksum", 0xb861, csum_fold(csum_add(0, v_wiki_iphdr, 20)));
	uint8_t odd[3] = { 0x01, 0x02, 0x03 };
	EQU("odd-length checksum", (uint16_t)~(0x0102 + 0x0300), csum_fold(csum_add(0, odd, 3)));

	net_init(&nt, board_mac, BOARD_IP, 0xFFFFFF00u);
	nt.tx = cap_tx;
	nt.udp_rx = udp_rx;
	nt.udp_csum_hw = 0;
	static const struct ctrl_ops ops = { 0, s_start, s_stop, s_status, s_nack };
	ctrl_init(&ctl, &ops);
	now = 5000;

	input(v_arp_req, sizeof v_arp_req);
	FRAME_EQ("ARP reply", v_arp_rep);
	CHECK("ARP learned the requester", arp_lookup(&nt, PC_IP) &&
	      memcmp(arp_lookup(&nt, PC_IP), pc_mac, 6) == 0);
	input(v_arp_other, sizeof v_arp_other);
	EQU("no reply to ARP for another IP", 0, n_out);

	n_out = 0;
	arp_send_request(&nt, PC_IP);
	FRAME_EQ("ARP request", v_arp_who_pc);

	nt.ip_id = 0x0101;
	input(v_ping_req, sizeof v_ping_req);
	FRAME_EQ("ICMP echo reply", v_ping_rep);
	nt.ip_id = 0x0102;
	input(v_ping_pad_req, sizeof v_ping_pad_req);
	FRAME_EQ("ICMP echo reply to a padded frame", v_ping_pad_rep);

	struct net_counters c0 = nt.c;
	input(v_ping_badcsum, sizeof v_ping_badcsum);
	EQU("bad IP checksum: no reply", 0, n_out);
	EQU("bad IP checksum counted", c0.d_ip_csum + 1, nt.c.d_ip_csum);
	input(v_ping_otherip, sizeof v_ping_otherip);
	EQU("other IP: no reply", 0, n_out);
	EQU("other IP counted", c0.d_not_us + 1, nt.c.d_not_us);
	input(v_ping_frag, sizeof v_ping_frag);
	EQU("fragment: no reply", 0, n_out);
	EQU("fragment counted", c0.d_ip_frag + 1, nt.c.d_ip_frag);
	input(v_ping_bcast, sizeof v_ping_bcast);
	EQU("broadcast ping: no reply", 0, n_out);
	input(v_ping_badicmp, sizeof v_ping_badicmp);
	EQU("bad ICMP checksum: no reply", 0, n_out);
	EQU("ICMP drops counted", c0.d_icmp + 2, nt.c.d_icmp);
	input(v_ipv6, sizeof v_ipv6);
	EQU("IPv6 dropped", c0.d_ethertype + 1, nt.c.d_ethertype);
	input(v_tcp_syn, sizeof v_tcp_syn);
	EQU("TCP dropped", c0.d_proto + 1, nt.c.d_proto);
	EQU("TCP: no reply", 0, n_out);
	input(v_arp_req, 10);
	EQU("short frame dropped", c0.d_short + 1, nt.c.d_short);
	input(v_udp_closed, sizeof v_udp_closed);
	EQU("closed UDP port: no reply", 0, n_out);
	EQU("closed UDP port counted", c0.d_udp_port + 1, nt.c.d_udp_port);
	input(v_ctl_badudp, sizeof v_ctl_badudp);
	EQU("bad UDP checksum: no reply", 0, n_out);
	EQU("bad UDP checksum counted", c0.d_udp_csum + 1, nt.c.d_udp_csum);

	nt.ip_id = 0x0201;
	input(v_ctl_start, sizeof v_ctl_start);
	FRAME_EQ("control reply, software UDP checksum", v_ctl_start_rep_sw);
	EQU("start port from the datagram", 6000, st_port);
	nt.udp_csum_hw = 1;
	nt.ip_id = 0x0201;
	input(v_ctl_start, sizeof v_ctl_start);
	FRAME_EQ("control reply, checksum left to the GEM", v_ctl_start_rep_hw);
	nt.udp_csum_hw = 0;
	input(v_ctl_nocsum, sizeof v_ctl_nocsum);
	EQU("UDP without checksum accepted", 1, n_out);

	/* stream headers: what stream.c builds in the header buffer */
	uint8_t h[64];
	nt.ip_id = 0x0301;
	net_udp_headers(&nt, h, pc_mac, PC_IP, 5004, 5004, TPUT_HDR + TPUT_PLEN);
	tput_hdr(h + UDP_HDRS, TPUT_SEQ, TPUT_OFF, TPUT_TUS);
	checks++;
	if (memcmp(h, v_tput_hdrs, sizeof v_tput_hdrs)) {
		fails++;
		printf("FAIL stream headers\n");
		dump("want", v_tput_hdrs, sizeof v_tput_hdrs);
		dump("got", h, sizeof v_tput_hdrs);
	}
	/* the same datagram, payload from a host copy of the pattern area, software checksum */
	static uint32_t pattern[4096];
	for (uint32_t i = 0; i < 4096; i++)
		pattern[i] = tput_word(i);
	static uint8_t f[1600];
	memcpy(f, h, UDP_HDRS + TPUT_HDR);
	for (unsigned i = 0; i < TPUT_PLEN; i++) {      /* little-endian words, as the ARM stores */
		uint32_t a = TPUT_OFF + i;
		f[UDP_HDRS + TPUT_HDR + i] = (uint8_t)(pattern[a / 4] >> (8 * (a % 4)));
	}
	build_udp(f + ETH_HLEN + IP_HLEN, BOARD_IP, PC_IP, 5004, 5004, f + UDP_HDRS,
	          TPUT_HDR + TPUT_PLEN);
	checks++;
	if (sizeof v_tput_full_sw != UDP_HDRS + TPUT_HDR + TPUT_PLEN ||
	    memcmp(f, v_tput_full_sw, sizeof v_tput_full_sw)) {
		fails++;
		printf("FAIL stream datagram with software UDP checksum (want 0x%02x%02x got 0x%02x%02x)\n",
		       v_tput_full_sw[40], v_tput_full_sw[41], f[40], f[41]);
	}

	/* ARP cache: aging and replacement of the oldest entry */
	net_init(&nt, board_mac, BOARD_IP, 0xFFFFFF00u);
	nt.now_ms = 0;
	for (uint32_t i = 0; i < ARP_CACHE_N; i++) {
		nt.now_ms = i * 10;
		arp_learn(&nt, PC_IP + i, pc_mac);
	}
	nt.now_ms = 1000;
	arp_learn(&nt, PC_IP + 100, pc_mac);
	CHECK("ARP: new entry present", arp_lookup(&nt, PC_IP + 100) != 0);
	CHECK("ARP: oldest entry replaced", arp_lookup(&nt, PC_IP) == 0);
	CHECK("ARP: second oldest kept", arp_lookup(&nt, PC_IP + 1) != 0);
	nt.now_ms = 1000 + ARP_MAX_AGE_MS + 1;
	CHECK("ARP: entry expires", arp_lookup(&nt, PC_IP + 100) == 0);
	static const uint8_t mcast[6] = { 0x01, 0, 0x5e, 0, 0, 1 };
	arp_learn(&nt, PC_IP + 200, mcast);
	CHECK("ARP: multicast MAC not learned", arp_lookup(&nt, PC_IP + 200) == 0);
}

static void ring_tests(void)
{
	EQU("ring free empty", 511, ring_free(0, 0, 512));
	EQU("ring free after 2", 509, ring_free(2, 0, 512));
	EQU("ring free full", 0, ring_free(511, 0, 512));
	EQU("ring used across 2^32 wrap", 6, ring_used(3u, 0xFFFFFFFDu));
	EQU("ring free across wrap", 505, ring_free(3u, 0xFFFFFFFDu, 512));
	EQU("slot across wrap", 511, ring_slot(0xFFFFFFFFu, 512));
	EQU("slot 512 -> 0", 0, ring_slot(512, 512));
	CHECK("last slot has wrap", ring_is_last(511, 512) && ring_is_last(1023, 512) &&
	      !ring_is_last(510, 512) && !ring_is_last(512, 512));
	EQU("txd_ctrl header", 58u, txd_ctrl(58, 0, 0));
	EQU("txd_ctrl last+wrap", 1456u | (1u << 15) | (1u << 30), txd_ctrl(1456, 1, 1));
	EQU("txd_ctrl masks length", 0x3FFFu, txd_ctrl(0xFFFF, 0, 0));
	EQU("rxd_addr wrap", 0x00200602u, rxd_addr(0x00200600u, 1));
	EQU("rxd_addr clears own", 0x00200600u, rxd_addr(0x00200601u, 0));
	/* a 2-descriptor frame per slot pair fills 255 frames into 512 slots (1 kept empty) */
	uint32_t head = 0, tail = 0, frames = 0;
	while (ring_free(head, tail, 512) >= 2) {
		head += 2;
		frames++;
	}
	EQU("2-desc frames in a 512 ring", 255, frames);
	EQU("pattern offset step", 1456, tput_next_offset(0, 1456, 1u << 20));
	EQU("pattern offset step rounds to words", 8, tput_next_offset(0, 5, 1u << 20));
	EQU("pattern offset wraps", 0, tput_next_offset((1u << 20) - 2000, 1456, 1u << 20));
	uint32_t off = 0, maxend = 0;
	for (int i = 0; i < 100000; i++) {
		off = tput_next_offset(off, 1456, 1u << 20);
		if (off + 1456 > maxend)
			maxend = off + 1456;
	}
	CHECK("pattern offsets stay inside the area", maxend <= (1u << 20));
	EQU("pattern word 1", 0x9E3779B1u, tput_word(1));
}

static void mii_tests(void)
{
	struct link l;
	/* 1000BASE-T full: we advertise 1000F/H, partner 1000F */
	CHECK("resolve 1000F", mii_resolve(0x796d, 0x01e1, 0xc1e1, 0x0300, 0x3800, &l) &&
	      l.up && l.mbps == 1000 && l.full);
	CHECK("resolve 100F (partner 100 only)", mii_resolve(0x796d, 0x01e1, 0x41e1, 0x0300, 0x0000, &l)
	      && l.mbps == 100 && l.full);
	CHECK("resolve 10H", mii_resolve(0x796d, 0x01e1, 0x4021, 0x0300, 0, &l) && l.mbps == 10 &&
	      !l.full);
	CHECK("AN not complete", !mii_resolve(0x7949, 0x01e1, 0, 0x0300, 0, &l) && !l.up);
	CHECK("PHYSR 1000F up", rtl_physr_decode(0xbc00, &l) && l.up && l.mbps == 1000 && l.full);
	CHECK("PHYSR 100F up", rtl_physr_decode(0x6c00, &l) && l.up && l.mbps == 100 && l.full);
	CHECK("PHYSR 10H up", rtl_physr_decode(0x0c00, &l) && l.up && l.mbps == 10 && !l.full);
	CHECK("PHYSR unresolved", !rtl_physr_decode(0x0000, &l) && !l.up);
	EQU("delay both", 0x3800u | 0x0123u, rtl_delay_reg(0x0123, DLY_BOTH));
	EQU("delay none", 0x2000u, rtl_delay_reg(0x1800, DLY_NONE));
	EQU("delay tx", 0x3000u, rtl_delay_reg(0x0000, DLY_TX));
	EQU("delay rx", 0x2800u, rtl_delay_reg(0x0000, DLY_RX));
	EQU("delay strap clears force", 0x0005u, rtl_delay_reg(0x3805, DLY_STRAP));
	for (int m = 0; m < DLY_N; m++)
		EQU("delay mode round trip", (unsigned)m, rtl_delay_mode(rtl_delay_reg(0x0040, (enum rgmii_delay)m)));
	EQU("parse delay both", DLY_BOTH, rgmii_delay_parse("both", 4));
	EQU("parse delay strap", DLY_STRAP, rgmii_delay_parse("strap x", 5));
	EQU("parse delay bogus", (unsigned long long)-1, (unsigned long long)rgmii_delay_parse("bo", 2));
}

static void clk_util_tests(void)
{
	uint32_t d0 = 0, d1 = 0;
	EQU("GEM 125 MHz", 125000000u, clk_gem_divisors(1000000000u, 125000000u, &d0, &d1));
	EQU("GEM 125 MHz divisors = ps7_init (8 x 1)", 8 * 1, d0 * d1);
	EQU("GEM 125 MHz DIVISOR0 = ps7_init", 8, d0);
	EQU("GEM 25 MHz", 25000000u, clk_gem_divisors(1000000000u, 25000000u, &d0, &d1));
	EQU("GEM 25 MHz product", 40, d0 * d1);
	EQU("GEM 2.5 MHz", 2500000u, clk_gem_divisors(1000000000u, 2500000u, &d0, &d1));
	EQU("GEM 2.5 MHz product", 400, d0 * d1);
	uint32_t mdc = 0;
	EQU("MDC code for CPU_1x 108.3 MHz (/48)", 3, clk_mdc_div(108333333u, &mdc));
	CHECK("MDC <= 2.5 MHz", mdc <= 2500000u && mdc > 2000000u);
	EQU("MDC code for 20 MHz (/8)", 0, clk_mdc_div(20000000u, &mdc));

	uint32_t ip = 0, v = 0;
	char b[20];
	EQU("parse_ip length", 13, parse_ip("192.168.2.254", &ip));
	EQU("parse_ip value", 0xC0A802FEu, ip);
	EQU("parse_ip stops at space", 13, parse_ip("192.168.2.100 5004", &ip));
	EQU("parse_ip rejects 256", 0, parse_ip("192.168.1.256", &ip));
	EQU("parse_ip rejects 3 parts", 0, parse_ip("192.168.1", &ip));
	EQU("parse_ip rejects 1234", 0, parse_ip("1.2.3.1234", &ip));
	CHECK("fmt_ip", strcmp(fmt_ip(b, 0xC0A80264u), "192.168.2.100") == 0);
	CHECK("fmt_ip 0", strcmp(fmt_ip(b, 0), "0.0.0.0") == 0);
	CHECK("fmt_mac", strcmp(fmt_mac(b, board_mac), "02:5a:31:00:00:01") == 0);
	EQU("parse_uint", 4, parse_uint("5004", &v));
	EQU("parse_uint value", 5004, v);
	EQU("parse_uint hex", 6, parse_uint("0x1c00", &v));
	EQU("parse_uint hex value", 0x1c00, v);
	EQU("parse_uint overflow", 0, parse_uint("4294967296", &v));
	EQU("parse_uint empty", 0, parse_uint("x", &v));

	uint8_t m[6];
	mac_derive_laa(m, v_laa_seed, sizeof v_laa_seed);
	CHECK("LAA MAC from seed = Python FNV-1a", memcmp(m, v_laa_mac, 6) == 0);
	CHECK("LAA MAC is unicast + locally administered", (m[0] & 3) == 2 && mac_valid_unicast(m));
	static const uint8_t ff[6] = { 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }, z[6] = { 0 };
	CHECK("unprogrammed OTP (ff) is not a MAC", !mac_valid_unicast(ff));
	CHECK("zero MAC invalid", !mac_valid_unicast(z));
	CHECK("Xilinx OUI MAC valid", mac_valid_unicast((const uint8_t[6]){ 0x00, 0x0a, 0x35, 1, 2, 3 }));
}

void net_tests(void);
void net_tests(void)
{
	inet_tests();
	ctrl_tests();
	ring_tests();
	mii_tests();
	clk_util_tests();
}
