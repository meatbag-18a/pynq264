/* GIC for sw/pump: secure state, group 0 only (as left by the boot ROM), all SPIs routed to
 * CPU0. irq_dispatch is called by start.S's irq_entry with IRQs masked; handlers don't nest. */
#include "gic.h"
#include "zynq.h"

#define ICDDCR      (GIC_DIST_BASE + 0x000)
#define ICDISER(n)  (GIC_DIST_BASE + 0x100 + 4 * (n))
#define ICDICER(n)  (GIC_DIST_BASE + 0x180 + 4 * (n))
#define ICDICPR(n)  (GIC_DIST_BASE + 0x280 + 4 * (n))
#define ICDIPR(n)   (GIC_DIST_BASE + 0x400 + 4 * (n))
#define ICDIPTR(n)  (GIC_DIST_BASE + 0x800 + 4 * (n))
#define ICDICFR(n)  (GIC_DIST_BASE + 0xC00 + 4 * (n))
#define ICCICR      (GIC_CPU_BASE + 0x00)
#define ICCPMR      (GIC_CPU_BASE + 0x04)
#define ICCBPR      (GIC_CPU_BASE + 0x08)
#define ICCIAR      (GIC_CPU_BASE + 0x0C)
#define ICCEOIR     (GIC_CPU_BASE + 0x10)

static struct { irq_handler_t fn; void *arg; } table[IRQ_COUNT];
volatile uint32_t gic_spurious;

void gic_init(void)
{
	REG(ICDDCR) = 0;
	for (unsigned n = 0; n < IRQ_COUNT / 32; n++) {
		REG(ICDICER(n)) = 0xFFFFFFFFu;
		REG(ICDICPR(n)) = 0xFFFFFFFFu;
	}
	for (unsigned n = 0; n < IRQ_COUNT / 4; n++)
		REG(ICDIPR(n)) = 0xA0A0A0A0u;          /* default priority */
	for (unsigned n = 32 / 4; n < IRQ_COUNT / 4; n++)
		REG(ICDIPTR(n)) = 0x01010101u;         /* SPIs -> CPU0 */
	REG(ICDDCR) = 1;

	REG(ICCPMR) = 0xF0;                        /* let priorities 0x00..0xEF through */
	REG(ICCBPR) = 0;
	REG(ICCICR) = 1;
}

void gic_attach(unsigned id, irq_handler_t fn, void *arg, unsigned prio, int edge)
{
	if (id < 16 || id >= IRQ_COUNT)
		return;
	table[id].arg = arg;
	table[id].fn = fn;
	uint32_t sh = 8 * (id % 4);
	REG(ICDIPR(id / 4)) = (REG(ICDIPR(id / 4)) & ~(0xFFu << sh)) | ((prio & 0xF8u) << sh);
	if (id >= 32) {
		uint32_t cs = 2 * (id % 16);
		uint32_t cfg = REG(ICDICFR(id / 16)) & ~(3u << cs);
		REG(ICDICFR(id / 16)) = cfg | ((edge ? 3u : 1u) << cs);
	}
	dsb();
	REG(ICDISER(id / 32)) = 1u << (id % 32);
}

void gic_disable(unsigned id)
{
	if (id < IRQ_COUNT)
		REG(ICDICER(id / 32)) = 1u << (id % 32);
}

void irq_dispatch(void);
void irq_dispatch(void)
{
	for (;;) {
		uint32_t iar = REG(ICCIAR);
		uint32_t id = iar & 0x3FF;
		if (id >= 1020) {                      /* 1023: nothing (more) pending */
			if (id == 1023)
				break;
			gic_spurious++;
			break;
		}
		if (id < IRQ_COUNT && table[id].fn)
			table[id].fn(table[id].arg);
		else
			gic_spurious++;
		REG(ICCEOIR) = iar;
	}
}
