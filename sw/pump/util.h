/* Small pure helpers for sw/pump's network code: big-endian byte access, memory copy/compare
 * without the C library, number/IPv4/MAC parsing and formatting, MAC derivation. Pure: also
 * built for the host test (make pump-test). */
#ifndef PUMP_UTIL_H
#define PUMP_UTIL_H
#include <stddef.h>
#include <stdint.h>

static inline uint16_t get16(const uint8_t *p) { return (uint16_t)(p[0] << 8 | p[1]); }
static inline uint32_t get32(const uint8_t *p)
{
	return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}
static inline void put16(uint8_t *p, uint32_t v) { p[0] = (uint8_t)(v >> 8); p[1] = (uint8_t)v; }
static inline void put32(uint8_t *p, uint32_t v)
{
	p[0] = (uint8_t)(v >> 24); p[1] = (uint8_t)(v >> 16); p[2] = (uint8_t)(v >> 8); p[3] = (uint8_t)v;
}

/* Not memcpy/memset/memcmp: the target has no C library and the host test links libc's. */
void mem_copy(void *dst, const void *src, size_t n);
void mem_set(void *dst, int c, size_t n);
int mem_cmp(const void *a, const void *b, size_t n);
size_t str_len(const char *s);

/* Parsers return the number of characters consumed, 0 on error. */
size_t parse_uint(const char *s, uint32_t *v);        /* decimal, or hex with 0x */
size_t parse_ip(const char *s, uint32_t *ip);         /* dotted quad -> host-order u32 */
/* "a.b.c.d" into buf (>= 16 bytes); returns buf */
char *fmt_ip(char *buf, uint32_t ip);
/* "aa:bb:cc:dd:ee:ff" into buf (>= 18 bytes); returns buf */
char *fmt_mac(char *buf, const uint8_t mac[6]);

/* Skip spaces/tabs; next word (up to a space, tab, CR, LF or NUL): returns its length. */
const char *skip_ws(const char *s);
size_t word_len(const char *s);
int word_is(const char *s, const char *w);   /* the next word equals w */

/* A MAC usable as a unicast station address: not all-zero, not all-ones, I/G bit clear */
int mac_valid_unicast(const uint8_t mac[6]);
/* Locally administered unicast MAC (first octet x2/x6/xA/xE) from `n` bytes of per-board
 * entropy (e.g. the QSPI flash's factory random number): FNV-1a 64 over the bytes, low 48 bits,
 * then the U/L bit set and the I/G bit cleared. */
void mac_derive_laa(uint8_t mac[6], const uint8_t *seed, size_t n);

#endif
