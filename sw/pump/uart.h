/* UART0 (MIO 14/15, the FT2232H's channel B: /dev/ttyUSB1 on the PC), polled, 8N1. */
#ifndef PUMP_UART_H
#define PUMP_UART_H
#include <stdint.h>

/* ref_hz: UART reference clock (struct ps_clocks.uart_ref). Returns the actual baud rate. */
uint32_t uart_init(uint32_t ref_hz, uint32_t baud);
void uart_putc(char c);                 /* '\n' -> "\r\n" */
void uart_puts(const char *s);
int uart_getc(void);                    /* -1 if nothing received */
void uart_flush(void);                  /* wait until the TX FIFO and shifter are empty */
int printf(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
extern uint32_t uart_cd, uart_bdiv;

#endif
