#include "timer.h"
#include "gic.h"
#include "zynq.h"

#define GT_LO   (GTIMER_BASE + 0x00)
#define GT_HI   (GTIMER_BASE + 0x04)
#define GT_CTRL (GTIMER_BASE + 0x08)
#define PT_LOAD (PTIMER_BASE + 0x00)
#define PT_CTRL (PTIMER_BASE + 0x08)
#define PT_ISR  (PTIMER_BASE + 0x0C)

volatile uint32_t ticks;
static uint32_t hz;
static uint64_t t_start;

static void tick_irq(void *arg)
{
	(void)arg;
	REG(PT_ISR) = 1;
	ticks++;
}

void timer_init(uint32_t periph_hz)
{
	hz = periph_hz;
	REG(GT_CTRL) |= 1;                          /* free-running; the SPL may have started it */
	t_start = timer_now();

	REG(PT_CTRL) = 0;
	REG(PT_ISR) = 1;
	REG(PT_LOAD) = periph_hz / TICK_HZ - 1;
	gic_attach(IRQ_PTIMER, tick_irq, 0, 0xA0, 1);
	REG(PT_CTRL) = (1u << 2) | (1u << 1) | 1u; /* IRQ, auto-reload, enable; prescaler 0 */
}

uint32_t timer_hz(void) { return hz; }

uint64_t timer_now(void)
{
	uint32_t hi, lo;
	do {
		hi = REG(GT_HI);
		lo = REG(GT_LO);
	} while (REG(GT_HI) != hi);
	return ((uint64_t)hi << 32) | lo;
}

uint64_t timer_us(void)
{
	return (timer_now() - t_start) / (hz / 1000000u);
}

void delay_us(uint32_t us)
{
	uint64_t end = timer_now() + (uint64_t)us * (hz / 1000000u);
	while (timer_now() < end)
		;
}

void delay_ms(uint32_t ms)
{
	while (ms--)
		delay_us(1000);
}
