/* UART0 command line. Characters are echoed; Enter runs the line. See `help`. */
#include "console.h"
#include "app.h"
#include "cache.h"
#include "gem.h"
#include "phy.h"
#include "stream.h"
#include "tsnet.h"
#include "timer.h"
#include "uart.h"
#include "util.h"

#define U(x) ((unsigned)(x))

static char line[128];
static unsigned len;

static void help(void)
{
	printf("commands:\n"
	       "  net                      counters, link, GEM statistics, ARP cache\n"
	       "  phy                      MDIO scan 0-31 and PHY register dump\n"
	       "  mdio <addr> <reg> [val]  clause-22 read (or write) on the MDIO bus\n"
	       "  delay [strap|none|tx|rx|both]  RTL8211E RGMII delays (ext page 0xA4 reg 28),\n"
	       "                           then autonegotiation restart; no argument: show\n"
	       "  an                       restart autonegotiation\n"
	       "  phyreset                 PHY hardware reset (MIO 9), scan, configure\n"
	       "  tput <ip> [port] [s] [mbps] [len]  UDP test stream (5004, 10 s, no cap, 1472)\n"
	       "  stop                     stop the stream (test or TS)\n"
	       "  ts                       TS stream, rtx and audio source counters\n"
	       "  csum [on|off]            GEM TX IP/UDP checksum offload\n"
	       "  mac                      MAC source and the QSPI OTP bytes read\n"
	       "  copybw                   DDR->DDR copy throughput as mode A's TS mux would copy\n"
	       "                           NAL bytes (Phase 7 zero-copy decision); not while streaming\n");
}

/* Phase 7 measurement (docs/phases/07-results.md, "Zero-copy"): what copying the encoder's
 * NAL bytes into the datagram slots costs the CPU. 8 MiB of "ring" at 0x0C000000 (free DDR,
 * README memory map) is invalidated (the PL would have written it), then copied in 184-byte
 * pieces into 188-byte packets of 1344-byte slots at 0x0D000000, which are cleaned, as
 * mux.c + tsnet.c do; also a plain 8 MiB copy. 240 Mb/s of video is 30 MB/s. */
#define BW_SRC   0x0C000000u
#define BW_DST   0x0D000000u
#define BW_BYTES 0x00800000u

static void bw_report(const char *what, uint64_t us, uint32_t bytes)
{
	uint32_t mbs = us ? (uint32_t)((uint64_t)bytes / us) : 0;
	printf("  %-44s %6u us, %4u MB/s, %3u.%u %% CPU at 30 MB/s\n", what, U(us), U(mbs),
	       mbs ? U(3000u / mbs) : 0u, mbs ? U(30000u / mbs % 10u) : 0u);
}

static void cmd_copybw(void)
{
	if (stream_active() || tsnet_active()) {
		printf("stop the stream first\n");
		return;
	}
	uint32_t *w = (uint32_t *)(uintptr_t)BW_SRC;
	for (uint32_t i = 0; i < BW_BYTES / 4; i++)
		w[i] = i * 0x9E3779B1u;
	dcache_flush_range(BW_SRC, BW_BYTES);
	dcache_flush_range(BW_DST, BW_BYTES * 188u / 184u + 4096u);
	uint64_t t = timer_us();
	dcache_invalidate_range(BW_SRC, BW_BYTES);
	uint64_t t_inv = timer_us() - t;
	t = timer_us();
	mem_copy((void *)(uintptr_t)BW_DST, (const void *)(uintptr_t)BW_SRC, BW_BYTES);
	dcache_clean_range(BW_DST, BW_BYTES);
	uint64_t t_cpy = timer_us() - t;
	dcache_invalidate_range(BW_SRC, BW_BYTES);
	t = timer_us();
	const uint8_t *s = (const uint8_t *)(uintptr_t)BW_SRC;
	uint32_t slot = BW_DST, done = 0;
	while (done + 7u * 184u <= BW_BYTES) {
		for (unsigned k = 0; k < 7; k++)
			mem_copy((void *)(uintptr_t)(slot + 188u * k + 4u), s + done + 184u * k, 184u);
		dcache_clean_range(slot, 1316u);
		slot += 1344u;
		done += 7u * 184u;
	}
	uint64_t t_pk = timer_us() - t;
	printf("copybw: %u KiB, CPU %u MHz\n", U(BW_BYTES / 1024u), U(clk.cpu_6x4x / 1000000u));
	bw_report("invalidate the ring (L1+L2 by line)", t_inv, BW_BYTES);
	bw_report("memcpy 8 MiB + clean the destination", t_cpy, BW_BYTES);
	bw_report("184-byte pieces into TS packets + clean slots", t_pk, done);
	bw_report("pieces + the ring invalidation", t_pk + t_inv, done);
}

static void cmd_net(void)
{
	char b[18], ib[16];
	const struct net_counters *c = &netif.c;
	gem_stats_poll();
	printf("MAC %s, IP %s/24, link %s %d Mb/s %s, PHY %d, delay %s, TX csum offload %s\n",
	       fmt_mac(b, netif.mac), fmt_ip(ib, netif.ip), phy.link.up ? "up" : "down",
	       phy.link.mbps, phy.link.full ? "full" : "half", phy.addr,
	       rgmii_delay_name(rtl_delay_mode(phy.delay_reg)), gem_tx_csum() ? "on" : "off");
	printf("rx: %u frames, arp %u, ping %u, udp %u; dropped: short %u ethertype %u not-us %u "
	       "arp %u ip-hdr %u ip-csum %u frag %u proto %u icmp %u udp-csum %u udp-port %u\n",
	       U(c->rx_frames), U(c->rx_arp), U(c->rx_icmp_echo), U(c->rx_udp), U(c->d_short),
	       U(c->d_ethertype), U(c->d_not_us), U(c->d_arp), U(c->d_ip_hdr), U(c->d_ip_csum),
	       U(c->d_ip_frag), U(c->d_proto), U(c->d_icmp), U(c->d_udp_csum), U(c->d_udp_port));
	printf("tx: arp reply %u, arp request %u, ping reply %u, udp %u, failed (ring full) %u\n",
	       U(c->tx_arp_reply), U(c->tx_arp_req), U(c->tx_icmp), U(c->tx_udp), U(c->tx_fail));
	printf("GEM sw: rx %u frames (multi-buffer %u, hw csum ok %u), tx %u frames, ring full %u,"
	       " kicks %u, restarts %u, recoveries %u, desc errors ahb %u retry %u late %u\n",
	       U(gem_c.rx_frames), U(gem_c.rx_multi_buf), U(gem_c.rx_csum_ok), U(gem_c.tx_frames),
	       U(gem_c.tx_full), U(gem_c.tx_kicks), U(gem_c.tx_restarts), U(gem_c.tx_recoveries),
	       U(gem_c.tx_err_ahb), U(gem_c.tx_err_retry), U(gem_c.tx_err_late));
	printf("GEM tx csum status codes 0-7:");
	for (int i = 0; i < 8; i++)
		printf(" %u", U(gem_c.tx_csum_status[i]));
	printf("  (0 ok, 3 not IP, 6 not TCP/UDP, 5/7 errors)\n");
	printf("GEM hw: tx %u frames %llu octets, underrun %u; rx %u frames %llu octets, fcs %u, "
	       "length %u, symbol %u, align %u, resource %u, overrun %u, undersize %u, oversize %u,"
	       " jabber %u, ip-csum %u, udp-csum %u\n",
	       U(gem_c.hw_tx_frames), (unsigned long long)gem_c.hw_tx_octets, U(gem_c.hw_tx_underrun),
	       U(gem_c.hw_rx_frames), (unsigned long long)gem_c.hw_rx_octets, U(gem_c.hw_rx_fcs),
	       U(gem_c.hw_rx_len), U(gem_c.hw_rx_symbol), U(gem_c.hw_rx_align),
	       U(gem_c.hw_rx_resource), U(gem_c.hw_rx_overrun), U(gem_c.hw_rx_undersize),
	       U(gem_c.hw_rx_oversize), U(gem_c.hw_rx_jabber), U(gem_c.hw_rx_ip_csum),
	       U(gem_c.hw_rx_udp_csum));
	printf("GEM status events: rx buffer-not-available %u, rx overrun %u, rx hresp %u, "
	       "tx underrun %u, tx ahb %u, tx hresp %u\n",
	       U(gem_c.rxsr_buf_na), U(gem_c.rxsr_overrun), U(gem_c.rxsr_hresp),
	       U(gem_c.txsr_underrun), U(gem_c.txsr_ahb), U(gem_c.txsr_hresp));
	printf("GEM regs: net_ctrl 0x%08x net_cfg 0x%08x net_status 0x%08x dma_cfg 0x%08x "
	       "tx_status 0x%08x rx_status 0x%08x\n", U(gem_reg(0x0)), U(gem_reg(0x4)),
	       U(gem_reg(0x8)), U(gem_reg(0x10)), U(gem_reg(0x14)), U(gem_reg(0x20)));
	printf("ARP cache:");
	int any = 0;
	for (int i = 0; i < ARP_CACHE_N; i++)
		if (netif.arp[i].ip) {
			char m[18];
			printf(" %s=%s (%u s)", fmt_ip(ib, netif.arp[i].ip), fmt_mac(m, netif.arp[i].mac),
			       U((now_ms() - netif.arp[i].t_ms) / 1000u));
			any = 1;
		}
	printf(any ? "\n" : " empty\n");
	char s[200];
	unsigned n = stream_status(s, sizeof s);
	s[n] = 0;
	printf("stream: %s; control: %u requests, %u errors, %u keepalive timeouts\n", s,
	       U(ctl.n_req), U(ctl.n_err), U(ctl.n_timeouts));
}

/* next argument as a number; returns 0 if absent/invalid */
static int arg_uint(const char **p, uint32_t *v)
{
	const char *s = skip_ws(*p);
	size_t k = word_len(s);
	if (k == 0 || parse_uint(s, v) != k)
		return 0;
	*p = s + k;
	return 1;
}

static void cmd_tput(const char *a)
{
	uint32_t ip = 0, port = STREAM_PORT_DEFAULT, sec = 10, mbps = 0, ln = UDP_MAX_PAYLOAD;
	const char *s = skip_ws(a);
	size_t k = word_len(s);
	if (k == 0 || parse_ip(s, &ip) != k) {
		printf("usage: tput <ip> [port] [seconds] [mbps] [len]\n");
		return;
	}
	a = s + k;
	if (arg_uint(&a, &port) && arg_uint(&a, &sec) && arg_uint(&a, &mbps))
		(void)arg_uint(&a, &ln);
	if (port == 0 || port > 65535 || ln < 16 || ln > UDP_MAX_PAYLOAD) {
		printf("bad port or length (16..%u)\n", U(UDP_MAX_PAYLOAD));
		return;
	}
	if ((ip & BOARD_MASK) != (BOARD_IP & BOARD_MASK)) {
		char ib[16], nb[16];
		printf("%s is not on %s/24 (no gateway)\n", fmt_ip(ib, ip), fmt_ip(nb, BOARD_IP & BOARD_MASK));
		return;
	}
	if (!phy.link.up) {
		printf("link is down\n");
		return;
	}
	if (stream_active() && stream_origin() == ORIGIN_CTRL)
		printf("(replacing the stream started on the control port)\n");
	if (tsnet_active())
		printf("(replacing the TS stream started on the control port)\n");
	tsnet_stop("UART tput");
	struct stream_cfg cfg = { ip, (uint16_t)port, 0, sec, mbps, ln, ORIGIN_UART };
	stream_start(&cfg);
}

static void cmd_mdio(const char *a)
{
	uint32_t addr, reg, val;
	if (!arg_uint(&a, &addr) || !arg_uint(&a, &reg) || addr > 31 || reg > 31) {
		printf("usage: mdio <addr 0-31> <reg 0-31> [value]\n");
		return;
	}
	if (arg_uint(&a, &val)) {
		int r = gem_mdio_write(addr, reg, (uint16_t)val);
		printf("mdio %u reg %u <- 0x%04x%s\n", U(addr), U(reg), U(val & 0xFFFF),
		       r ? " (timeout)" : "");
	} else {
		int v = gem_mdio_read(addr, reg);
		if (v < 0)
			printf("mdio %u reg %u: timeout\n", U(addr), U(reg));
		else
			printf("mdio %u reg %u = 0x%04x\n", U(addr), U(reg), U(v));
	}
}

static void cmd_delay(const char *a)
{
	const char *s = skip_ws(a);
	size_t k = word_len(s);
	if (k) {
		int m = rgmii_delay_parse(s, (unsigned)k);
		if (m < 0) {
			printf("usage: delay [strap|none|tx|rx|both]\n");
			return;
		}
		if (phy_set_delay((enum rgmii_delay)m))
			printf("delay register not accessible\n");
		phy_restart_an();
	}
	uint16_t r = 0;
	if (phy_read_delay(&r) == 0) {
		phy.delay_reg = r;
		printf("RGMII delay: requested %s; ext page 0xA4 reg 28 = 0x%04x -> %s "
		       "(bit 13 force, bit 12 TX delay, bit 11 RX delay)%s\n",
		       rgmii_delay_name(phy.delay), U(r), rgmii_delay_name(rtl_delay_mode(r)),
		       k ? "; autonegotiation restarted" : "");
	} else {
		printf("delay register not accessible (no PHY?)\n");
	}
}

static void cmd_mac(void)
{
	char b[18];
	printf("MAC %s: %s\n", fmt_mac(b, board_mac_addr), mac_source_name(mac_info.source));
	printf("QSPI JEDEC ID %02x %02x %02x\n", mac_info.jedec[0], mac_info.jedec[1],
	       mac_info.jedec[2]);
	if (!mac_info.otp_read) {
		printf("OTP not read (only done on a Spansion S25FL-S, ID 01 20 xx)\n");
		return;
	}
	for (unsigned i = 0; i < sizeof mac_info.otp; i++)
		printf("%s%02x", i % 16 == 0 ? (i ? "\nOTP 0x" : "OTP 0x") : " ", mac_info.otp[i]);
	printf("\n");
}

static void run(char *l)
{
	const char *s = skip_ws(l);
	const char *a = s + word_len(s);
	if (!*s)
		return;
	if (word_is(s, "help") || word_is(s, "?"))
		help();
	else if (word_is(s, "net"))
		cmd_net();
	else if (word_is(s, "phy")) {
		phy_scan(1);
		phy_dump();
	} else if (word_is(s, "mdio"))
		cmd_mdio(a);
	else if (word_is(s, "delay"))
		cmd_delay(a);
	else if (word_is(s, "an")) {
		phy_restart_an();
		printf("autonegotiation restarted\n");
	} else if (word_is(s, "phyreset"))
		net_bringup(1);
	else if (word_is(s, "tput"))
		cmd_tput(a);
	else if (word_is(s, "stop")) {
		if (!stream_active() && !tsnet_active())
			printf("no stream\n");
		stream_stop("UART stop");
		tsnet_stop("UART stop");
	} else if (word_is(s, "ts")) {
		tsnet_report();
	} else if (word_is(s, "csum")) {
		const char *v = skip_ws(a);
		if (word_is(v, "on") || word_is(v, "off")) {
			int on = word_is(v, "on");
			gem_set_tx_csum(on);
			netif.udp_csum_hw = (uint8_t)on;
		}
		printf("TX checksum offload %s (UDP checksums %s)\n", gem_tx_csum() ? "on" : "off",
		       gem_tx_csum() ? "inserted by the GEM" : "by the CPU for replies, 0 in the stream");
	} else if (word_is(s, "mac"))
		cmd_mac();
	else if (word_is(s, "copybw"))
		cmd_copybw();
	else
		printf("unknown command; try help\n");
}

void console_poll(void)
{
	int c;
	while ((c = uart_getc()) >= 0) {
		if (c == '\r' || c == '\n') {
			uart_putc('\n');
			line[len] = 0;
			run(line);
			len = 0;
		} else if (c == 8 || c == 127) {
			if (len) {
				len--;
				uart_puts("\b \b");
			}
		} else if (c >= 0x20 && c < 0x7F && len < sizeof line - 1) {
			line[len++] = (char)c;
			uart_putc((char)c);
		}
	}
}
