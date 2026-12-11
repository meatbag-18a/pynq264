/* GIC (PL390) distributor + CPU interface, CPU0 only, with a flat handler table. */
#ifndef PUMP_GIC_H
#define PUMP_GIC_H
#include <stdint.h>

typedef void (*irq_handler_t)(void *arg);

void gic_init(void);
/* Install a handler for interrupt `id` (16..95), route it to CPU0 and enable it.
 * edge: 1 = rising edge, 0 = level (SPIs only; PPIs keep their fixed type). */
void gic_attach(unsigned id, irq_handler_t fn, void *arg, unsigned prio, int edge);
void gic_disable(unsigned id);
extern volatile uint32_t gic_spurious;

#endif
