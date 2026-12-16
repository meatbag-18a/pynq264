/* The encoder HAL on the PL's registers (docs/encoder-interface.md; venc_regs.h).
 * Target only; not run yet (the PL side, rtl/enc, exists in simulation only). */
#ifndef PUMP_HOST
#include "venc_pl.h"
#include "cache.h"
#include "netmem.h"
#include "timer.h"
#include "venc_regs.h"
#include "zynq.h"

#define DEVCFG_INT_STS  0xF800700Cu      /* [2] PCFG_DONE */
#define SLCR_LVL_SHFTR  0xF8000900u      /* 0xF: PS<->PL level shifters on */

static uint32_t rd_count;                /* bytes released (= RD_PTR) */

static inline uint32_t encr(uint32_t off) { return REG(ENC_BASE + off); }
static inline void encw(uint32_t off, uint32_t v) { REG(ENC_BASE + off) = v; }

static int pl_get(void *ctx, struct venc_frame *f)
{
	(void)ctx;
	uint32_t id = encr(ENC_IDX_ID);
	if (!(id & ENC_ID_VALID))
		return 0;
	uint32_t info = encr(ENC_IDX_INFO);
	f->off = encr(ENC_IDX_OFFSET) & (NAL_RING_BYTES - 1u);
	f->len = encr(ENC_IDX_LEN);
	f->pts = (uint64_t)ENC_INFO_PTS32(info) << 32 | encr(ENC_IDX_PTS_LO);
	f->idr = (info & ENC_INFO_IDR) != 0;
	f->qp = (uint8_t)ENC_INFO_QP(info);
	f->frame_num = (uint8_t)ENC_INFO_FNUM(info);
	f->err = (info & (ENC_INFO_ERR | ENC_INFO_AXI_ERR)) != 0;
	f->idr_pic_id = (uint16_t)id;
	f->dropped = (uint16_t)ENC_INFO_DROPPED(info);
	f->bits = encr(ENC_IDX_BITS);
	f->cycles = encr(ENC_IDX_CYCLES);
	f->max_mb_cycles = encr(ENC_IDX_MBCYC) & 0xFFFFu;
	if (!f->err && f->len && f->len <= NAL_RING_BYTES / 2u) {
		/* the PL wrote behind the caches */
		uint32_t a = NAL_RING_BASE + f->off, n = f->len;
		if (f->off + n > NAL_RING_BYTES) {
			dcache_invalidate_range(NAL_RING_BASE, f->off + n - NAL_RING_BYTES);
			n = NAL_RING_BYTES - f->off;
		}
		dcache_invalidate_range(a, n);
	}
	return 1;
}

static void pl_pop(void *ctx) { (void)ctx; encw(ENC_IDX_POP, 1); }

static const uint8_t *pl_data(void *ctx, uint32_t off)
{
	(void)ctx;
	return (const uint8_t *)(uintptr_t)(NAL_RING_BASE + off);
}

static void pl_release(void *ctx, uint32_t bytes)
{
	(void)ctx;
	rd_count += bytes;
	encw(ENC_RD_PTR, rd_count);
}

static void pl_set_next(void *ctx, unsigned qp, int force_idr)
{
	(void)ctx;
	encw(ENC_NEXT, (qp & 0x3Fu) | (force_idr ? ENC_NEXT_FORCE_IDR : 0u));
}

static int pl_busy(void *ctx) { (void)ctx; return (encr(ENC_STATUS) & ENC_ST_BUSY) != 0; }

static const struct venc_hal hal = { 0, pl_get, pl_pop, pl_data, pl_release, pl_set_next,
                                     pl_busy, NAL_RING_BYTES };

const char *venc_pl_open(uint16_t *w, uint16_t *h)
{
	if (!(REG(DEVCFG_INT_STS) & 4u))
		return "pl-not-configured";
	if ((REG(SLCR_LVL_SHFTR) & 0xFu) != 0xFu)
		return "pl-level-shifters-off";
	if (encr(ENC_MAGIC) != ENC_MAGIC_VAL)
		return "no-encoder-design";
	if ((encr(ENC_VERSION) & 0xFFFFu) != ENC_IF_VERSION)
		return "encoder-version";
	uint32_t sz = encr(ENC_SIZE);
	if (!(sz & 0xFFFFu) || !(sz >> 16))
		return "no-video-input";
	*w = (uint16_t)sz;
	*h = (uint16_t)(sz >> 16);
	return 0;
}

const struct venc_hal *venc_pl_start(unsigned idr_interval, uint32_t wd_limit, int full_range, int every_frame,
                                     unsigned in_range)
{
	encw(ENC_CTRL, 0);
	encw(ENC_RING_BASE, NAL_RING_BASE);
	encw(ENC_RING_SIZE, NAL_RING_BYTES);
	encw(ENC_IN_BASE, ENC_IN_BASE_ADDR);
	encw(ENC_REF_BASE, ENC_REF_BASE_ADDR);
	/* 50/60 fps sources are halved (PLAN.md: 1080p30) unless frames=all; the range must match the SPS's VUI */
	/* in_range overrides the input range the front end takes from the AVI InfoFrame */
	encw(ENC_FE_CFG, (full_range ? ENC_FE_FULL_RANGE : 0u) | (every_frame ? ENC_FE_EVERY_FRAME : 0u) |
	                 ENC_FE_IN_RANGE(in_range));
	encw(ENC_IDR_INTERVAL, idr_interval);
	encw(ENC_WD_LIMIT, wd_limit);
	return &hal;
}

void venc_pl_enable(void)
{
	/* NEXT (first QP, force IDR) has been written by venc_start through the HAL */
	encw(ENC_CTRL, ENC_CTRL_CACHE(3) | ENC_CTRL_RESET);
	uint64_t t = timer_us();
	while ((encr(ENC_STATUS) & ENC_ST_RST_BUSY) && timer_us() - t < 10000u)
		;
	rd_count = 0;
	encw(ENC_CTRL, ENC_CTRL_CACHE(3) | ENC_CTRL_EN);
}

void venc_pl_stop(void)
{
	encw(ENC_CTRL, 0);
}

unsigned venc_pl_status(char *buf, unsigned cap)
{
	/* FE_STATUS: the front end's errors and its verdict on the last frame taken: the frame
	 * flags (frontend-interface.md frm_flags: [1] input YCbCr, [2] input range limited) say
	 * which colour conversion fe_csc used (from the source's AVI InfoFrame) */
	uint32_t fe = encr(ENC_FE_STATUS);
	unsigned fl = (unsigned)(fe >> 24);
	int n = fmt_snprintf(buf, cap, "enc_frames=%u enc_drop_in=%u enc_aborts=%u enc_axi_err=%u "
	                     "enc_fill=%u fe_err=%u fe_in=%s fe_in_range=%s fe_mbs=%ux%u",
	                     (unsigned)encr(ENC_FRAMES), (unsigned)encr(ENC_DROP_IN),
	                     (unsigned)encr(ENC_ABORTS), (unsigned)encr(ENC_AXI_ERR),
	                     (unsigned)encr(ENC_FILL), (unsigned)(fe & 0xFu), (fl & 2u) ? "ycbcr" : "rgb",
	                     (fl & 4u) ? "limited" : "full", (unsigned)((fe >> 8) & 0xFFu),
	                     (unsigned)((fe >> 16) & 0xFFu));
	return n < 0 ? 0 : (unsigned)n < cap ? (unsigned)n : cap - 1;
}
#endif
