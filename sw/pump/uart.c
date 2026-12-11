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

/* Optional software TX buffer (uart_buffered): printf doesn't wait for the 115200-baud line,
 * so a status line doesn't stall the network loop for ~10 ms. Drained by uart_poll. Only the
 * main loop prints (IRQ handlers don't), so no locking. */
#define TXQ_SIZE 8192u
static char txq[TXQ_SIZE];
static uint32_t txq_head, txq_tail;
static int buffered;

static void raw_putc(char c);

void uart_poll(void)
{
	while (txq_tail != txq_head && !(REG(SR) & SR_TXFULL))
		REG(FIFO) = (uint8_t)txq[txq_tail++ % TXQ_SIZE];
}

void uart_buffered(int on)
{
	if (!on)
		while (txq_tail != txq_head)
			uart_poll();
	buffered = on;
}

void uart_flush(void)
{
	while (txq_tail != txq_head)
		uart_poll();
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

static void put(char c)
{
	if (!buffered) {
		raw_putc(c);
		return;
	}
	while (txq_head - txq_tail >= TXQ_SIZE)      /* full: wait for the line */
		uart_poll();
	txq[txq_head++ % TXQ_SIZE] = c;
}

void uart_putc(char c)
{
	if (c == '\n')
		put('\r');
	put(c);
}

void uart_puts(const char *s)
{
	while (*s)
		uart_putc(*s++);
}

uint32_t uart_rx_count;

int uart_getc(void)
{
	if (REG(SR) & SR_RXEMPTY)
		return -1;
	uart_rx_count++;
	return (int)(REG(FIFO) & 0xFF);
}

/* Receiver check without the pins: local loopback (MR.CHMODE = 2) sends TX straight to RX
 * inside the controller. Returns 1 if the byte came back. Leaves the mode at normal. */
int uart_rx_selftest(void)
{
	uart_flush();
	while (!(REG(SR) & SR_RXEMPTY))
		(void)REG(FIFO);
	uint32_t mr = REG(MR);
	REG(MR) = (mr & ~(3u << 8)) | (2u << 8);
	REG(FIFO) = 0x5A;
	int ok = 0;
	for (uint32_t i = 0; i < 2000000u; i++)
		if (!(REG(SR) & SR_RXEMPTY)) {
			ok = (REG(FIFO) & 0xFF) == 0x5A;
			break;
		}
	uart_flush();
	REG(MR) = mr;
	REG(ISR) = 0x1FFF;
	return ok;
}

uint32_t uart_sr(void) { return REG(SR); }
uint32_t uart_isr(void) { return REG(ISR); }
uint32_t uart_cr(void) { return REG(CR); }
uint32_t uart_mr(void) { return REG(MR); }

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
