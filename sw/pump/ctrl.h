/* Control protocol on UDP 5000 (docs/protocol.md): one ASCII command per datagram, one reply
 * datagram back to the sender's address and port. Pure: the actions are callbacks, so the host
 * test drives it directly.
 *
 *   status                    -> "ok status key=value ..."
 *   set key=value ...         -> "ok set key=value ..." (settings for the next start)
 *   start [port] [format]     -> stream to the sender's IP: "ok start a.b.c.d:port format"
 *   stop                      -> "ok stop"
 *   keepalive                 -> "ok keepalive" (from the streaming peer), else "err idle"/"err not-owner"
 *   nack first [count] ...    -> rtx mode: re-send datagrams, "ok nack queued=N expired=M"
 *   help                      -> "ok help ..."
 * The stream stops when nothing has come from the peer's IP for CTRL_TIMEOUT_MS. */
#ifndef PUMP_CTRL_H
#define PUMP_CTRL_H
#include <stdint.h>
#include "inet.h"

#define CTRL_PORT           5000
#define STREAM_PORT_DEFAULT 5004
#define CTRL_TIMEOUT_MS     5000u   /* clients send a keepalive every 1 s */
#define CTRL_MAX_CMD        256
#define CTRL_NACK_RANGES    16      /* ranges per nack request */

/* stream format (= enum stream_fmt in tss.h) */
#define CFG_FMT_TS          0
#define CFG_FMT_RTX         1
#define CFG_FMT_TEST        2
#define CFG_SRC_SYNTH       0
#define CFG_SRC_PL          1
#define CFG_MODE_AUDIO      0       /* audio-only TS (Phase 5) */
#define CFG_MODE_A          1       /* H.264 + audio (Phase 7) */
#define CFG_RC_CBR          0       /* = RC_CBR (rc.h) */
#define CFG_RC_VBR          1
#define CFG_IN_RANGE_AUTO   0       /* = FE_CFG[3:2]: from the AVI InfoFrame (CEA-861 defaults) */
#define CFG_IN_RANGE_FULL   1
#define CFG_IN_RANGE_LIM    2
#define CFG_DELAY_AUTO      0u      /* delay_ms=auto: 100 ms audio only, 500 ms mode A */

#define TS_RATE_MIN         3500000u    /* audio needs ~3.04 Mb/s of TS at 48 kHz */
#define TS_RATE_MAX         900000000u
#define TS_RATE_DEFAULT     4000000u
#define RTX_MBPS_DEFAULT    300u
#define DELAY_MS_DEFAULT    CFG_DELAY_AUTO
#define BITRATE_MIN         1000000u
#define BITRATE_MAX         240000000u  /* H.264 Level 5.1 MaxBR (Baseline, VCL) */
#define BITRATE_DEFAULT     240000000u
#define QP_MIN_DEFAULT      10u
#define QP_MAX_DEFAULT      51u
#define IDR_DEFAULT         10u
#define IDR_MAX             600u

struct ctrl_cfg {
	uint16_t port;              /* default stream port */
	uint8_t format;             /* default format */
	uint8_t source;             /* audio: synthetic or PL capture */
	uint32_t ts_rate;           /* TS bits/s (constant, null-padded) */
	uint32_t rtx_mbps;          /* retransmission rate limit */
	uint32_t delay_ms;          /* PCR behind the capture clock; 0 = auto */
	uint32_t synth_fs;          /* synthetic source sample rate */
	/* mode A (Phase 7) */
	uint8_t mode;               /* CFG_MODE_AUDIO / CFG_MODE_A */
	uint8_t rc;                 /* CFG_RC_CBR / CFG_RC_VBR */
	uint8_t qp_min, qp_max;
	uint8_t full_range;         /* 1 full (default), 0 limited */
	uint8_t every_frame;        /* frames=all: encode every frame of 50/60 fps sources (0: every second) */
	uint8_t in_range;           /* input range override: CFG_IN_RANGE_* (FE_CFG[3:2]) */
	uint16_t idr;               /* IDR interval in frames, 1 = all intra */
	uint32_t bitrate;           /* video b/s (CBR target, VBR cap) */
};

struct ctrl_ops {
	void *ctx;
	/* NULL if streaming started, else a short reason ("link-down", ...). cfg->port and
	 * cfg->format are this start's. */
	const char *(*start)(void *ctx, uint32_t ip, const uint8_t mac[6],
	                     const struct ctrl_cfg *cfg);
	void (*stop)(void *ctx, const char *why);
	/* "key=value ..." into buf; returns the length */
	unsigned (*status)(void *ctx, char *buf, unsigned cap);
	/* rtx: queue re-sends of [first, first + count); returns the number queued, adds
	 * datagrams outside the window to *expired; -1 if the stream is not in rtx mode. */
	int32_t (*nack)(void *ctx, uint32_t first, uint32_t count, uint32_t *expired);
};

struct ctrl {
	struct ctrl_ops ops;
	struct ctrl_cfg cfg;
	int streaming;
	uint8_t stream_format;
	uint32_t peer_ip;
	uint16_t peer_port;         /* stream destination port */
	uint32_t last_ms;           /* last datagram from peer_ip */
	uint32_t timeout_ms;
	uint32_t n_req, n_err, n_timeouts, n_nack;
};

void ctrl_init(struct ctrl *c, const struct ctrl_ops *ops);
/* One request; writes the reply (not NUL-terminated) and returns its length (0 = none). */
unsigned ctrl_request(struct ctrl *c, const struct net_udp_meta *m, const uint8_t *data,
                      unsigned len, uint32_t now_ms, char *reply, unsigned cap);
/* Call periodically: stops the stream on a keepalive timeout. Returns 1 if it did. */
int ctrl_poll(struct ctrl *c, uint32_t now_ms);
/* The stream ended some other way (UART `stop`, link loss): forget the peer. */
void ctrl_stream_ended(struct ctrl *c);
const char *ctrl_format_name(unsigned f);
/* The settings as "key=value ..." (status); returns the length */
unsigned ctrl_cfg_str(const struct ctrl_cfg *cfg, char *buf, unsigned cap);

#endif
