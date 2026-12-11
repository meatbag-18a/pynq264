#include "s302m.h"
#include "util.h"

unsigned s302m_header(uint8_t *p, unsigned pairs)
{
	put16(p, pairs * S302M_PAIR);       /* audio_packet_size */
	put16(p + 2, 2u << 4);              /* 2 channels (0), channel_id 0, 24 bit (2), align 0 */
	return S302M_HDR;
}

static inline uint32_t rev24(uint32_t x)
{
	x = (x & 0x55555555u) << 1 | (x >> 1 & 0x55555555u);
	x = (x & 0x33333333u) << 2 | (x >> 2 & 0x33333333u);
	x = (x & 0x0F0F0F0Fu) << 4 | (x >> 4 & 0x0F0F0F0Fu);
	x = x << 24 | (x & 0xFF00u) << 8 | (x >> 8 & 0xFF00u) | x >> 24;
	return x >> 8;
}

unsigned s302m_pack(uint8_t *p, const uint64_t *w, unsigned n)
{
	for (unsigned i = 0; i < n; i++, p += S302M_PAIR) {
		uint64_t s = w[i];
		int bad = (s & AUDW_ECC) != 0;
		unsigned vucf_l = ((s & (AUDW_V_L | AUDW_PAR_L)) || bad ? 8u : 0) |
		                  (s & AUDW_U_L ? 4u : 0) | (s & AUDW_C_L ? 2u : 0) | (s & AUDW_B ? 1u : 0);
		unsigned vucf_r = ((s & (AUDW_V_R | AUDW_PAR_R)) || bad ? 8u : 0) |
		                  (s & AUDW_U_R ? 4u : 0) | (s & AUDW_C_R ? 2u : 0);
		uint32_t l = rev24((uint32_t)s & 0xFFFFFFu);
		uint32_t r = rev24((uint32_t)(s >> 24) & 0xFFFFFFu);
		/* 56 bits: [55:32] L, [31:28] VUCF L, [27:4] R, [3:0] VUCF R */
		uint32_t hi = l << 8 | vucf_l << 4 | r >> 20;        /* bits 55..24 */
		uint32_t lo = r << 4 | vucf_r;                         /* bits 23..0 (24 bits) */
		p[0] = (uint8_t)(hi >> 24);
		p[1] = (uint8_t)(hi >> 16);
		p[2] = (uint8_t)(hi >> 8);
		p[3] = (uint8_t)hi;
		p[4] = (uint8_t)(lo >> 16);
		p[5] = (uint8_t)(lo >> 8);
		p[6] = (uint8_t)lo;
	}
	return n * S302M_PAIR;
}
