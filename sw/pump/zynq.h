/* Zynq-7000 (XC7Z020) register addresses and helpers used by sw/pump. UG585 numbering. */
#ifndef PUMP_ZYNQ_H
#define PUMP_ZYNQ_H
#include <stdint.h>

#define REG(a) (*(volatile uint32_t *)(uintptr_t)(a))

/* PS_CLK on the PYNQ-Z1 (schematic; ps7_init assumes it too) */
#define PS_CLK_HZ 50000000u

/* SLCR */
#define SLCR_BASE       0xF8000000u
#define SLCR_LOCK       (SLCR_BASE + 0x004)
#define SLCR_UNLOCK     (SLCR_BASE + 0x008)
#define ARM_PLL_CTRL    (SLCR_BASE + 0x100)
#define DDR_PLL_CTRL    (SLCR_BASE + 0x104)
#define IO_PLL_CTRL     (SLCR_BASE + 0x108)
#define ARM_CLK_CTRL    (SLCR_BASE + 0x120)
#define UART_CLK_CTRL   (SLCR_BASE + 0x154)
#define CLK_621_TRUE    (SLCR_BASE + 0x1C4)
#define FPGA0_CLK_CTRL  (SLCR_BASE + 0x170)   /* FCLK0: [5:4] SRCSEL, [13:8] DIVISOR0, [25:20] DIVISOR1 */
#define FPGA_RST_CTRL   (SLCR_BASE + 0x240)   /* [0] FPGA0_OUT_RST: 1 = FCLKRESETN[0] low */
#define PSS_IDCODE      (SLCR_BASE + 0x530)
#define OCM_CFG         (SLCR_BASE + 0x910)
#define L2C_RAM         (SLCR_BASE + 0xA1C)
#define SLCR_LOCK_KEY   0x767Bu
#define SLCR_UNLOCK_KEY 0xDF0Du
/* PSS_RST_CTRL (0xF8000200) is deliberately absent: never an SLCR soft reset on JTAG
 * (docs/board/pynq-z1.md). */

/* CPU private peripherals */
#define SCU_BASE        0xF8F00000u
#define SCU_FILTER_START (SCU_BASE + 0x040)
#define GIC_CPU_BASE    0xF8F00100u
#define GTIMER_BASE     0xF8F00200u
#define PTIMER_BASE     0xF8F00600u
#define GIC_DIST_BASE   0xF8F01000u
#define L2C_BASE        0xF8F02000u

/* UART0 (MIO 14/15 on the PYNQ-Z1) */
#define UART0_BASE      0xE0000000u

/* Interrupt IDs */
#define IRQ_PTIMER      29
#define IRQ_UART0       59
#define IRQ_COUNT       96

static inline void dsb(void) { __asm__ volatile("dsb" ::: "memory"); }
static inline void dmb(void) { __asm__ volatile("dmb" ::: "memory"); }
static inline void isb(void) { __asm__ volatile("isb" ::: "memory"); }
static inline void irq_enable(void) { __asm__ volatile("cpsie i" ::: "memory"); }
static inline void irq_disable(void) { __asm__ volatile("cpsid i" ::: "memory"); }

#endif
