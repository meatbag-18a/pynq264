/* Throughput-test datagram (docs/protocol.md "Test stream"). The UDP payload is a 16-byte test
 * header, built by the CPU in the frame's header buffer after Eth/IP/UDP, followed by bytes
 * the GEM reads straight from the 1 MB pattern area in DDR (PATTERN_BASE) at `offset`:
 *
 *   0  u32 magic 'PMP1' (0x504D5031)      all big-endian
 *   4  u32 sequence number (from 0 per stream)
 *   8  u32 offset of the DDR payload in the pattern area
 *  12  u32 board time, microseconds (low 32 bits)
 *  16  payload: pattern bytes [offset, offset + len - 16)
 *
 * The pattern is little-endian 32-bit words, word i = i * 0x9E3779B1 (mod 2^32), so a
 * receiver can check any datagram's payload from its offset. Pure: also used by the host test. */
#ifndef PUMP_TPUT_H
#define PUMP_TPUT_H
#include <stdint.h>
#include "util.h"

#define TPUT_MAGIC      0x504D5031u
#define TPUT_HDR        16u
#define TPUT_MULT       0x9E3779B1u

static inline void tput_hdr(uint8_t *p, uint32_t seq, uint32_t offset, uint32_t t_us)
{
	put32(p, TPUT_MAGIC);
	put32(p + 4, seq);
	put32(p + 8, offset);
	put32(p + 12, t_us);
}

static inline uint32_t tput_word(uint32_t i) { return i * TPUT_MULT; }

/* Next payload offset: step by the payload length rounded up to a word, wrap so that
 * [offset, offset + plen) stays inside the area. */
static inline uint32_t tput_next_offset(uint32_t off, uint32_t plen, uint32_t area)
{
	off += (plen + 3u) & ~3u;
	if (off + plen > area)
		off = 0;
	return off;
}

#endif
