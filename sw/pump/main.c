/* sw/pump: bare-metal application for CPU0 (PLAN.md §6). Phase 0 §5: MMU + caches, GIC,
 * timers, a UART0 console (console.c), and GEM0 networking: RTL8211E bring-up, ARP/ICMP, the
 * UDP control port 5000 (ctrl.c) and a zero-copy UDP stream from DDR (stream.c). Everything
 * network-side is polled from the main loop below (README: "Networking"). */
#include <stdint.h>
#include "app.h"
#include "cache.h"
#include "clk.h"
#include "console.h"
#include "fmt.h"
#include "gem.h"
#include "gic.h"
#include "mac.h"
#include "phy.h"
#include "stream.h"
#include "capture.h"
#include "tsnet.h"
#include "timer.h"
#include "uart.h"
#include "util.h"
#include "zynq.h"

#ifndef BUILD_ID
#define BUILD_ID "unknown"
#endif
#ifndef BUILD_DATE
#define BUILD_DATE "unknown"
#endif

#define DEVCFG_MCTRL 0xF8007080u

extern char _start[], __image_end[];
struct ps_clocks clk;
struct net netif;
struct ctrl ctl;
uint8_t board_mac_addr[6];
struct mac_info mac_info;

/* uint32_t is `long` in arm-none-eabi: cast for %u/%x */
#define U(x) ((unsigned)(x))

void fault_report(uint32_t type, const uint32_t *regs, uint32_t spsr);
void fault_report(uint32_t type, const uint32_t *regs, uint32_t spsr)
{
	static const char *const name[] = { "?", "undefined instruction", "SVC", "prefetch abort",
	                                    "data abort", "FIQ" };
	uint32_t dfsr, dfar, ifsr, ifar;
	__asm__ volatile("mrc p15, 0, %0, c5, c0, 0" : "=r"(dfsr));
	__asm__ volatile("mrc p15, 0, %0, c6, c0, 0" : "=r"(dfar));
	__asm__ volatile("mrc p15, 0, %0, c5, c0, 1" : "=r"(ifsr));
	__asm__ volatile("mrc p15, 0, %0, c6, c0, 2" : "=r"(ifar));
	printf("\n*** %s: lr 0x%08x spsr 0x%08x\n", name[type < 6 ? type : 0], U(regs[13]), U(spsr));
	printf("    DFSR 0x%08x DFAR 0x%08x IFSR 0x%08x IFAR 0x%08x\n", U(dfsr), U(dfar), U(ifsr), U(ifar));
	for (int i = 0; i < 13; i++)
		printf("    r%-2d 0x%08x%s", i, U(regs[i]), i % 4 == 3 ? "\n" : "");
	printf("\n*** stopped\n");
	uart_flush();
	for (;;)
		__asm__ volatile("wfi");
}

/* L1/L2 maintenance check without DMA: a clean pattern A reaches DDR; pattern B written after
 * it stays in the (write-back) caches; invalidating the range must drop B and expose A. */
static uint32_t cbuf[1024] __attribute__((aligned(64)));

static int cache_selftest(void)
{
	uintptr_t a = (uintptr_t)cbuf;
	unsigned bad = 0;
	for (unsigned i = 0; i < 1024; i++)
		cbuf[i] = 0xA5000000u | i;
	dcache_clean_range(a, sizeof cbuf);
	for (unsigned i = 0; i < 1024; i++)
		((volatile uint32_t *)cbuf)[i] = 0x5B000000u | i;
	dcache_invalidate_range(a, sizeof cbuf);
	for (unsigned i = 0; i < 1024; i++)
		if (((volatile uint32_t *)cbuf)[i] != (0xA5000000u | i))
			bad++;
	dcache_flush_range(a, sizeof cbuf);
	return (int)bad;
}

uint32_t now_ms(void) { return ticks; }

static char ipbuf[16];

/* ---- network glue: GEM <-> inet <-> ctrl/stream ---- */

static int net_tx(void *ctx, const uint8_t *frame, unsigned len)
{
	(void)ctx;
	return gem_tx_copy(frame, len);
}

static void rx_frame(void *ctx, const uint8_t *frame, unsigned len)
{
	(void)ctx;
	netif.now_ms = ticks;
	net_input(&netif, frame, len);
}

#define UDP_ECHO_PORT 7

static int udp_rx(void *ctx, const struct net_udp_meta *m, const uint8_t *data, unsigned len)
{
	static char reply[UDP_MAX_PAYLOAD];
	(void)ctx;
	if (m->dst_ip != netif.ip)
		return 0;                       /* no broadcast services */
	if (m->dst_port == CTRL_PORT) {
		unsigned n = ctrl_request(&ctl, m, data, len, ticks, reply, sizeof reply);
		if (n)
			net_udp_send(&netif, m->src_mac, m->src_ip, CTRL_PORT, m->src_port,
			             (const uint8_t *)reply, n);
		return 1;
	}
	if (m->dst_port == UDP_ECHO_PORT) {     /* RFC 862 echo: checks RX + TX checksum paths */
		net_udp_send(&netif, m->src_mac, m->src_ip, UDP_ECHO_PORT, m->src_port, data, len);
		return 1;
	}
	return 0;
}

static const char *ctrl_start(void *ctx, uint32_t ip, const uint8_t mac[6],
                              const struct ctrl_cfg *cfg)
{
	(void)ctx;
	if (!phy.link.up)
		return "link-down";
	if (stream_active() && stream_origin() == ORIGIN_UART)
		return "busy uart-test";
	if (cfg->format == CFG_FMT_TEST) {      /* Phase 0 throughput test stream (tput.h) */
		tsnet_stop("restarted as test stream");
		struct stream_cfg sc = { ip, cfg->port, mac, 0, 0, UDP_MAX_PAYLOAD, ORIGIN_CTRL };
		stream_start(&sc);
		return 0;
	}
	if (stream_active())
		stream_stop("restarted as ts stream");
	return tsnet_start(ip, mac, cfg);
}

static void ctrl_stop(void *ctx, const char *why)
{
	(void)ctx;
	stream_stop(why);
	tsnet_stop(why);
}

static int32_t ctrl_nack(void *ctx, uint32_t first, uint32_t count, uint32_t *expired)
{
	(void)ctx;
	return tsnet_nack(first, count, expired);
}

static unsigned ctrl_status(void *ctx, char *buf, unsigned cap)
{
	char macb[18];
	(void)ctx;
	int n = fmt_snprintf(buf, cap, "build=%s ip=%s mac=%s link=%s speed=%d duplex=%s uptime_s=%u "
	                     "rx_frames=%u tx_frames=%u ",
	                     BUILD_ID, fmt_ip(ipbuf, netif.ip), fmt_mac(macb, netif.mac),
	                     phy.link.up ? "up" : "down", phy.link.mbps,
	                     phy.link.full ? "full" : "half", U(ticks / 1000u),
	                     U(gem_c.rx_frames), U(gem_c.tx_frames));
	if (n < 0 || (unsigned)n >= cap)
		return cap - 1;
	unsigned k = (unsigned)n;
	k += stream_active() ? stream_status(buf + k, cap - k) : tsnet_status(buf + k, cap - k);
	if (k + 2 < cap) {
		buf[k++] = ' ';
		k += capture_status(buf + k, cap - k);
	}
	return k;
}

void net_bringup(int hw_reset)
{
	if (hw_reset) {
		printf("  PHY hardware reset (MIO 9 low 20 ms)\n");
		phy_hw_reset();
	}
	phy.link.up = 0;
	if (phy_scan(1) < 0) {
		printf("  no PHY on MDIO: check the MDIO pins (MIO 52/53) and the PHY reset (MIO 9)\n");
		return;
	}
	if (phy_configure(phy.delay) == 0)
		printf("  RGMII delay: requested %s, ext page 0xA4 reg 28 = 0x%04x (%s); autonegotiating\n",
		       rgmii_delay_name(phy.delay), U(phy.delay_reg),
		       rgmii_delay_name(rtl_delay_mode(phy.delay_reg)));
	else
		printf("  RGMII delay register not accessible (not an RTL8211E?); autonegotiating\n");
}

static void link_poll(void)
{
	if (!phy_poll())
		return;
	if (phy.link.up) {
		uint32_t hz = gem_set_speed(phy.link.mbps, phy.link.full, clk.io_pll);
		printf("link up: %d Mb/s %s duplex; GEM TX clock %u Hz (GEM0_CLK_CTRL 0x%08x), "
		       "RGMII delay %s\n", phy.link.mbps, phy.link.full ? "full" : "half", U(hz),
		       U(REG(0xF8000140u)), rgmii_delay_name(rtl_delay_mode(phy.delay_reg)));
		netif.now_ms = ticks;
		arp_send_request(&netif, netif.ip);   /* gratuitous ARP: announce ourselves */
	} else {
		printf("link down\n");
	}
}

void net_summary(void)
{
	const struct net_counters *c = &netif.c;
	uint32_t drops = c->d_short + c->d_ethertype + c->d_not_us + c->d_arp + c->d_ip_hdr +
	                 c->d_ip_csum + c->d_ip_frag + c->d_proto + c->d_icmp + c->d_udp_csum +
	                 c->d_udp_port;
	printf("net: link %s %d%s, rx %u frames (arp %u, ping %u, udp %u, dropped %u), tx %u frames"
	       " (fail %u), GEM rx fcs %u resource %u overrun %u%s\n",
	       phy.link.up ? "up" : "down", phy.link.mbps, phy.link.full ? "FD" : "HD",
	       U(gem_c.rx_frames), U(c->rx_arp), U(c->rx_icmp_echo), U(c->rx_udp), U(drops),
	       U(gem_c.tx_frames), U(c->tx_fail), U(gem_c.hw_rx_fcs), U(gem_c.hw_rx_resource),
	       U(gem_c.hw_rx_overrun), stream_active() || tsnet_active() ? ", streaming" : "");
}

static void net_start(void)
{
	char macb[18];
	uint32_t mdc_hz = 0, mdc = clk_mdc_div(clk.cpu_1x, &mdc_hz);
	enum mac_source src = board_mac(board_mac_addr, &mac_info);
	printf("network:\n  QSPI flash JEDEC ID %02x %02x %02x%s\n", mac_info.jedec[0],
	       mac_info.jedec[1], mac_info.jedec[2],
	       mac_info.otp_read ? ", OTP read (S25FL-S)" : ", OTP not read");
	printf("  MAC %s: %s\n", fmt_mac(macb, board_mac_addr), mac_source_name(src));
	printf("  GEM0 module id 0x%08x, GEM0_CLK_CTRL 0x%08x, GEM0_RCLK_CTRL 0x%08x, MDC %u kHz\n",
	       U(gem_reg(0xFC)), U(REG(0xF8000140u)), U(REG(0xF8000138u)), U(mdc_hz / 1000u));
	gem_init(board_mac_addr, mdc);
	net_init(&netif, board_mac_addr, BOARD_IP, BOARD_MASK);
	netif.tx = net_tx;
	netif.udp_rx = udp_rx;
	netif.udp_csum_hw = (uint8_t)gem_tx_csum();
	static const struct ctrl_ops ops = { 0, ctrl_start, ctrl_stop, ctrl_status, ctrl_nack };
	ctrl_init(&ctl, &ops);
	stream_init();
	printf("  IP %s/24, control UDP %u, stream to the requester's port (default %u)\n",
	       fmt_ip(ipbuf, netif.ip), CTRL_PORT, STREAM_PORT_DEFAULT);
	net_bringup(1);
}

static unsigned mhz(uint32_t hz) { return (hz + 500000u) / 1000000u; }

/* FCLK0 from ps7_init's 100 MHz to FCLK0_HZ (clk.h), before anything uses the PL. The SPL's
 * ps7_post_config has already released the FPGA resets, and a bitstream may be running, so
 * the PL's FCLK0 logic is held in reset around the change: FPGA_RST_CTRL[0] drives
 * FCLKRESETN[0] low, which every FCLK0 block takes as an asynchronous reset (released
 * through a two-flop synchroniser, rtl/ps7/ps7_mode_a.v), so no flop sees the divider
 * switch outside reset. The waits (256 SLCR reads each, at least one CPU_1x period apiece,
 * so over 2 us: hundreds of FCLK0 periods) let the reset reach the PL before the switch
 * and the new clock settle before the release (no assumption that the divider switch is
 * glitch-free). The other FPGA_RST_CTRL bits are put back as found. */
static void fclk0_init(void)
{
	REG(SLCR_UNLOCK) = SLCR_UNLOCK_KEY;
	uint32_t rst = REG(FPGA_RST_CTRL);
	REG(FPGA_RST_CTRL) = rst | 1u;
	for (int i = 0; i < 256; i++)
		(void)REG(FPGA_RST_CTRL);
	REG(FPGA0_CLK_CTRL) = clk_fpga_ctrl(REG(FPGA0_CLK_CTRL), FCLK0_DIV0, FCLK0_DIV1);
	for (int i = 0; i < 256; i++)
		(void)REG(FPGA0_CLK_CTRL);
	REG(FPGA_RST_CTRL) = rst;
	REG(SLCR_LOCK) = SLCR_LOCK_KEY;
	dsb();
}

int main(void)
{
	mmu_cache_init();
	fclk0_init();

	clk_compute(&clk, PS_CLK_HZ, REG(ARM_PLL_CTRL), REG(DDR_PLL_CTRL), REG(IO_PLL_CTRL),
	            REG(ARM_CLK_CTRL), REG(CLK_621_TRUE), REG(UART_CLK_CTRL));
	unsigned baud = uart_init(clk.uart_ref, 115200);

	printf("\nhello\n");
	printf("pump %s (built %s)\n", BUILD_ID, BUILD_DATE);
	printf("  CPU %u MHz (ARM PLL %u, DDR PLL %u, IO PLL %u MHz), CPU_3x2x %u MHz\n",
	       mhz(clk.cpu_6x4x), mhz(clk.arm_pll), mhz(clk.ddr_pll), mhz(clk.io_pll),
	       mhz(clk.cpu_3x2x));
	printf("  FCLK0 %u kHz (FPGA0_CLK_CTRL 0x%08x)\n", U(clk_fpga_hz(&clk, REG(FPGA0_CLK_CTRL)) / 1000u),
	       U(REG(FPGA0_CLK_CTRL)));
	printf("  UART0 ref %u MHz, %u baud (CD %u, BDIV %u)\n", mhz(clk.uart_ref), baud, U(uart_cd),
	       U(uart_bdiv));
	printf("  IDCODE 0x%08x, silicon rev field %u\n", U(REG(PSS_IDCODE)), U(REG(DEVCFG_MCTRL) >> 28));
	printf("  image %p-%p, SCTLR 0x%08x, L2 %s, OCM_CFG 0x%x, SCU filter 0x%08x\n",
	       (void *)_start, (void *)__image_end, U(sctlr_read()), l2_enabled() ? "on" : "off",
	       U(REG(OCM_CFG)), U(REG(SCU_FILTER_START)));

	gic_init();
	timer_init(clk.cpu_3x2x);
	irq_enable();

	int bad = cache_selftest();
	printf("  cache maintenance self-test: %s (%d words wrong)\n", bad ? "FAIL" : "PASS", bad);

	uint32_t t0 = ticks;
	delay_ms(1000);
	unsigned dt = U(ticks - t0);
	printf("  1000 ms by the global timer = %u private-timer ticks (%u Hz): %s\n", dt, U(TICK_HZ),
	       dt >= 995 && dt <= 1005 ? "PASS" : "FAIL");

	int lb = uart_rx_selftest();
	printf("  UART0 receiver, internal loopback: %s; CR 0x%03x MR 0x%03x MIO14 0x%04x MIO15 0x%04x"
	       " UART_RST 0x%x\n", lb ? "PASS" : "FAIL", U(uart_cr()), U(uart_mr()),
	       U(REG(0xF8000738u)), U(REG(0xF800073Cu)), U(REG(0xF8000228u)));

	net_start();
	uart_buffered(1);
	printf("ready: ping %s; UART commands: type help; heartbeat every 10 s\n",
	       fmt_ip(ipbuf, netif.ip));
	uint32_t next_hb = ticks + 10 * TICK_HZ, next_ms = ticks, next_link = ticks, next_stats = ticks;
	for (;;) {
		uart_poll();
		console_poll();
		gem_rx_poll(rx_frame, 0, 32);
		gem_tx_reclaim();
		stream_poll();
		tsnet_poll();
		uint32_t t = ticks;
		if ((int32_t)(t - next_ms) < 0)
			continue;
		next_ms = t + 1;
		ctrl_poll(&ctl, t);
		if ((int32_t)(t - next_stats) >= 0) {
			next_stats = t + 100;
			gem_stats_poll();
		}
		if ((int32_t)(t - next_link) >= 0) {
			next_link = t + 250;
			link_poll();
		}
		if ((int32_t)(t - next_hb) >= 0) {
			next_hb += 10 * TICK_HZ;
			uint32_t isr = uart_isr();
			printf("uptime %u s, ticks %u, spurious IRQs %u, rx %u bytes (SR 0x%03x ISR 0x%04x)\n",
			       U(timer_us() / 1000000u), U(ticks), U(gic_spurious), U(uart_rx_count),
			       U(uart_sr()), U(isr));
			net_summary();
		}
	}
}
