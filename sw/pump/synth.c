#include "synth.h"
#include "s302m.h"
#include "ts.h"
#include "util.h"

uint32_t synth_xorshift(uint32_t *x)
{
	uint32_t v = *x;
	v ^= v << 13;
	v ^= v >> 17;
	v ^= v << 5;
	return *x = v;
}

int32_t synth_sample(uint32_t x)
{
	return (int32_t)(x % (2u * SYNTH_AMP_24)) - SYNTH_AMP_24;
}

uint8_t fs_code_of(uint32_t hz)
{
	return hz == 32000 ? 1 : hz == 44100 ? 2 : hz == 48000 ? 3 : 0;
}

uint32_t fs_hz_of(unsigned code)
{
	return code == 1 ? 32000 : code == 2 ? 44100 : code == 3 ? 48000 : 0;
}

uint64_t aud_header_word(const struct cap_index *e, int b_first)
{
	return 1ull << 63 | (uint64_t)(e->seq & 0x7F) << 56 | (uint64_t)e->dropped << 40 |
	       (uint64_t)(e->disc ? 1 : 0) << 38 | (uint64_t)(b_first ? 1 : 0) << 37 |
	       (uint64_t)(e->fs_code & 7) << 33 | (e->pts & PTS_MASK);
}

void synth_init(struct synth *s, uint8_t *ring, uint32_t size, uint32_t fs_hz)
{
	void (*clean)(uintptr_t, uint32_t) = s->clean;
	mem_set(s, 0, sizeof *s);
	s->clean = clean;
	s->ring = ring;
	s->size = size & ~7u;
	s->fs_hz = fs_code_of(fs_hz) ? fs_hz : 48000;
	s->fs_code = fs_code_of(s->fs_hz);
	aud_channel_status(s->cs, s->fs_hz);
}

void aud_channel_status(uint8_t cs[24], uint32_t fs_hz)
{
	/* IEC 60958-3 consumer channel status: byte 0 bit 2 = copying permitted; byte 3 bits
	 * 0-3 = fs (48k 0010, 44.1k 0000, 32k 0011); byte 4 bit 0 = max 24 bit, bits 1-3 = 101
	 * (24 bit) */
	mem_set(cs, 0, 24);
	cs[0] = 0x04;
	cs[3] = fs_hz == 48000 ? 0x02 : fs_hz == 32000 ? 0x03 : 0x00;
	cs[4] = 0x0B;
}

uint64_t aud_word(uint32_t l, uint32_t r, unsigned i, const uint8_t cs[24])
{
	uint64_t c = cs[(i / 8) % 24] >> (i % 8) & 1;
	return (uint64_t)(r & 0xFFFFFFu) << 24 | (l & 0xFFFFFFu) | (i == 0 ? AUDW_B : 0) |
	       (c ? AUDW_C_L | AUDW_C_R : 0);
}

int synth_mute(struct synth *s, uint64_t from, uint64_t to)
{
	if (s->n_mute >= SYNTH_MUTE_N)
		return -1;
	s->mute_from[s->n_mute] = from;
	s->mute_to[s->n_mute] = to;
	s->n_mute++;
	return 0;
}

static int muted(const struct synth *s, uint64_t k)
{
	for (unsigned i = 0; i < s->n_mute; i++)
		if (k >= s->mute_from[i] && k < s->mute_to[i])
			return 1;
	return 0;
}

void synth_start(struct synth *s, uint64_t now90)
{
	s->wr = 0;
	s->used = 0;
	s->ih = s->it = 0;
	s->t0 = now90 & PTS_MASK;
	s->n = 0;
	s->xl = 0x1234567u + s->fs_hz;
	s->xr = 0x7654321u + s->fs_hz;
	s->seq = 0;
	s->pend_drop = 0;
	s->blocks = s->dropped_blocks = 0;
}

static uint64_t sample_time(const struct synth *s, uint64_t k)
{
	return (s->t0 + k * 90000u / s->fs_hz) & PTS_MASK;
}

static void put_word(struct synth *s, uint64_t w)
{
	uint8_t *p = s->ring + s->wr;
	for (int i = 0; i < 8; i++)             /* little-endian, as the PL's 64-bit AXI beat */
		p[i] = (uint8_t)(w >> (8 * i));
	s->wr += 8;
	if (s->wr >= s->size)
		s->wr = 0;
}

unsigned synth_run(struct synth *s, uint64_t now90, unsigned max_blocks)
{
	unsigned made = 0;
	while (made < max_blocks) {
		uint64_t t_end = sample_time(s, s->n + SYNTH_BLK);
		if ((int64_t)(((now90 - t_end) & PTS_MASK) << 31) < 0)   /* now < t_end (33-bit) */
			break;
		uint32_t bytes = (1 + SYNTH_BLK) * 8;
		int room = s->used + bytes <= s->size && (s->it - s->ih) < SYNTH_IDX_N;
		uint64_t w[SYNTH_BLK];
		for (unsigned i = 0; i < SYNTH_BLK; i++) {
			uint32_t l = (uint32_t)synth_sample(synth_xorshift(&s->xl));
			uint32_t r = (uint32_t)synth_sample(synth_xorshift(&s->xr));
			w[i] = aud_word(l, r, i, s->cs);
		}
		if (s->n_mute && muted(s, s->n)) {
			/* the source sends nothing: no block, no drop */
		} else if (room) {
			struct cap_index e;
			mem_set(&e, 0, sizeof e);
			e.off = s->wr;
			e.words = 1 + SYNTH_BLK;
			e.pts = sample_time(s, s->n);
			e.seq = s->seq;
			e.fs_code = s->fs_code;
			e.disc = s->pend_drop != 0;
			e.dropped = (uint16_t)(s->pend_drop > 0xFFFF ? 0xFFFF : s->pend_drop);
			uint32_t first = s->wr;
			put_word(s, aud_header_word(&e, 1));
			for (unsigned i = 0; i < SYNTH_BLK; i++)
				put_word(s, w[i]);
			if (s->clean) {
				if (first + bytes <= s->size) {
					s->clean((uintptr_t)(s->ring + first), bytes);
				} else {
					s->clean((uintptr_t)(s->ring + first), s->size - first);
					s->clean((uintptr_t)s->ring, bytes - (s->size - first));
				}
			}
			s->used += bytes;
			s->idx[s->it % SYNTH_IDX_N] = e;
			s->it++;
			s->seq = (uint8_t)((s->seq + 1) & 0x7F);
			s->pend_drop = 0;
			s->blocks++;
		} else {
			s->pend_drop += SYNTH_BLK;
			s->dropped_blocks++;
		}
		s->n += SYNTH_BLK;
		made++;
	}
	return made;
}

int synth_peek(const struct synth *s, struct cap_index *e)
{
	if (s->ih == s->it)
		return 0;
	*e = s->idx[s->ih % SYNTH_IDX_N];
	return 1;
}

void synth_pop(struct synth *s)
{
	if (s->ih != s->it)
		s->ih++;
}

void synth_release(struct synth *s, uint32_t rptr)
{
	/* bytes between the oldest unreleased byte (wr - used) and rptr */
	uint32_t start = (s->wr + s->size - s->used) % s->size;
	uint32_t n = (rptr + s->size - start) % s->size;
	if (n == 0 && s->used == s->size && rptr == start)
		n = s->size;
	if (n > s->used)
		n = s->used;
	s->used -= n;
}
