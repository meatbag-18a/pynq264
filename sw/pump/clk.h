/* PS clock arithmetic from SLCR register values (pure functions: also built for the host test).
 * Values ps7_init (vendor/ps7_init/pynq-z1/ps7_init_gpl.c) programs on the PYNQ-Z1, PS_CLK 50 MHz:
 *   ARM_PLL_CTRL FDIV 26 -> 1300 MHz; ARM_CLK_CTRL ARM PLL / 2 -> CPU_6x4x 650 MHz;
 *   CLK_621_TRUE 1 -> CPU_3x2x 325 MHz (private/global timers, GIC);
 *   IO_PLL_CTRL FDIV 20 -> 1000 MHz; UART_CLK_CTRL IO PLL / 10 -> UART ref 100 MHz;
 *   UART0 BAUDGEN 124, BAUDDIV 6 -> 100e6 / (124 * 7) = 115207 baud.
 */
#ifndef PUMP_CLK_H
#define PUMP_CLK_H
#include <stdint.h>

struct ps_clocks {
	uint32_t arm_pll, ddr_pll, io_pll;   /* Hz */
	uint32_t cpu_6x4x, cpu_3x2x, cpu_2x, cpu_1x;
	uint32_t uart_ref;
};

/* Register values in, Hz out */
uint32_t clk_pll_hz(uint32_t ps_clk, uint32_t pll_ctrl);
void clk_compute(struct ps_clocks *c, uint32_t ps_clk, uint32_t arm_pll_ctrl, uint32_t ddr_pll_ctrl,
                 uint32_t io_pll_ctrl, uint32_t arm_clk_ctrl, uint32_t clk_621_true,
                 uint32_t uart_clk_ctrl);

/* Zynq UART: baud = ref / (CD * (BDIV + 1)), CD in 1..65535 (BAUDGEN), BDIV in 4..254
 * (BAUD_RATE_DIVIDER), MR.CLKS = 0. Picks the closest pair (smallest BDIV on a tie) and
 * returns the resulting baud rate, 0 if none fits. */
uint32_t clk_uart_divisors(uint32_t ref_hz, uint32_t baud, uint32_t *cd, uint32_t *bdiv);

/* GEM0_CLK_CTRL: TX clock = source / (DIVISOR0 * DIVISOR1), each 1..63. ps7_init: IO PLL
 * 1000 MHz / 8 / 1 = 125 MHz (1000 Mb/s RGMII); 25 MHz for 100 Mb/s, 2.5 MHz for 10 Mb/s.
 * Returns the resulting frequency (closest, exact when possible). */
uint32_t clk_gem_divisors(uint32_t src_hz, uint32_t target_hz, uint32_t *div0, uint32_t *div1);
/* GEM net_cfg MDC_CLK_DIV code for MDC <= 2.5 MHz from CPU_1x; *mdc_hz = the result. */
uint32_t clk_mdc_div(uint32_t cpu_1x_hz, uint32_t *mdc_hz);

#endif
