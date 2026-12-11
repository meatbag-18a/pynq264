/* Bare-metal DDR memory test for the PYNQ-Z1, run on CPU0 from on-chip RAM over JTAG.
 * Copied unchanged in function from audio-mechanic/pynq/memtest (90e130a): one pass over all
 * 512 MB passed there with 0 errors on this board (2026-12-09).
 *
 * Loaded at 0xFFFF0000 (the OCM block that is always mapped high) by jtag/bringup.sh ddr,
 * after ps7_init has set up the DDR controller. It remaps the rest of the OCM high and sets the
 * SCU filter start to 0, as U-Boot's arch_cpu_init does on Zynq, so the CPU sees all 512 MB of
 * DDR from address 0. MMU and caches stay off: every access goes to the DDR chip.
 *
 * Progress and results live in `struct result` at RESULT_ADDR (OCM), which the host polls over
 * the AHB-AP while the test runs. Nothing is printed: there is no UART set up for this.
 */
#include <stdint.h>

#define DDR_BASE    0x00000000u
#define DDR_SIZE    0x20000000u          /* 512 MB: IS43TR16256A, 16-bit bus */
#define RESULT_ADDR 0xFFFFC000u
#define MAGIC_RUN   0x4D454D52u          /* "MEMR" */
#define MAGIC_DONE  0x4D454D44u          /* "MEMD" */
#define NTESTS      10

#define REG(a) (*(volatile uint32_t *)(a))

struct result {
	uint32_t magic;          /* MAGIC_RUN while running, MAGIC_DONE at the end */
	uint32_t test;           /* test number in progress */
	uint32_t addr;           /* address in progress (coarse) */
	uint32_t passes;         /* completed full passes (the host may ask for more) */
	uint32_t want_passes;    /* set by the host before starting; 0 means 1 */
	uint32_t errors[NTESTS];
	uint32_t first_addr[NTESTS];
	uint32_t first_want[NTESTS];
	uint32_t first_got[NTESTS];
	uint32_t ocm_cfg, scu_filter_start;
};

static volatile struct result *const R = (volatile struct result *)RESULT_ADDR;

static void fail(int t, uint32_t addr, uint32_t want, uint32_t got)
{
	if (R->errors[t]++ == 0) {
		R->first_addr[t] = addr;
		R->first_want[t] = want;
		R->first_got[t] = got;
	}
}

static inline uint32_t lfsr(uint32_t x)  /* xorshift32 */
{
	x ^= x << 13;
	x ^= x >> 17;
	x ^= x << 5;
	return x;
}

/* 0: data bus, walking ones and zeros at three addresses */
static void t_databus(void)
{
	static const uint32_t at[] = { DDR_BASE, DDR_BASE + DDR_SIZE / 2 + 0x40, DDR_BASE + DDR_SIZE - 4 };
	for (unsigned i = 0; i < 3; i++) {
		volatile uint32_t *p = (volatile uint32_t *)at[i];
		for (int b = 0; b < 32; b++) {
			uint32_t v = 1u << b;
			*p = v;
			uint32_t g = *p;
			if (g != v) fail(0, at[i], v, g);
			*p = ~v;
			g = *p;
			if (g != ~v) fail(0, at[i], ~v, g);
		}
	}
}

/* 1: address bus: every power-of-two word offset must be a distinct location */
static void t_addrbus(void)
{
	volatile uint32_t *m = (volatile uint32_t *)DDR_BASE;
	const uint32_t words = DDR_SIZE / 4, pat = 0xAAAAAAAAu, anti = 0x55555555u;
	for (uint32_t o = 1; o < words; o <<= 1) m[o] = pat;
	m[0] = anti;
	for (uint32_t o = 1; o < words; o <<= 1)
		if (m[o] != pat) fail(1, DDR_BASE + o * 4, pat, m[o]);
	m[0] = pat;
	for (uint32_t t = 1; t < words; t <<= 1) {
		m[t] = anti;
		if (m[0] != pat) fail(1, DDR_BASE, pat, m[0]);
		for (uint32_t o = 1; o < words; o <<= 1)
			if (o != t && m[o] != pat) fail(1, DDR_BASE + o * 4, pat, m[o]);
		m[t] = pat;
	}
}

/* 2: byte and halfword writes (data-mask pins), on the first and last MB */
static void t_lanes(void)
{
	const uint32_t regions[2] = { DDR_BASE, DDR_BASE + DDR_SIZE - 0x100000 };
	for (int r = 0; r < 2; r++) {
		volatile uint32_t *w = (volatile uint32_t *)regions[r];
		volatile uint8_t *b = (volatile uint8_t *)regions[r];
		volatile uint16_t *h = (volatile uint16_t *)regions[r];
		const uint32_t n = 0x100000 / 4;
		for (uint32_t i = 0; i < n; i++) w[i] = 0;
		for (uint32_t i = 0; i < n * 4; i++) b[i] = (uint8_t)(i * 7 + 1);
		for (uint32_t i = 0; i < n; i++) {
			uint32_t want = 0;
			for (int k = 3; k >= 0; k--) want = (want << 8) | (uint8_t)((i * 4 + k) * 7 + 1);
			if (w[i] != want) fail(2, regions[r] + i * 4, want, w[i]);
		}
		for (uint32_t i = 0; i < n * 2; i++) h[i] = (uint16_t)(i * 0x9E37 + 3);
		for (uint32_t i = 0; i < n; i++) {
			uint32_t want = ((uint32_t)(uint16_t)((i * 2 + 1) * 0x9E37 + 3) << 16) |
			                (uint16_t)((i * 2) * 0x9E37 + 3);
			if (w[i] != want) fail(2, regions[r] + i * 4, want, w[i]);
		}
	}
}

/* Full-array tests: write a pattern to every word, then read it all back.
 * kind: 0 address, 1 ~address, 2 checkerboard, 3 inverse checkerboard, 4/5 pseudo-random */
static uint32_t pattern(int kind, uint32_t a, uint32_t *x)
{
	switch (kind) {
	case 0: return a;
	case 1: return ~a;
	case 2: return (a & 4) ? 0x55555555u : 0xAAAAAAAAu;
	case 3: return (a & 4) ? 0xAAAAAAAAu : 0x55555555u;
	default: *x = lfsr(*x); return *x;
	}
}

static void t_full(int t, int kind, uint32_t seed)
{
	uint32_t x = seed;
	for (uint32_t a = DDR_BASE; a < DDR_BASE + DDR_SIZE; a += 4) {
		REG(a) = pattern(kind, a, &x);
		if ((a & 0xFFFFF) == 0) R->addr = a;
	}
	x = seed;
	for (uint32_t a = DDR_BASE; a < DDR_BASE + DDR_SIZE; a += 4) {
		uint32_t want = pattern(kind, a, &x), got = REG(a);
		if (got != want) fail(t, a, want, got);
		if ((a & 0xFFFFF) == 0) R->addr = a;
	}
}

void memtest_main(void)
{
	uint32_t want_passes = R->want_passes ? R->want_passes : 1;
	for (unsigned i = 0; i < sizeof(*R) / 4; i++) ((volatile uint32_t *)R)[i] = 0;
	R->want_passes = want_passes;

	/* DDR from 0 for the CPU, OCM all high (U-Boot arch_cpu_init does the same) */
	REG(0xF8000008) = 0xDF0D;                /* SLCR unlock */
	REG(0xF8F00040) = 0;                     /* SCU filter start */
	REG(0xF8000910) = 0x1F;                  /* OCM_CFG: all four blocks high */
	REG(0xF8000004) = 0x767B;                /* SLCR lock */
	R->ocm_cfg = REG(0xF8000910);
	R->scu_filter_start = REG(0xF8F00040);
	R->magic = MAGIC_RUN;

	for (uint32_t pass = 0; pass < want_passes; pass++) {
		R->test = 0; t_databus();
		R->test = 1; t_addrbus();
		R->test = 2; t_lanes();
		for (int k = 0; k < 6; k++) {
			R->test = 3 + k;
			t_full(3 + k, k, 0x12345678u + pass * 0x9E3779B9u + (uint32_t)k);
		}
		R->passes = pass + 1;
	}
	R->test = NTESTS;
	R->magic = MAGIC_DONE;
	for (;;) __asm__ volatile("wfe");
}
