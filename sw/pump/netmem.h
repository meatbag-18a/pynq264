/* DDR used by the GEM0 DMA (sw/pump/README.md "Memory map"). Fixed addresses below pump's
 * image (0x04000000), in the 1-64 MB range nothing else uses once pump runs.
 *
 * Descriptors live in the 1 MB section at 0x00100000, which cache.c maps normal
 * NON-CACHEABLE: an 8-byte descriptor shares its 32-byte cache line with three others, so
 * cleaning or invalidating one would clobber or drop the GEM's write-back to its neighbours.
 * Uncached descriptors need only barriers (dmb/dsb). Frame buffers are cached (write-back) and
 * maintained by range: RX buffers invalidated before the CPU reads a frame, TX buffers and the
 * test pattern cleaned before the GEM reads them. All buffers are 64-byte aligned. */
#ifndef PUMP_NETMEM_H
#define PUMP_NETMEM_H

#define NC_BASE         0x00100000u   /* 1 MB, normal non-cacheable (cache.c) */
#define RX_RING_N       128u
#define TX_RING_N       512u          /* 256 two-buffer frames, ~3 ms of 1 Gb/s */
#define RX_DESC_BASE    (NC_BASE + 0x0000u)                 /* 128 x 8 B */
#define TX_DESC_BASE    (NC_BASE + 0x1000u)                 /* 512 x 8 B */

#define RX_BUF_SIZE     1536u         /* = dma_cfg RX buffer size 24 x 64 B; a whole frame */
#define RX_BUF_BASE     0x00200000u   /* 128 x 1536 B = 192 KB */
#define TX_BUF_SIZE     1536u         /* one per TX descriptor slot: a header or a whole frame */
#define TX_BUF_BASE     0x00300000u   /* 512 x 1536 B = 768 KB, up to 0x003C0000 */

#define PATTERN_BASE    0x00400000u   /* test-stream payload source, 1 MB */
#define PATTERN_BYTES   0x00100000u

#endif
