/* TS stream engine (pure; host-tested and used by the host loopback build): the mux fills
 * datagram buffer slots at the TS rate, each is sent as a prefix (nothing, or the rtx
 * header) plus the slot (zero-copy on the board: a GEM descriptor points at the slot in
 * DDR), and in rtx mode NACKed datagrams are re-sent from their slots under a rate limit.
 * The hardware specifics (slot memory, cache, GEM, sockets on the host) are callbacks. */
#ifndef PUMP_TSS_H
#define PUMP_TSS_H
#include <stdint.h>
#include "mux.h"
#include "rtx.h"

enum stream_fmt { FMT_TS = 0, FMT_RTX = 1, FMT_TEST = 2 };

struct tss_ops {
	void *ctx;
	uint8_t *(*slot)(void *ctx, uint32_t i);           /* datagram buffer i (TS_DGRAM bytes) */
	void (*slot_written)(void *ctx, uint32_t i);       /* CPU done writing it (cache clean) */
	unsigned (*tx_room)(void *ctx);                    /* datagrams that can be queued now */
	/* queue one datagram: prefix (plen bytes, may be 0) + slot i */
	void (*send)(void *ctx, const uint8_t *prefix, unsigned plen, uint32_t i);
};

struct tss {
	struct tss_ops ops;
	int fmt;
	uint32_t stream_id;
	struct mux mux;
	struct rtx rtx;
	uint64_t dgrams, bytes;          /* first transmissions; UDP payload bytes incl. resends */
	uint32_t max_behind90;           /* largest backlog seen (scheduling lateness) */
};

void tss_start(struct tss *s, const struct tss_ops *ops, const struct mux_src *src, int fmt,
               uint32_t ts_rate, uint32_t delay_ms, uint32_t rtx_mbps, uint32_t nslots,
               uint32_t guard, uint64_t now90, uint32_t stream_id, uint32_t audio_hz);
/* Send what is due at now90 (at most budget datagrams), then retransmissions. Returns the
 * number of datagrams queued. */
unsigned tss_poll(struct tss *s, uint64_t now90, uint32_t now_us, unsigned budget);
static inline unsigned tss_dgram_len(const struct tss *s)
{
	return (s->fmt == FMT_RTX ? RTX_HDR : 0) + TS_DGRAM;
}

#endif
