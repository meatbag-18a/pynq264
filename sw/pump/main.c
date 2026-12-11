/* sw/pump: bare-metal application for CPU0 (PLAN.md §6). This is the Phase 0 §5 skeleton:
 * MMU + caches, GIC, timers and a UART0 console. The GEM/UDP pump comes next. */
#include <stdint.h>
#include "cache.h"
#include "clk.h"
#include "gic.h"
#include "timer.h"
#include "uart.h"
#include "zynq.h"

#ifndef BUILD_ID
#define BUILD_ID "unknown"
#endif
#ifndef BUILD_DATE
#define BUILD_DATE "unknown"
#endif

#define DEVCFG_MCTRL 0xF8007080u

extern char _start[], __image_end[];
static struct ps_clocks clk;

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

static unsigned mhz(uint32_t hz) { return (hz + 500000u) / 1000000u; }

int main(void)
{
	mmu_cache_init();

	clk_compute(&clk, PS_CLK_HZ, REG(ARM_PLL_CTRL), REG(DDR_PLL_CTRL), REG(IO_PLL_CTRL),
	            REG(ARM_CLK_CTRL), REG(CLK_621_TRUE), REG(UART_CLK_CTRL));
	unsigned baud = uart_init(clk.uart_ref, 115200);

	printf("\nhello\n");
	printf("pump %s (built %s)\n", BUILD_ID, BUILD_DATE);
	printf("  CPU %u MHz (ARM PLL %u, DDR PLL %u, IO PLL %u MHz), CPU_3x2x %u MHz\n",
	       mhz(clk.cpu_6x4x), mhz(clk.arm_pll), mhz(clk.ddr_pll), mhz(clk.io_pll),
	       mhz(clk.cpu_3x2x));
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

	printf("ready: characters typed here are echoed; uptime every 10 s\n");
	uint32_t next = ticks + 10 * TICK_HZ;
	for (;;) {
		int c = uart_getc();
		if (c >= 0)
			uart_putc(c == '\r' ? '\n' : (char)c);
		if ((int32_t)(ticks - next) >= 0) {
			next += 10 * TICK_HZ;
			uint32_t isr = uart_isr();
			printf("uptime %u s, ticks %u, spurious IRQs %u, rx %u bytes (SR 0x%03x ISR 0x%04x)\n",
			       U(timer_us() / 1000000u), U(ticks), U(gic_spurious), U(uart_rx_count),
			       U(uart_sr()), U(isr));
		}
	}
}
