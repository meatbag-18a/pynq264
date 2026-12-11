#include "fmt.h"
#include <stdint.h>

struct spec {
	int left, zero, plus, space;
	int width, prec;            /* prec < 0: none */
};

static int emit(fmt_out_t out, void *ctx, char c, int n)
{
	for (int i = 0; i < n; i++)
		out(c, ctx);
	return n > 0 ? n : 0;
}

/* Digits of v in base (8/10/16), most significant first, into buf; returns length. */
static int utoa(char *buf, unsigned long long v, unsigned base, int upper)
{
	const char *dig = upper ? "0123456789ABCDEF" : "0123456789abcdef";
	char tmp[24];
	int n = 0;
	do {
		tmp[n++] = dig[v % base];
		v /= base;
	} while (v);
	for (int i = 0; i < n; i++)
		buf[i] = tmp[n - 1 - i];
	return n;
}

static int put_num(fmt_out_t out, void *ctx, const struct spec *s, unsigned long long v,
                   int neg, unsigned base, int upper, const char *prefix)
{
	char digits[24];
	int nd = (s->prec == 0 && v == 0) ? 0 : utoa(digits, v, base, upper);
	int zeros = s->prec > nd ? s->prec - nd : 0;
	char sign = neg ? '-' : s->plus ? '+' : s->space ? ' ' : 0;
	int npre = 0;
	while (prefix && prefix[npre])
		npre++;
	int len = nd + zeros + (sign ? 1 : 0) + npre;
	int pad = s->width > len ? s->width - len : 0;
	int n = 0;
	if (s->zero && !s->left && s->prec < 0) {
		zeros += pad;
		pad = 0;
	}
	if (!s->left)
		n += emit(out, ctx, ' ', pad);
	if (sign) {
		out(sign, ctx);
		n++;
	}
	for (int i = 0; i < npre; i++, n++)
		out(prefix[i], ctx);
	n += emit(out, ctx, '0', zeros);
	for (int i = 0; i < nd; i++, n++)
		out(digits[i], ctx);
	if (s->left)
		n += emit(out, ctx, ' ', pad);
	return n;
}

int fmt_vformat(fmt_out_t out, void *ctx, const char *f, va_list ap)
{
	int n = 0;
	for (; *f; f++) {
		if (*f != '%') {
			out(*f, ctx);
			n++;
			continue;
		}
		struct spec s = { 0, 0, 0, 0, 0, -1 };
		for (;; f++) {
			if (f[1] == '-') s.left = 1;
			else if (f[1] == '0') s.zero = 1;
			else if (f[1] == '+') s.plus = 1;
			else if (f[1] == ' ') s.space = 1;
			else break;
		}
		f++;
		if (*f == '*') {
			s.width = va_arg(ap, int);
			if (s.width < 0) {
				s.left = 1;
				s.width = -s.width;
			}
			f++;
		} else {
			while (*f >= '0' && *f <= '9')
				s.width = s.width * 10 + (*f++ - '0');
		}
		if (*f == '.') {
			f++;
			s.prec = 0;
			if (*f == '*') {
				s.prec = va_arg(ap, int);
				f++;
			} else {
				while (*f >= '0' && *f <= '9')
					s.prec = s.prec * 10 + (*f++ - '0');
			}
		}
		int len = 0;                 /* -2 hh, -1 h, 0 int, 1 long, 2 long long, 3 size_t */
		if (*f == 'h') { len = -1; if (*++f == 'h') { len = -2; f++; } }
		else if (*f == 'l') { len = 1; if (*++f == 'l') { len = 2; f++; } }
		else if (*f == 'z') { len = 3; f++; }

		unsigned long long u;
		long long sv;
		switch (*f) {
		case 'd': case 'i':
			switch (len) {
			case 1:  sv = va_arg(ap, long); break;
			case 2:  sv = va_arg(ap, long long); break;
			case 3:  sv = (long long)va_arg(ap, ptrdiff_t); break;
			case -1: sv = (short)va_arg(ap, int); break;
			case -2: sv = (signed char)va_arg(ap, int); break;
			default: sv = va_arg(ap, int); break;
			}
			u = sv < 0 ? 0ULL - (unsigned long long)sv : (unsigned long long)sv;
			n += put_num(out, ctx, &s, u, sv < 0, 10, 0, 0);
			break;
		case 'u': case 'x': case 'X': case 'o':
			switch (len) {
			case 1:  u = va_arg(ap, unsigned long); break;
			case 2:  u = va_arg(ap, unsigned long long); break;
			case 3:  u = va_arg(ap, size_t); break;
			case -1: u = (unsigned short)va_arg(ap, unsigned); break;
			case -2: u = (unsigned char)va_arg(ap, unsigned); break;
			default: u = va_arg(ap, unsigned); break;
			}
			s.plus = s.space = 0;
			n += put_num(out, ctx, &s, u, 0, *f == 'o' ? 8 : *f == 'u' ? 10 : 16, *f == 'X', 0);
			break;
		case 'p':
			s.plus = s.space = 0;
			n += put_num(out, ctx, &s, (uintptr_t)va_arg(ap, void *), 0, 16, 0, "0x");
			break;
		case 'c': {
			char c = (char)va_arg(ap, int);
			int pad = s.width > 1 ? s.width - 1 : 0;
			if (!s.left) n += emit(out, ctx, ' ', pad);
			out(c, ctx);
			n++;
			if (s.left) n += emit(out, ctx, ' ', pad);
			break;
		}
		case 's': {
			const char *str = va_arg(ap, const char *);
			if (!str)
				str = "(null)";
			int sl = 0;
			while (str[sl] && (s.prec < 0 || sl < s.prec))
				sl++;
			int pad = s.width > sl ? s.width - sl : 0;
			if (!s.left) n += emit(out, ctx, ' ', pad);
			for (int i = 0; i < sl; i++, n++)
				out(str[i], ctx);
			if (s.left) n += emit(out, ctx, ' ', pad);
			break;
		}
		case '%':
			out('%', ctx);
			n++;
			break;
		case 0:
			return n;
		default:                         /* unknown: print it as is */
			out('%', ctx);
			out(*f, ctx);
			n += 2;
			break;
		}
	}
	return n;
}

struct sbuf { char *p; size_t left; };

static void sbuf_out(char c, void *ctx)
{
	struct sbuf *b = ctx;
	if (b->left > 1) {
		*b->p++ = c;
		b->left--;
	}
}

int fmt_vsnprintf(char *buf, size_t size, const char *fmt, va_list ap)
{
	struct sbuf b = { buf, size };
	int n = fmt_vformat(sbuf_out, &b, fmt, ap);
	if (size)
		*b.p = 0;
	return n;
}

int fmt_snprintf(char *buf, size_t size, const char *fmt, ...)
{
	va_list ap;
	va_start(ap, fmt);
	int n = fmt_vsnprintf(buf, size, fmt, ap);
	va_end(ap);
	return n;
}
