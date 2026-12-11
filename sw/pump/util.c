#include "util.h"

void mem_copy(void *dst, const void *src, size_t n)
{
	uint8_t *d = dst;
	const uint8_t *s = src;
	if ((((uintptr_t)d | (uintptr_t)s) & 3) == 0) {
		for (; n >= 4; n -= 4, d += 4, s += 4)
			*(uint32_t *)(void *)d = *(const uint32_t *)(const void *)s;
	}
	while (n--)
		*d++ = *s++;
}

void mem_set(void *dst, int c, size_t n)
{
	uint8_t *d = dst;
	while (n--)
		*d++ = (uint8_t)c;
}

int mem_cmp(const void *a, const void *b, size_t n)
{
	const uint8_t *x = a, *y = b;
	for (size_t i = 0; i < n; i++)
		if (x[i] != y[i])
			return x[i] < y[i] ? -1 : 1;
	return 0;
}

size_t str_len(const char *s)
{
	size_t n = 0;
	while (s[n])
		n++;
	return n;
}

static int is_end(char c) { return c == 0 || c == ' ' || c == '\t' || c == '\r' || c == '\n'; }

const char *skip_ws(const char *s)
{
	while (*s == ' ' || *s == '\t')
		s++;
	return s;
}

size_t word_len(const char *s)
{
	size_t n = 0;
	while (!is_end(s[n]))
		n++;
	return n;
}

int word_is(const char *s, const char *w)
{
	size_t n = word_len(s);
	return n == str_len(w) && mem_cmp(s, w, n) == 0;
}

size_t parse_uint(const char *s, uint32_t *v)
{
	size_t i = 0;
	uint64_t x = 0;
	if (s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) {
		i = 2;
		size_t start = i;
		for (;; i++) {
			char c = s[i];
			unsigned d;
			if (c >= '0' && c <= '9') d = (unsigned)(c - '0');
			else if (c >= 'a' && c <= 'f') d = (unsigned)(c - 'a' + 10);
			else if (c >= 'A' && c <= 'F') d = (unsigned)(c - 'A' + 10);
			else break;
			x = x * 16 + d;
			if (x > 0xFFFFFFFFu)
				return 0;
		}
		if (i == start)
			return 0;
	} else {
		for (; s[i] >= '0' && s[i] <= '9'; i++) {
			x = x * 10 + (unsigned)(s[i] - '0');
			if (x > 0xFFFFFFFFu)
				return 0;
		}
		if (i == 0)
			return 0;
	}
	*v = (uint32_t)x;
	return i;
}

size_t parse_ip(const char *s, uint32_t *ip)
{
	uint32_t v = 0;
	size_t i = 0;
	for (int k = 0; k < 4; k++) {
		size_t n = 0;
		uint32_t o = 0;
		while (s[i + n] >= '0' && s[i + n] <= '9' && n < 4)
			o = o * 10 + (uint32_t)(s[i + n++] - '0');
		if (n == 0 || n > 3 || o > 255)
			return 0;
		i += n;
		v = v << 8 | o;
		if (k < 3) {
			if (s[i] != '.')
				return 0;
			i++;
		}
	}
	if (s[i] >= '0' && s[i] <= '9')
		return 0;
	*ip = v;
	return i;
}

static char *put_dec(char *p, unsigned v)
{
	char t[4];
	int n = 0;
	do
		t[n++] = (char)('0' + v % 10);
	while ((v /= 10) != 0);
	while (n)
		*p++ = t[--n];
	return p;
}

char *fmt_ip(char *buf, uint32_t ip)
{
	char *p = buf;
	for (int k = 3; k >= 0; k--) {
		p = put_dec(p, (ip >> (8 * k)) & 0xFF);
		if (k)
			*p++ = '.';
	}
	*p = 0;
	return buf;
}

char *fmt_mac(char *buf, const uint8_t mac[6])
{
	static const char hex[] = "0123456789abcdef";
	char *p = buf;
	for (int i = 0; i < 6; i++) {
		*p++ = hex[mac[i] >> 4];
		*p++ = hex[mac[i] & 15];
		if (i < 5)
			*p++ = ':';
	}
	*p = 0;
	return buf;
}

int mac_valid_unicast(const uint8_t mac[6])
{
	int zero = 1, ones = 1;
	for (int i = 0; i < 6; i++) {
		if (mac[i] != 0) zero = 0;
		if (mac[i] != 0xFF) ones = 0;
	}
	return !zero && !ones && !(mac[0] & 1);
}

void mac_derive_laa(uint8_t mac[6], const uint8_t *seed, size_t n)
{
	uint64_t h = 0xcbf29ce484222325ull;          /* FNV-1a 64 */
	for (size_t i = 0; i < n; i++) {
		h ^= seed[i];
		h *= 0x100000001b3ull;
	}
	for (int i = 0; i < 6; i++)
		mac[i] = (uint8_t)(h >> (8 * (5 - i)));
	mac[0] = (uint8_t)((mac[0] & 0xFC) | 0x02);  /* locally administered, unicast */
}
