/* Descriptor ring index math and the GEM's 32-bit descriptor format (UG585 16.3.5/16.3.6,
 * "Receive/Transmit Buffer Descriptor"). Pure: also used by the host test.
 *
 * Rings use free-running 32-bit producer/consumer counters; the slot is counter & (n - 1), so
 * n must be a power of two. One slot always stays empty: the GEM must find a descriptor it
 * doesn't own (TX used bit set) after the last queued frame, or it would run on round the
 * ring. */
#ifndef PUMP_RING_H
#define PUMP_RING_H
#include <stdint.h>

static inline uint32_t ring_slot(uint32_t i, uint32_t n) { return i & (n - 1); }
static inline uint32_t ring_used(uint32_t head, uint32_t tail) { return head - tail; }
static inline uint32_t ring_free(uint32_t head, uint32_t tail, uint32_t n)
{
	return n - 1 - (head - tail);
}
static inline int ring_is_last(uint32_t i, uint32_t n) { return ring_slot(i, n) == n - 1; }

/* Both descriptor kinds: two 32-bit words */
struct gem_desc {
	volatile uint32_t addr;
	volatile uint32_t ctrl;
};

/* RX word 0: buffer address bits 31:2 (we keep buffers 64-byte aligned), wrap, ownership */
#define RXD_OWN         (1u << 0)    /* 1 = the GEM wrote a frame: software owns it */
#define RXD_WRAP        (1u << 1)    /* last descriptor of the ring */
#define RXD_ADDR_MASK   0xFFFFFFFCu
/* RX word 1 (written by the GEM) */
#define RXD_LEN_MASK    0x1FFFu      /* frame length (FCS stripped: net_cfg.FCS_REMOVE) */
#define RXD_SOF         (1u << 14)
#define RXD_EOF         (1u << 15)
#define RXD_CSUM_SHIFT  22           /* 00 none checked, 01 IP ok, 10 IP+TCP ok, 11 IP+UDP ok */
#define RXD_BCAST       (1u << 31)

/* TX word 1 */
#define TXD_LEN_MASK    0x3FFFu
#define TXD_LAST        (1u << 15)   /* last buffer of the frame */
#define TXD_NOCRC       (1u << 16)
#define TXD_CSUM_SHIFT  20           /* 3-bit checksum offload status, written back */
#define TXD_LATE_COLL   (1u << 26)
#define TXD_AHB_ERR     (1u << 27)
#define TXD_RETRY_LIM   (1u << 29)
#define TXD_WRAP        (1u << 30)
#define TXD_USED        (1u << 31)   /* 1 = software owns it; set back by the GEM on the first
                                        descriptor of a frame once it's sent */

static inline uint32_t txd_ctrl(uint32_t len, int last, int wrap)
{
	return (len & TXD_LEN_MASK) | (last ? TXD_LAST : 0) | (wrap ? TXD_WRAP : 0);
}
static inline uint32_t rxd_addr(uint32_t buf, int wrap)
{
	return (buf & RXD_ADDR_MASK) | (wrap ? RXD_WRAP : 0);
}

#endif
