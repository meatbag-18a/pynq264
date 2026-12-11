/* GCC may emit calls to these even with -ffreestanding -fno-builtin (struct copies and
 * initialisers): the C-library names, backed by util.c. Target only; the host test uses libc. */
#include <stddef.h>
#include "util.h"

void *memcpy(void *dst, const void *src, size_t n);
void *memset(void *dst, int c, size_t n);
int memcmp(const void *a, const void *b, size_t n);

void *memcpy(void *dst, const void *src, size_t n)
{
	mem_copy(dst, src, n);
	return dst;
}

void *memset(void *dst, int c, size_t n)
{
	mem_set(dst, c, n);
	return dst;
}

int memcmp(const void *a, const void *b, size_t n)
{
	return mem_cmp(a, b, n);
}
