/* Host-side check of sw/pump's pure code (make pump-test): fmt.c against the C library's
 * snprintf, clk.c on the register values the vendored ps7_init programs, and the network
 * logic (net_test.c), the stream (ts_test.c) and mode A video (video_test.c). */
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "clk.h"
#include "fmt.h"

int fails, checks;
void net_tests(void);
void ts_tests(void);
void video_tests(void);

#define FMT(...) do {                                                          \
	char want[256], got[256];                                                  \
	int nw = snprintf(want, sizeof want, __VA_ARGS__);                         \
	int ng = fmt_snprintf(got, sizeof got, __VA_ARGS__);                       \
	checks++;                                                                  \
	if (nw != ng || strcmp(want, got)) {                                       \
		fails++;                                                               \
		printf("FAIL fmt %s: want \"%s\" (%d) got \"%s\" (%d)\n", #__VA_ARGS__, want, nw, got, ng); \
	}                                                                          \
} while (0)

#define EQ(what, want, got) do {                                               \
	unsigned long long w_ = (want), g_ = (got);                                \
	checks++;                                                                  \
	if (w_ != g_) { fails++; printf("FAIL %s: want %llu got %llu\n", what, w_, g_); } \
} while (0)

/* ps7_init_gpl.c (vendor/ps7_init/pynq-z1), ps7_*_init_data_3_0: final register values */
#define ARM_PLL_CTRL_V  0x0001A000u   /* FDIV 0x1A, bypass/reset cleared */
#define DDR_PLL_CTRL_V  0x00015000u   /* FDIV 0x15 */
#define IO_PLL_CTRL_V   0x00014000u   /* FDIV 0x14 */
#define ARM_CLK_CTRL_V  0x1F000200u   /* SRCSEL ARM PLL, DIVISOR 2, all CPU clocks on */
#define CLK_621_TRUE_V  0x00000001u
#define UART_CLK_CTRL_V 0x00000A01u   /* CLKACT0, SRCSEL IO PLL, DIVISOR 10 */
#define UART_BAUDGEN_V  0x7Cu         /* 0xE0000018 */
#define UART_BAUDDIV_V  0x06u         /* 0xE0000034 */

int main(void)
{
	FMT("hello");
	FMT("%d %i %u", 0, -1, 4000000000u);
	FMT("%d", (int)0x80000000u);
	FMT("[%5d] [%-5d] [%05d] [%+d] [% d] [%.3d] [%8.3d] [%-8.3d|]", 42, 42, -42, 42, 42, 7, -7, 7);
	FMT("%x %X %08x", 0xdeadbeefu, 0xdeadbeefu, 0x1234u);
	FMT("%o %5o", 8u, 64u);
	FMT("%lu %ld %lx", 123456789ul, -123456789l, 0xfffffffful);
	FMT("%llu %lld %llx", 18446744073709551615ull, -9223372036854775807ll - 1, 0x123456789abcdefull);
	FMT("%zu", (size_t)12345);
	FMT("%hd %hu %hhd %hhu", (short)-2, (unsigned short)65535, (signed char)-3, (unsigned char)255);
	FMT("%s|%10s|%-10s|%.2s|%*s|%-*s|", "abc", "abc", "abc", "abc", 6, "x", 6, "y");
	FMT("%c%c%3c%-3c|", 'a', 'b', 'c', 'd');
	FMT("100%% %.0d|%.0u|%5.0x|", 0, 0u, 0u);
	FMT("%*d|%-*d|", -4, 1, 3, 2);
	FMT("%.*d", 5, 3);
	FMT("%p", (void *)0x4000000);

	/* truncation: return value is the untruncated length, buffer stays terminated */
	char small[6];
	int n = fmt_snprintf(small, sizeof small, "%s", "truncated");
	EQ("truncated length", 9, n);
	EQ("truncated text", 0, strcmp(small, "trunc"));

	struct ps_clocks c;
	clk_compute(&c, 50000000u, ARM_PLL_CTRL_V, DDR_PLL_CTRL_V, IO_PLL_CTRL_V, ARM_CLK_CTRL_V,
	            CLK_621_TRUE_V, UART_CLK_CTRL_V);
	EQ("ARM PLL", 1300000000u, c.arm_pll);
	EQ("DDR PLL", 1050000000u, c.ddr_pll);
	EQ("IO PLL", 1000000000u, c.io_pll);
	EQ("CPU_6x4x", 650000000u, c.cpu_6x4x);
	EQ("CPU_3x2x", 325000000u, c.cpu_3x2x);
	EQ("CPU_2x", 216666666u, c.cpu_2x);
	EQ("CPU_1x", 108333333u, c.cpu_1x);
	EQ("UART ref", 100000000u, c.uart_ref);
	EQ("FCLK0, ps7_init", 100000000u, clk_fpga_hz(&c, 0x00200500u));
	EQ("FCLK0 ctrl", 0x00100B00u, clk_fpga_ctrl(0x00200500u, FCLK0_DIV0, FCLK0_DIV1));
	EQ("FCLK0 ctrl keeps other bits", 0xC0100B01u, clk_fpga_ctrl(0xC3F03F31u, FCLK0_DIV0, FCLK0_DIV1));
	EQ("FCLK0, pump", 90909090u, clk_fpga_hz(&c, clk_fpga_ctrl(0x00200500u, FCLK0_DIV0, FCLK0_DIV1)));
	EQ("FCLK0_HZ", (1000000000u + 5u) / 11u, FCLK0_HZ);
	EQ("bypassed PLL", 50000000u, clk_pll_hz(50000000u, ARM_PLL_CTRL_V | 0x10));

	uint32_t cd = 0, bdiv = 0;
	uint32_t baud = clk_uart_divisors(c.uart_ref, 115200, &cd, &bdiv);
	EQ("BAUDGEN = ps7_init's", UART_BAUDGEN_V, cd);
	EQ("BAUDDIV = ps7_init's", UART_BAUDDIV_V, bdiv);
	EQ("baud", 115207, baud);
	for (uint32_t b = 9600; b <= 921600; b *= 2) {       /* every common rate within 1.5 % */
		uint32_t a = clk_uart_divisors(c.uart_ref, b, &cd, &bdiv);
		checks++;
		if (a < b - b / 66 || a > b + b / 66 || bdiv < 4 || bdiv > 254 || cd < 1 || cd > 65535) {
			fails++;
			printf("FAIL baud %u: got %u (CD %u BDIV %u)\n", b, a, cd, bdiv);
		}
	}

	net_tests();
	ts_tests();
	video_tests();

	printf("pump host test: %d checks, %d failures\n", checks, fails);
	return fails != 0;
}
