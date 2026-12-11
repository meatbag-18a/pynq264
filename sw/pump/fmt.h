/* Tiny printf core: %d %i %u %x %X %o %p %s %c %%, flags '-' '0' '+' ' ', width and
 * precision (numbers or '*'), length h hh l ll z. No floating point. Pure: also built for the
 * host test. */
#ifndef PUMP_FMT_H
#define PUMP_FMT_H
#include <stdarg.h>
#include <stddef.h>

typedef void (*fmt_out_t)(char c, void *ctx);

int fmt_vformat(fmt_out_t out, void *ctx, const char *fmt, va_list ap);
int fmt_snprintf(char *buf, size_t size, const char *fmt, ...) __attribute__((format(printf, 3, 4)));
int fmt_vsnprintf(char *buf, size_t size, const char *fmt, va_list ap);

#endif
