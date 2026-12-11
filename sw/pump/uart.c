#include "uart.h"
#include "clk.h"
#include "fmt.h"
#include "zynq.h"

#define CR      (UART0_BASE + 0x00)
#define MR      (UART0_BASE + 0x04)
#define IDR     (UART0_BASE + 0x0C)
#define ISR     (UART0_BASE + 0x14)
#define BAUDGEN (UART0_BASE + 0x18)
#define RXTOUT  (UART0_BASE + 0x1C)
#define SR      (UART0_BASE + 0x2C)
#define FIFO    (UART0_BASE + 0x30)
#define BAUDDIV (UART0_BASE + 0x34)

#define CR_RXRST  (1u << 0)
#define CR_TXRST  (1u << 1)
#define CR_RXEN   (1u << 2)
#define CR_RXDIS  (1u << 3)
#define CR_TXEN   (1u << 4)
#define CR_TXDIS  (1u << 5)
#define CR_STPBRK (1u << 8)
#define SR_RXEMPTY (1u << 1)
#define SR_TXEMPTY (1u << 3)
#define SR_TXFULL  (1u << 4)
#define SR_TACTIVE (1u << 11)

uint32_t uart_cd, uart_bdiv;

void uart_flush(void)
{
	/* bounded: if the transmitter was left disabled the FIFO never drains */
	for (uint32_t i = 0; i < 2000000u; i++)
		if ((REG(SR) & (SR_TXEMPTY | SR_TACTIVE)) == SR_TXEMPTY)
			return;
}

uint32_t uart_init(uint32_t ref_hz, uint32_t baud)
{
	uint32_t cd = 0x7C, bdiv = 6;                   /* ps7_init's values, 100 MHz ref */
	uint32_t actual = clk_uart_divisors(ref_hz, baud, &cd, &bdiv);

	uart_flush();                                   /* let the SPL's last line out */
	REG(CR) = CR_TXDIS | CR_RXDIS | CR_STPBRK;
	REG(IDR) = 0x1FFF;
	REG(MR) = 0x20;                                 /* 8 bits, no parity, 1 stop, ref clock /1 */
	REG(BAUDGEN) = cd;
	REG(BAUDDIV) = bdiv;
	REG(RXTOUT) = 0;
	REG(CR) = CR_TXRST | CR_RXRST | CR_TXDIS | CR_RXDIS | CR_STPBRK;
	while (REG(CR) & (CR_TXRST | CR_RXRST))
		;
	REG(ISR) = 0x1FFF;
	REG(CR) = CR_TXEN | CR_RXEN | CR_STPBRK;
	uart_cd = cd;
	uart_bdiv = bdiv;
	return actual;
}

static void raw_putc(char c)
{
	while (REG(SR) & SR_TXFULL)
		;
	REG(FIFO) = (uint8_t)c;
}

void uart_putc(char c)
{
	if (c == '\n')
		raw_putc('\r');
	raw_putc(c);
}

void uart_puts(const char *s)
{
	while (*s)
		uart_putc(*s++);
}

int uart_getc(void)
{
	if (REG(SR) & SR_RXEMPTY)
		return -1;
	return (int)(REG(FIFO) & 0xFF);
}

static void out(char c, void *ctx)
{
	(void)ctx;
	uart_putc(c);
}

int printf(const char *fmt, ...)
{
	va_list ap;
	va_start(ap, fmt);
	int n = fmt_vformat(out, 0, fmt, ap);
	va_end(ap);
	return n;
}
