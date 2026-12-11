#include "clk.h"

uint32_t clk_pll_hz(uint32_t ps_clk, uint32_t pll_ctrl)
{
	if (pll_ctrl & (1u << 4))                     /* PLL_BYPASS_FORCE */
		return ps_clk;
	return ps_clk * ((pll_ctrl >> 12) & 0x7F);    /* PLL_FDIV */
}

static uint32_t div_field(uint32_t ctrl)
{
	uint32_t d = (ctrl >> 8) & 0x3F;
	return d ? d : 1;
}

void clk_compute(struct ps_clocks *c, uint32_t ps_clk, uint32_t arm_pll_ctrl, uint32_t ddr_pll_ctrl,
                 uint32_t io_pll_ctrl, uint32_t arm_clk_ctrl, uint32_t clk_621_true,
                 uint32_t uart_clk_ctrl)
{
	c->arm_pll = clk_pll_hz(ps_clk, arm_pll_ctrl);
	c->ddr_pll = clk_pll_hz(ps_clk, ddr_pll_ctrl);
	c->io_pll = clk_pll_hz(ps_clk, io_pll_ctrl);

	uint32_t src;
	switch ((arm_clk_ctrl >> 4) & 3) {            /* ARM_CLK_CTRL.SRCSEL */
	case 2:  src = c->ddr_pll; break;
	case 3:  src = c->io_pll; break;
	default: src = c->arm_pll; break;
	}
	c->cpu_6x4x = src / div_field(arm_clk_ctrl);
	if (clk_621_true & 1) {                       /* 6:2:1 */
		c->cpu_3x2x = c->cpu_6x4x / 2;
		c->cpu_2x = c->cpu_6x4x / 3;
		c->cpu_1x = c->cpu_6x4x / 6;
	} else {                                      /* 4:2:1 */
		c->cpu_3x2x = c->cpu_6x4x / 2;
		c->cpu_2x = c->cpu_6x4x / 2;
		c->cpu_1x = c->cpu_6x4x / 4;
	}

	switch ((uart_clk_ctrl >> 4) & 3) {           /* UART_CLK_CTRL.SRCSEL */
	case 2:  src = c->arm_pll; break;
	case 3:  src = c->ddr_pll; break;
	default: src = c->io_pll; break;
	}
	c->uart_ref = src / div_field(uart_clk_ctrl);
}

uint32_t clk_uart_divisors(uint32_t ref_hz, uint32_t baud, uint32_t *cd, uint32_t *bdiv)
{
	uint32_t best_err = 0xFFFFFFFFu, best = 0;
	if (baud == 0)
		return 0;
	for (uint32_t b = 4; b <= 254; b++) {
		uint32_t den = baud * (b + 1);
		uint32_t c = (ref_hz + den / 2) / den;
		if (c < 1 || c > 65535)
			continue;
		uint32_t actual = ref_hz / (c * (b + 1));
		uint32_t err = actual > baud ? actual - baud : baud - actual;
		if (err < best_err) {
			best_err = err;
			best = actual;
			*cd = c;
			*bdiv = b;
		}
	}
	return best;
}
