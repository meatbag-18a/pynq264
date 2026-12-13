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

/* Stream datagram buffers (tsnet.c): one slot per sent datagram, holding its 7 TS packets
 * (1316 bytes, CPU-built, cleaned to DDR); the GEM sends a header buffer plus a descriptor
 * pointing at the slot, and rtx re-sends from the slot. The slots are the retransmission
 * window: 49152 - DGRAM_GUARD datagrams = 2.1 s at 240 Mb/s of TS (mode A's maximum),
 * 0.56 s at 900 Mb/s (README "Retransmission window"). */
#define DGRAM_BASE      0x06000000u
#define DGRAM_STRIDE    1344u         /* 1316 rounded up to 32-byte cache lines */
#define DGRAM_SLOTS     49152u        /* 63 MB, up to 0x09F00000 */
#define DGRAM_GUARD     1024u         /* newest slots not offered for re-sending */

/* Audio ring written by the PL (or the synthetic source), docs/capture-interface.md */
#define AUD_RING_BASE   0x0A000000u
#define AUD_RING_BYTES  0x00100000u   /* 1 MiB: ~1.4 s of 48 kHz blocks */

/* H.264 NAL ring written by the PL encoder (mode A), docs/encoder-interface.md (DRAFT):
 * 16 MiB = 0.55 s at 240 Mb/s, >= 2 frames at the rate control's frame cap */
#define NAL_RING_BASE   0x0B000000u
#define NAL_RING_BYTES  0x01000000u
/* Mode A encoder buffers in DDR, written and read only by the PL (the CPU never touches them):
 * two reference frames and three input frames, MB-tiled, 4 MiB each (a 1920 x 1088 frame is
 * 3,133,440 bytes). docs/encoder-interface.md "DDR address plan". */
#define ENC_REF_BASE_ADDR 0x0A800000u   /* 0x0A800000-0x0AFFFFFF */
#define ENC_IN_BASE_ADDR  0x0E000000u   /* 0x0E000000-0x0EBFFFFF */

#endif
