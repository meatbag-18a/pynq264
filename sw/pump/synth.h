/* Synthetic audio source: a software stand-in for the PL's audio capture path (Phase 5,
 * docs/capture-interface.md). It writes the DDR audio ring in exactly the PL's format (the
 * audio FIFO's 64-bit words: a block header word, then one word per sample; wrapping) and
 * keeps an index FIFO with the same fields as the PL's, so pump's whole PS pipeline (ring
 * reading, SMPTE 302M packing, TS mux, network, retransmission) and the PC tools can be
 * tested on the board without the capture bitstream, and on the host (make pump-test).
 *
 * Content: the deterministic stereo PCM of sw/jtag/gen_pcm_test.py at -24 dBFS, 24 bit: per
 * channel an xorshift32 sequence (seeds 0x1234567 + fs, 0x7654321 + fs), sample =
 * (x mod 2*amp) - amp. Sample 0 is the first sample after synth_start(), so a stream's
 * decoded audio equals test<fs>k_s32.wav from its first sample (test/check_ts.py).
 * Blocks: 192 samples, aligned (B on the first sample), PTS = start + floor(k * 90000 / fs)
 * for the block's first sample k, available once the next block's first sample time has
 * passed (as the PL does). C bits: a consumer channel status block (copy permitted, fs, 24
 * bit), V = U = 0. A full ring or index FIFO drops whole blocks; the next header has the
 * discontinuity flag and the dropped sample count, as the PL's. Pure. */
#ifndef PUMP_SYNTH_H
#define PUMP_SYNTH_H
#include <stdint.h>

#define SYNTH_BLK       192u
#define SYNTH_IDX_N     256u
#define SYNTH_AMP_24    529285      /* int(2^23 * 10^(-24/20)), gen_pcm_test.py's -24 dBFS */
#define SYNTH_MUTE_N    8

/* One index FIFO entry (the PL's index FIFO has the same fields) */
struct cap_index {
	uint32_t off;          /* ring byte offset of the block header word */
	uint32_t words;        /* block length in 64-bit words, header included */
	uint64_t pts;          /* 33-bit 90 kHz PTS of the first sample */
	uint8_t seq;           /* 7-bit block sequence number */
	uint8_t fs_code;       /* CEA-861 SF: 1 32k, 2 44.1k, 3 48k, 0 unknown */
	uint8_t disc;          /* discontinuity before this block */
	uint16_t dropped;      /* samples dropped since the previous block (saturating) */
	uint8_t pl_dropped;    /* PL only: blocks the capture engine dropped before this one */
	uint8_t err;           /* PL only: an HP0 write error hit this block */
};

struct synth {
	uint8_t *ring;         /* ring memory (CPU address) */
	uint32_t size;         /* bytes, a multiple of 8 */
	uint32_t wr;           /* PL write offset */
	uint32_t used;         /* bytes written and not yet released */
	struct cap_index idx[SYNTH_IDX_N];
	unsigned ih, it;       /* index FIFO head (next to read), tail (next to write) */
	uint32_t fs_hz;
	uint8_t fs_code;
	uint64_t t0;           /* 90 kHz time of sample 0 */
	uint64_t n;            /* samples generated */
	uint32_t xl, xr;
	uint8_t seq;
	uint32_t pend_drop;    /* samples dropped since the last written block */
	uint32_t blocks, dropped_blocks;
	uint8_t cs[24];        /* channel status block for the C bits */
	/* test hook: sample ranges [from, to) in which the source sends nothing (no blocks, no
	 * drop, no discontinuity: an HDMI source without audio); the PCM sequence runs on */
	uint64_t mute_from[SYNTH_MUTE_N], mute_to[SYNTH_MUTE_N];
	unsigned n_mute;
	void (*clean)(uintptr_t addr, uint32_t len);   /* cache clean after writing, or NULL */
};

/* fs_hz: 32000, 44100 or 48000 */
void synth_init(struct synth *s, uint8_t *ring, uint32_t size, uint32_t fs_hz);
/* Test hook (pumphost --mute): no blocks for samples [from, to) (whole blocks whose first
 * sample is in the range); kept by synth_start, cleared by synth_init. 0 if full. */
int synth_mute(struct synth *s, uint64_t from, uint64_t to);
void synth_start(struct synth *s, uint64_t now90);   /* reset: sample 0 at now90 */
/* Produce every block whose last sample time has passed (at most max_blocks); returns the
 * number produced (written or dropped). */
unsigned synth_run(struct synth *s, uint64_t now90, unsigned max_blocks);
/* Index FIFO: 1 and the oldest entry, or 0 if empty; pop removes it. */
int synth_peek(const struct synth *s, struct cap_index *e);
void synth_pop(struct synth *s);
/* The consumer has released the ring up to byte offset rptr (exclusive). */
void synth_release(struct synth *s, uint32_t rptr);

/* Shared helpers: the sample/flag sequence (tests regenerate it) */
uint32_t synth_xorshift(uint32_t *x);
int32_t synth_sample(uint32_t x);    /* x mod 2*amp - amp */
uint8_t fs_code_of(uint32_t hz);     /* CEA-861 SF code, 0 if none */
uint32_t fs_hz_of(unsigned code);    /* 0 if not 32/44.1/48 kHz */
uint64_t aud_header_word(const struct cap_index *e, int b_first);
/* IEC 60958-3 consumer channel status block (copying permitted, fs, 24 bit) for the C bits */
void aud_channel_status(uint8_t cs[24], uint32_t fs_hz);
/* An audio FIFO word for frame i (0..191) of a channel status block: samples L, R (24-bit),
 * B on frame 0, C from cs, V = U = 0 */
uint64_t aud_word(uint32_t l, uint32_t r, unsigned i, const uint8_t cs[24]);

#endif
