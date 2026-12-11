/* MMU (flat 1 MB sections), L1 + PL310 L2 caches, and range maintenance for DMA buffers. */
#ifndef PUMP_CACHE_H
#define PUMP_CACHE_H
#include <stdint.h>

#define CACHE_LINE 32u    /* L1 and L2 line size on the Zynq-7000 */

void mmu_cache_init(void);                         /* MMU + L1 I/D + L2 on */

/* By address range (VA = PA: the map is flat). Ranges are widened to whole lines. */
void dcache_clean_range(uintptr_t addr, uint32_t len);       /* CPU wrote, DMA will read */
void dcache_invalidate_range(uintptr_t addr, uint32_t len);  /* DMA wrote, CPU will read */
void dcache_flush_range(uintptr_t addr, uint32_t len);       /* clean + invalidate */

uint32_t sctlr_read(void);
int l2_enabled(void);

#endif
