/* Time: the 64-bit global timer as the free-running clock (delays, timestamps) and the CPU0
 * private timer as a periodic tick interrupt. Both count PERIPHCLK = CPU_3x2x. */
#ifndef PUMP_TIMER_H
#define PUMP_TIMER_H
#include <stdint.h>

#define TICK_HZ 1000u

void timer_init(uint32_t periph_hz);    /* starts the global timer and the tick (needs GIC) */
uint64_t timer_now(void);               /* global timer count */
uint32_t timer_hz(void);
uint64_t timer_us(void);                /* microseconds since timer_init */
void delay_us(uint32_t us);
void delay_ms(uint32_t ms);
extern volatile uint32_t ticks;         /* incremented at TICK_HZ by the private timer IRQ */

#endif
