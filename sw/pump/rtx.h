/* Retransmission mode (docs/protocol.md "rtx"): datagram header, the window of sent datagrams
 * (sequence number -> DDR datagram buffer slot), the NACK queue and the retransmission rate
 * limit. Pure; host-tested.
 *
 * rtx datagram = 16-byte header + 7 x 188-byte TS packets:
 *   0  u32 magic 'PMTS' (0x504D5453)   big-endian
 *   4  u8  version (1)
 *   5  u8  flags: bit 0 = retransmission
 *   6  u16 header length (16; receivers skip this many bytes)
 *   8  u32 sequence number (0 at each start, +1 per datagram, wraps)
 *  12  u32 stream id (new at each start)
 * Every datagram buffer slot holds one sent datagram's TS bytes until it is reused nslots
 * datagrams later; a sequence number can be re-sent while it is among the last
 * nslots - guard sent (the guard covers frames still queued in the GEM). */
#ifndef PUMP_RTX_H
#define PUMP_RTX_H
#include <stdint.h>

#define RTX_MAGIC       0x504D5453u
#define RTX_VERSION     1u
#define RTX_HDR         16u
#define RTX_F_RETX      0x01u
#define RTX_QN          64u            /* pending NACK ranges */
#define RTX_BURST_BYTES (64u * 1400u)  /* token bucket depth */

void rtx_hdr(uint8_t *p, uint32_t seq, uint32_t stream_id, unsigned flags);

struct rtx_range { uint32_t first, count; };

struct rtx_counters {
	uint32_t nacks;                /* NACK ranges received */
	uint64_t requested;            /* datagrams asked for */
	uint64_t queued, resent;
	uint64_t expired;              /* asked for but outside the window (or not yet sent) */
	uint64_t q_full;               /* not queued: the range queue was full */
};

struct rtx {
	uint32_t nslots, guard;
	uint32_t head_seq;             /* next sequence number to send */
	uint32_t head_slot;            /* the slot it goes into */
	uint32_t filled;               /* slots holding sent datagrams */
	struct rtx_range q[RTX_QN];
	unsigned qh, qt;
	uint32_t mbps;                 /* retransmission rate limit */
	uint32_t tokens;               /* bytes */
	uint32_t last_us;
	int have_us;
	struct rtx_counters c;
};

void rtx_init(struct rtx *r, uint32_t nslots, uint32_t guard, uint32_t mbps);
/* A new datagram: returns its slot (its sequence number is head_seq before the call). */
uint32_t rtx_push(struct rtx *r);
/* How many of the most recent datagrams can be re-sent */
uint32_t rtx_window(const struct rtx *r);
/* 1 and the slot if seq is in the window */
int rtx_lookup(const struct rtx *r, uint32_t seq, uint32_t *slot);
/* NACK [first, first + count): queues the part in the window; returns the number queued and
 * adds the rest to *expired. */
uint32_t rtx_nack(struct rtx *r, uint32_t first, uint32_t count, uint32_t *expired);
/* The next retransmission if the rate limit allows `bytes` now: 1 + seq + slot. */
int rtx_next(struct rtx *r, uint32_t now_us, unsigned bytes, uint32_t *seq, uint32_t *slot);
uint32_t rtx_pending(const struct rtx *r);   /* datagrams queued */

#endif
