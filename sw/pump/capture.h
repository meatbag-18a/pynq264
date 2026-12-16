/* Audio capture source for the TS mux: every hardware access of the capture path goes
 * through here. Two backends:
 *   CAP_SRC_PL     the PL's capture engine (docs/capture-interface.md, capture_regs.h, F1):
 *                  audio ring in DDR at AUD_RING_BASE written over S_AXI_HP0, index FIFO
 *                  and pointers in GP0 registers;
 *   CAP_SRC_SYNTH  synth.c: the same ring format and index fields generated in software
 *                  (deterministic PCM), so everything after the ring runs without the
 *                  capture bitstream.
 * Both deliver struct aud_block (mux.h) after cache invalidation of the block's words, and
 * the consumer releases each block (the read pointer) once packed.
 * On the host (make pump-test, PUMP_HOST) only the synthetic backend exists, on a malloc'd
 * ring and a caller-supplied clock. */
#ifndef PUMP_CAPTURE_H
#define PUMP_CAPTURE_H
#include <stdint.h>
#include "mux.h"
#include "synth.h"

enum cap_src { CAP_SRC_SYNTH = 0, CAP_SRC_PL = 1 };

struct cap_stats {
	uint32_t blocks, hdr_mismatch, bad_index;
	uint32_t pl_dropped_blocks;        /* PL: blocks the PL dropped (ring/index full) */
	uint32_t axi_err_blocks;           /* PL: blocks with an HP0 write error */
};

/* Select and probe the backend. NULL = ready, else a short reason ("no-capture-design",
 * "pl-not-configured", ...). synth_fs: sample rate of the synthetic source. The PL backend
 * reads GP0 only after checking that the PL is configured and the level shifters are on:
 * an access to a PL design without the capture registers would hang the CPU. */
const char *capture_open(enum cap_src src, uint32_t synth_fs);
void capture_start(void);              /* reset the ring and pointers, start producing */
void capture_stop(void);
enum cap_src capture_source(void);
/* The 90 kHz capture clock (33-bit): for the synthetic source the ARM global timer; for
 * the PL the timer locked to the PL's PTS clock by its current-PTS register and the blocks'
 * PTS (capture.c), valid once either has been read (capture_clock_valid; at once with a
 * PTS register, else at the first block). */
uint64_t capture_now90(void);
int capture_clock_valid(void);
/* Main loop: the synthetic source produces its blocks here */
void capture_poll(void);
/* The mux source (struct mux_src callbacks) */
int capture_get(void *ctx, struct aud_block *b);
void capture_release(void *ctx);
extern struct cap_stats cap_stats;
/* "key=value ..." for status */
unsigned capture_status(char *buf, unsigned cap);

#ifdef PUMP_HOST
/* host: ring memory and clock come from the test program */
void capture_host_init(uint8_t *ring, uint32_t size, uint64_t (*now90)(void));
extern struct synth cap_synth;
#endif

#endif
