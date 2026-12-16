#include "capture.h"
#include "fmt.h"
#include "util.h"
#ifndef PUMP_HOST
#include "cache.h"
#include "capture_regs.h"
#include "netmem.h"
#include "timer.h"
#include "zynq.h"
#endif

/* The PL backend uses F1's register map (capture_regs.h, docs/capture-interface.md). For
 * that source capture_now90() is the ARM global timer (90 kHz) plus an offset locked to the
 * PL's PTS clock. Two lower bounds of the offset feed it: the PL's current-PTS register
 * (CAP_PTS_LO/HI, read before the timer: PTS - timer), read at the start and every
 * CLK_POLL_US, so the clock is right also when the source sends no audio (mode A: silence,
 * mux.h; the video PTS); and every block, which is seen after its last sample, so
 * (PTS + duration) - timer (the only bound with a design whose PTS register reads 0). The
 * offset follows the largest bound, leaking down 1 tick per second so that a drift between
 * the two crystals (<= ~100 ppm) is tracked. */
struct cap_stats cap_stats;
struct synth cap_synth;
static enum cap_src src;
static int running;
static int held;                       /* a block was handed out and not yet released */
static uint32_t held_end;              /* its end offset (the next read pointer) */
static uint8_t *ring;
static uint32_t ring_size;
static uint32_t held_bytes;
static int clk_valid;                  /* PL: the offset below has been set (PTS register or block) */
#ifndef PUMP_HOST
static uint32_t rd_count;              /* PL: bytes released (free-running, = RD_PTR) */
static int64_t clk_off;                /* PL PTS - timer90 */
static uint64_t clk_leak_t;
static uint64_t clk_poll_t;            /* timer_us of the last PTS register read */
#define CLK_POLL_US 20000u
#endif

#ifdef PUMP_HOST
static uint64_t (*host_now90)(void);
void capture_host_init(uint8_t *r, uint32_t size, uint64_t (*now90)(void))
{
	ring = r;
	ring_size = size;
	host_now90 = now90;
}
#define RING_CLEAN 0
static void invalidate(const void *p, uint32_t n) { (void)p; (void)n; }
#else
static void clean(uintptr_t a, uint32_t n) { dcache_clean_range(a, n); }
#define RING_CLEAN clean
static void invalidate(const void *p, uint32_t n) { dcache_invalidate_range((uintptr_t)p, n); }
static inline uint32_t capr(uint32_t off) { return REG(CAP_BASE + off); }
static inline void capw(uint32_t off, uint32_t v) { REG(CAP_BASE + off) = v; }
#define DEVCFG_INT_STS  0xF800700Cu      /* [2] PCFG_DONE */
#define SLCR_LVL_SHFTR  0xF8000900u      /* 0xF: PS<->PL level shifters on */
#endif

enum cap_src capture_source(void) { return src; }

uint64_t capture_now90(void)
{
#ifdef PUMP_HOST
	return host_now90() & PTS_MASK;
#else
	uint64_t t = timer_us() * 9u / 100u;
	if (src == CAP_SRC_PL)
		return (uint64_t)((int64_t)t + clk_off) & PTS_MASK;
	return t & PTS_MASK;
#endif
}


#ifndef PUMP_HOST
/* The PL clock was at least `pts` at timer90 time t: a lower bound of the offset */
static void clock_bound(uint64_t pts, uint64_t t)
{
	/* offset modulo 2^33, as the signed value nearest the current one */
	int64_t cand = (int64_t)((pts - t) & PTS_MASK);
	if (clk_valid) {
		int64_t d = (int64_t)(((uint64_t)(cand - clk_off) & PTS_MASK) << 31) >> 31;
		cand = clk_off + d;
		if (t - clk_leak_t >= 90000u) {    /* leak 1 tick per second */
			clk_off--;
			clk_leak_t = t;
		}
		if (cand > clk_off)
			clk_off = cand;
	} else {
		clk_off = cand;
		clk_valid = 1;
		clk_leak_t = t;
	}
}

/* A PL block was seen now: its end time bounds the PL clock from below */
static void clock_track(uint64_t pts, uint32_t samples, unsigned fs_code)
{
	uint32_t hz = fs_hz_of(fs_code);
	uint64_t t = timer_us() * 9u / 100u;
	if (!hz)
		return;
	clock_bound((pts + (uint64_t)samples * 90000u / hz) & PTS_MASK, t);
}

/* The PL's current PTS (read LO, then HI; then the timer): 0 if the register reads 0 (a
 * design without the PTS connected, e.g. the HP0 probe) */
static int clock_read_pts(void)
{
	uint32_t lo = capr(CAP_PTS_LO);
	uint32_t hi = capr(CAP_PTS_HI) & 1u;
	uint64_t now_us = timer_us();
	clk_poll_t = now_us;
	if (!lo && !hi)
		return 0;
	clock_bound((uint64_t)hi << 32 | lo, now_us * 9u / 100u);
	return 1;
}
#endif

const char *capture_open(enum cap_src s, uint32_t synth_fs)
{
	capture_stop();
#ifndef PUMP_HOST
	ring = (uint8_t *)AUD_RING_BASE;
	ring_size = AUD_RING_BYTES;
#endif
	mem_set(&cap_stats, 0, sizeof cap_stats);
	if (s == CAP_SRC_SYNTH) {
		src = s;
		cap_synth.clean = RING_CLEAN;
		synth_init(&cap_synth, ring, ring_size, synth_fs);
		return 0;
	}
#ifdef PUMP_HOST
	return "no-pl-on-host";
#else
	if (!(REG(DEVCFG_INT_STS) & 4u))
		return "pl-not-configured";
	if ((REG(SLCR_LVL_SHFTR) & 0xFu) != 0xFu)
		return "pl-level-shifters-off";
	if (capr(CAP_MAGIC) != CAP_MAGIC_VAL)
		return "no-capture-design";
	if ((capr(CAP_VERSION) & 0xFFFFu) != CAP_IF_VERSION)
		return "capture-version";
	src = s;
	return 0;
#endif
}

void capture_start(void)
{
	held = 0;
	running = 1;
	if (src == CAP_SRC_SYNTH) {
		synth_start(&cap_synth, capture_now90());
		return;
	}
#ifndef PUMP_HOST
	/* docs/capture-interface.md "Start" */
	capw(CAP_CTRL, 0);
	capw(CAP_RING_BASE, (uint32_t)(uintptr_t)ring);
	capw(CAP_RING_SIZE, ring_size);
	capw(CAP_CTRL, CAP_CTRL_RESET);
	uint64_t t = timer_us();
	while ((capr(CAP_STATUS) & CAP_ST_RST_BUSY) && timer_us() - t < 10000u)
		;
	rd_count = 0;
	clk_valid = 0;
	capw(CAP_CTRL, CAP_CTRL_EN);
	(void)clock_read_pts();
#endif
}

void capture_stop(void)
{
	running = 0;
	held = 0;
#ifndef PUMP_HOST
	if (src == CAP_SRC_PL)
		capw(CAP_CTRL, 0);
#endif
}

void capture_poll(void)
{
	if (running && src == CAP_SRC_SYNTH)
		(void)synth_run(&cap_synth, capture_now90(), 8);
#ifndef PUMP_HOST
	if (running && src == CAP_SRC_PL && timer_us() - clk_poll_t >= CLK_POLL_US)
		(void)clock_read_pts();
#endif
}

/* Head of the index FIFO */
static int index_peek(struct cap_index *e)
{
	if (src == CAP_SRC_SYNTH)
		return synth_peek(&cap_synth, e);
#ifdef PUMP_HOST
	return 0;
#else
	uint32_t info = capr(CAP_IDX_INFO);
	if (!(info & CAP_INFO_VALID))
		return 0;
	e->off = capr(CAP_IDX_OFFSET);
	uint32_t lo = capr(CAP_IDX_HDR_LO), hi = capr(CAP_IDX_HDR_HI);
	e->words = CAP_INFO_LEN(info);
	e->seq = (uint8_t)CAP_HDR_SEQ(hi);
	e->fs_code = (uint8_t)CAP_HDR_FS(hi);
	e->disc = (info & CAP_INFO_DISC) || (hi & CAP_HDR_DISC);
	e->pts = (uint64_t)CAP_HDR_PTS32(hi) << 32 | lo;
	e->dropped = (uint16_t)CAP_HDR_DROPPED(hi);
	e->err = (info & CAP_INFO_ERR) != 0;
	e->pl_dropped = (uint8_t)CAP_INFO_DROPPED(info);
	return 1;
#endif
}

static void index_pop(void)
{
	if (src == CAP_SRC_SYNTH)
		synth_pop(&cap_synth);
#ifndef PUMP_HOST
	else
		capw(CAP_IDX_POP, 1);
#endif
}

int capture_clock_valid(void)
{
	if (src == CAP_SRC_SYNTH)
		return 1;
#ifndef PUMP_HOST
	struct cap_index e;
	if (!clk_valid && running && index_peek(&e) && e.words > 1)
		clock_track(e.pts, e.words - 1, e.fs_code);
#endif
	return clk_valid;
}

int capture_get(void *ctx, struct aud_block *b)
{
	struct cap_index e;
	(void)ctx;
	if (!running || held || !index_peek(&e))
		return 0;
	if (e.words < 1 || e.words * 8u > ring_size || (e.off & 7) || e.off >= ring_size) {
		cap_stats.bad_index++;          /* can't trust it: skip the entry, keep the pointer */
		index_pop();
		return 0;
	}
	cap_stats.axi_err_blocks += e.err;
	cap_stats.pl_dropped_blocks += e.pl_dropped;
	uint32_t bytes = e.words * 8u;
	uint32_t end = e.off + bytes;
	/* the block's words, possibly wrapped */
	if (end <= ring_size) {
		invalidate(ring + e.off, bytes);
	} else {
		invalidate(ring + e.off, ring_size - e.off);
		invalidate(ring, end - ring_size);
	}
	end %= ring_size;
	const uint64_t *hw = (const uint64_t *)(ring + e.off);
	uint64_t h = *hw;
	if (!(h >> 63) || (h & PTS_MASK) != (e.pts & PTS_MASK) || (h >> 33 & 7) != e.fs_code)
		cap_stats.hdr_mismatch++;
	uint32_t s = e.off + 8 == ring_size ? 0 : e.off + 8;   /* first sample word */
	uint32_t n = e.words - 1;
	uint32_t n0 = (ring_size - s) / 8;
	if (n0 > n)
		n0 = n;
	b->pts = e.pts & PTS_MASK;
	b->fs_code = e.fs_code;
	b->seq = e.seq;
	b->disc = e.disc;
	b->dropped = e.dropped;
	b->w[0] = (const uint64_t *)(ring + s);
	b->n[0] = n0;
	b->w[1] = (const uint64_t *)ring;
	b->n[1] = n - n0;
	held = 1;
	held_end = end;
	held_bytes = bytes;
#ifndef PUMP_HOST
	if (src == CAP_SRC_PL)
		clock_track(b->pts, n, b->fs_code);
#endif
	cap_stats.blocks++;
	return 1;
}

void capture_release(void *ctx)
{
	(void)ctx;
	if (!held)
		return;
	held = 0;
	index_pop();
	if (src == CAP_SRC_SYNTH)
		synth_release(&cap_synth, held_end);
#ifndef PUMP_HOST
	else {
		rd_count += held_bytes;          /* free-running release count */
		capw(CAP_RD_PTR, rd_count);
	}
#endif
}

unsigned capture_status(char *buf, unsigned cap)
{
	int n;
	if (src == CAP_SRC_SYNTH)
		n = fmt_snprintf(buf, cap, "cap_src=synth cap_fs=%u cap_blocks=%u cap_dropped_blocks=%u",
		                 (unsigned)cap_synth.fs_hz, (unsigned)cap_stats.blocks,
		                 (unsigned)cap_synth.dropped_blocks);
	else
		n = fmt_snprintf(buf, cap, "cap_src=pl cap_blocks=%u cap_hdr_mismatch=%u "
		                 "cap_bad_index=%u cap_pl_dropped=%u cap_axi_err=%u cap_clock=%d",
		                 (unsigned)cap_stats.blocks, (unsigned)cap_stats.hdr_mismatch,
		                 (unsigned)cap_stats.bad_index, (unsigned)cap_stats.pl_dropped_blocks,
		                 (unsigned)cap_stats.axi_err_blocks, clk_valid);
#ifndef PUMP_HOST
	/* HDMI bring-up status words (mode A build; layout 0 = not in this design) */
	if (src == CAP_SRC_PL && n > 0 && (unsigned)n < cap) {
		uint32_t st = capr(CAP_HDMI_ST);
		if (CAP_HST_LAYOUT(st)) {
			uint32_t m = capr(CAP_HDMI_MODE), t = capr(CAP_HDMI_TOTAL);
			int k = fmt_snprintf(buf + n, cap - (unsigned)n,
			                     " hdmi_st=%06x hdmi_mode=%ux%u hdmi_total=%ux%u hdmi_khz=%u",
			                     (unsigned)(st & 0xFFFFFFu), (unsigned)(m & 0x1FFFu),
			                     (unsigned)((m >> 16) & 0xFFFu), (unsigned)(t & 0x1FFFu),
			                     (unsigned)((t >> 16) & 0xFFFu),
			                     (unsigned)(capr(CAP_HDMI_CLK) & 0x3FFFFu));
			if (k > 0)
				n += k;
		}
	}
#endif
	return n < 0 ? 0 : (unsigned)n < cap ? (unsigned)n : cap - 1;
}
