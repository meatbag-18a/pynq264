/* The encoder HAL on the PL (venc_pl.c, target only). DRAFT interface:
 * docs/encoder-interface.md. */
#ifndef PUMP_VENC_PL_H
#define PUMP_VENC_PL_H
#include <stdint.h>
#include "fmt.h"
#include "venc.h"

/* Probe the PL: NULL if the encoder block is there and has an input (its size in *w, *h),
 * else a short reason ("no-encoder-design", ...). Reads GP0 only after checking that the PL
 * is configured and the level shifters are on. */
const char *venc_pl_open(uint16_t *w, uint16_t *h);
/* Program the ring, IDR interval, watchdog and front end (output range, frame rate, input
 * range override in_range = ENC_FE_IN_*) with the engine disabled; returns the HAL */
const struct venc_hal *venc_pl_start(unsigned idr_interval, uint32_t wd_limit, int full_range, int every_frame,
                                     unsigned in_range);
/* Reset and enable (after venc_start has written the first QP) */
void venc_pl_enable(void);
void venc_pl_stop(void);
unsigned venc_pl_status(char *buf, unsigned cap);

#endif
