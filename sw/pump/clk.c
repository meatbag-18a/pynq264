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

uint32_t clk_fpga_ctrl(uint32_t old, uint32_t div0, uint32_t div1)
{
	return (old & ~0x03F03F30u) | ((div1 & 0x3F) << 20) | ((div0 & 0x3F) << 8);
}

uint32_t clk_fpga_hz(const struct ps_clocks *c, uint32_t fpga_clk_ctrl)
{
	uint32_t src, d1 = (fpga_clk_ctrl >> 20) & 0x3F;
	switch ((fpga_clk_ctrl >> 4) & 3) {           /* FPGAn_CLK_CTRL.SRCSEL */
	case 2:  src = c->arm_pll; break;
	case 3:  src = c->ddr_pll; break;
	default: src = c->io_pll; break;
	}
	return src / div_field(fpga_clk_ctrl) / (d1 ? d1 : 1);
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

/* GEM TX clock: src / (DIVISOR0 * DIVISOR1), both 6-bit, 1..63. Exact if possible; otherwise
 * the closest. Ties go to the smaller DIVISOR1 (so 125 MHz is 8 x 1, as ps7_init sets it). */
uint32_t clk_gem_divisors(uint32_t src_hz, uint32_t target_hz, uint32_t *div0, uint32_t *div1)
{
	uint32_t best_err = 0xFFFFFFFFu, best = 0;
	if (target_hz == 0)
		return 0;
	for (uint32_t d1 = 1; d1 <= 63; d1++)
		for (uint32_t d0 = 1; d0 <= 63; d0++) {
			uint32_t actual = src_hz / (d0 * d1);
			uint32_t err = actual > target_hz ? actual - target_hz : target_hz - actual;
			if (err < best_err) {
				best_err = err;
				best = actual;
				*div0 = d0;
				*div1 = d1;
			}
		}
	return best;
}

/* GEM net_cfg.MDC_CLK_DIV: CPU_1x divided by 8, 16, 32, 48, 64, 96, 128 or 224 (codes 0..7).
 * Picks the smallest divisor with MDC <= 2.5 MHz (IEEE 802.3 clause 22). */
uint32_t clk_mdc_div(uint32_t cpu_1x_hz, uint32_t *mdc_hz)
{
	static const uint16_t div[8] = { 8, 16, 32, 48, 64, 96, 128, 224 };
	uint32_t code = 7;
	for (uint32_t i = 0; i < 8; i++)
		if (cpu_1x_hz / div[i] <= 2500000u) {
			code = i;
			break;
		}
	if (mdc_hz)
		*mdc_hz = cpu_1x_hz / div[code];
	return code;
}
