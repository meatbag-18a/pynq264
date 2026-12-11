/* MMU, L1 and PL310 L2 for sw/pump.
 *
 * Flat first-level table of 1 MB sections (short descriptors, TEX remap off, domain 0 client):
 *   0x00000000-0x1FFFFFFF  DDR (512 MB)          normal, inner+outer write-back write-allocate,
 *                          except 0x00100000-0x001FFFFF: normal non-cacheable (GEM descriptor
 *                          rings, netmem.h)
 *   0x40000000-0xBFFFFFFF  PL, M_AXI_GP0/GP1     strongly ordered, execute-never
 *   0xE0000000-0xE02FFFFF  IOP (UART, GEM, SD..) device, execute-never
 *   0xE1000000-0xE5FFFFFF  SMC (NAND/NOR/SRAM)   device, execute-never
 *   0xF8000000-0xF8FFFFFF  SLCR, PS system, CPU private (SCU, GIC, timers, L2C)  device, XN
 *   0xFC000000-0xFDFFFFFF  QSPI linear           device, execute-never
 *   0xFFF00000-0xFFFFFFFF  OCM (all 256 KB high)  normal non-cacheable
 *   everything else        fault
 * Device and strongly-ordered memory is never accessed speculatively, so mapping the PL window
 * is safe even while the PL is unconfigured; only an explicit access would hang the bus
 * (docs/board/pynq-z1.md).
 *
 * DDR is non-shareable and ACTLR.SMP stays 0: one core, no ACP. Coherency with the GEM DMA is
 * by explicit maintenance (dcache_*_range).
 */
#include "cache.h"
#include "netmem.h"
#include "zynq.h"

extern uint32_t __ttb[4096];

#define SEC             0x00002u
#define SEC_B           (1u << 2)
#define SEC_C           (1u << 3)
#define SEC_XN          (1u << 4)
#define SEC_AP_RW       (3u << 10)
#define SEC_TEX(x)      ((uint32_t)(x) << 12)

#define ATTR_NORMAL_WB  (SEC | SEC_AP_RW | SEC_TEX(1) | SEC_C | SEC_B)
#define ATTR_NORMAL_NC  (SEC | SEC_AP_RW | SEC_TEX(1))
#define ATTR_DEVICE     (SEC | SEC_AP_RW | SEC_XN | SEC_B)
#define ATTR_SO         (SEC | SEC_AP_RW | SEC_XN)

/* PL310 (L2C-310 r3p2) registers */
#define L2C_CTRL        (L2C_BASE + 0x100)
#define L2C_AUX         (L2C_BASE + 0x104)
#define L2C_TAG_RAM     (L2C_BASE + 0x108)
#define L2C_DATA_RAM    (L2C_BASE + 0x10C)
#define L2C_INT_CLR     (L2C_BASE + 0x220)
#define L2C_SYNC        (L2C_BASE + 0x730)
#define L2C_INV_PA      (L2C_BASE + 0x770)
#define L2C_INV_WAY     (L2C_BASE + 0x77C)
#define L2C_CLEAN_PA    (L2C_BASE + 0x7B0)
#define L2C_FLUSH_PA    (L2C_BASE + 0x7F0)
#define L2C_WAYS_ALL    0xFFu

static void map(uint32_t first_mb, uint32_t n_mb, uint32_t attr)
{
	for (uint32_t i = first_mb; i < first_mb + n_mb; i++)
		__ttb[i] = (i << 20) | attr;
}

static void l2_sync(void)
{
	REG(L2C_SYNC) = 0;
	while (REG(L2C_SYNC) & 1)
		;
}

static void l2_init(void)
{
	/* Left on by a loader (U-Boot proper enables it): switch off and invalidate, don't write
	 * back. Like the L1 invalidate in start.S, this assumes the loader left our image clean in
	 * DDR (it must anyway: we ran from DDR with caches off). Writing back stale lines now
	 * could overwrite the BSS cleared since. jtag/spl.tcl's cpu_clean switches it off too. */
	if (REG(L2C_CTRL) & 1)
		REG(L2C_CTRL) = 0;
	/* UG585 / Xilinx standalone boot.S: L2 RAM timing in the SLCR, then the PL310's own
	 * tag and data RAM latencies. Aux control keeps its reset value (64 KB ways, 8-way). */
	REG(SLCR_UNLOCK) = SLCR_UNLOCK_KEY;
	REG(L2C_RAM) = 0x00020202u;
	REG(SLCR_LOCK) = SLCR_LOCK_KEY;
	REG(L2C_TAG_RAM) = 0x111;
	REG(L2C_DATA_RAM) = 0x121;
	REG(L2C_INV_WAY) = L2C_WAYS_ALL;
	while (REG(L2C_INV_WAY) & L2C_WAYS_ALL)
		;
	l2_sync();
	REG(L2C_INT_CLR) = 0x1FF;
	REG(L2C_CTRL) = 1;
	dsb();
}

uint32_t sctlr_read(void)
{
	uint32_t v;
	__asm__ volatile("mrc p15, 0, %0, c1, c0, 0" : "=r"(v));
	return v;
}

static void sctlr_write(uint32_t v)
{
	__asm__ volatile("mcr p15, 0, %0, c1, c0, 0" ::"r"(v) : "memory");
	isb();
}

int l2_enabled(void)
{
	return REG(L2C_CTRL) & 1;
}

void mmu_cache_init(void)
{
	/* DDR from address 0 for the CPU: all OCM high, SCU filter from 0 (U-Boot's
	 * arch_cpu_init does the same; the SPL doesn't, it runs from low OCM). */
	REG(SLCR_UNLOCK) = SLCR_UNLOCK_KEY;
	REG(SCU_FILTER_START) = 0;
	REG(OCM_CFG) = 0x1F;
	REG(SLCR_LOCK) = SLCR_LOCK_KEY;
	dsb();

	for (uint32_t i = 0; i < 4096; i++)
		__ttb[i] = 0;                          /* fault */
	map(0x000, 512, ATTR_NORMAL_WB);           /* DDR */
	map(NC_BASE >> 20, 1, ATTR_NORMAL_NC);     /* DMA descriptors (netmem.h) */
	map(0x400, 2048, ATTR_SO);                 /* PL GP0 + GP1 */
	map(0xE00, 3, ATTR_DEVICE);                /* IOP */
	map(0xE10, 80, ATTR_DEVICE);               /* SMC */
	map(0xF80, 16, ATTR_DEVICE);               /* SLCR .. CPU private */
	map(0xFC0, 32, ATTR_DEVICE);               /* QSPI linear */
	map(0xFFF, 1, ATTR_NORMAL_NC);             /* OCM */
	dsb();

	/* Domain 0 client, TTBR0 = table (inner WB-WA walks, outer WB-WA: RGN=01, IRGN=01) */
	uint32_t ttbr = (uint32_t)(uintptr_t)__ttb | (1u << 6) | (1u << 3);
	__asm__ volatile(
		"mcr p15, 0, %0, c2, c0, 2\n"          /* TTBCR = 0: TTBR0 only */
		"mcr p15, 0, %1, c2, c0, 0\n"          /* TTBR0 */
		"mcr p15, 0, %2, c3, c0, 0\n"          /* DACR */
		"mcr p15, 0, %0, c8, c7, 0\n"          /* TLBIALL */
		"mcr p15, 0, %0, c7, c5, 0\n"          /* ICIALLU */
		"mcr p15, 0, %0, c7, c5, 6\n"          /* BPIALL */
		"dsb\n isb\n"
		::"r"(0), "r"(ttbr), "r"(1) : "memory");

	l2_init();

	uint32_t s = sctlr_read();
	s |= (1u << 0) | (1u << 2) | (1u << 11) | (1u << 12);   /* M, C, Z, I */
	s &= ~(1u << 1);                                        /* A: unaligned normal access ok */
	sctlr_write(s);
}

/* L1 by MVA: DCCMVAC c7,c10,1  DCIMVAC c7,c6,1  DCCIMVAC c7,c14,1 */
#define L1_OP(crm, op2, a) __asm__ volatile("mcr p15, 0, %0, c7, " #crm ", " #op2 ::"r"(a) : "memory")

void dcache_clean_range(uintptr_t addr, uint32_t len)
{
	uintptr_t a = addr & ~(uintptr_t)(CACHE_LINE - 1), end = addr + len;
	for (uintptr_t p = a; p < end; p += CACHE_LINE)
		L1_OP(c10, 1, p);
	dsb();
	for (uintptr_t p = a; p < end; p += CACHE_LINE)
		REG(L2C_CLEAN_PA) = p;
	l2_sync();
}

/* Partial lines at either end are cleaned+invalidated, not just invalidated, so data next to
 * the buffer that shares its first or last line isn't lost. Keep DMA buffers line-aligned. */
void dcache_invalidate_range(uintptr_t addr, uint32_t len)
{
	uintptr_t end = addr + len;
	uintptr_t a = addr & ~(uintptr_t)(CACHE_LINE - 1);
	uintptr_t last = (end - 1) & ~(uintptr_t)(CACHE_LINE - 1);
	if (len == 0)
		return;
	if (addr & (CACHE_LINE - 1))
		dcache_flush_range(a, CACHE_LINE);
	if (end & (CACHE_LINE - 1))
		dcache_flush_range(last, CACHE_LINE);
	for (uintptr_t p = a; p < end; p += CACHE_LINE)
		REG(L2C_INV_PA) = p;
	l2_sync();
	for (uintptr_t p = a; p < end; p += CACHE_LINE)
		L1_OP(c6, 1, p);
	dsb();
}

void dcache_flush_range(uintptr_t addr, uint32_t len)
{
	uintptr_t a = addr & ~(uintptr_t)(CACHE_LINE - 1), end = addr + len;
	for (uintptr_t p = a; p < end; p += CACHE_LINE)
		L1_OP(c10, 1, p);
	dsb();
	for (uintptr_t p = a; p < end; p += CACHE_LINE)
		REG(L2C_FLUSH_PA) = p;
	l2_sync();
	for (uintptr_t p = a; p < end; p += CACHE_LINE)
		L1_OP(c14, 1, p);
	dsb();
}
