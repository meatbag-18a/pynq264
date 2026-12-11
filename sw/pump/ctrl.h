/* Control protocol on UDP 5000 (docs/protocol.md): one ASCII command per datagram, one reply
 * datagram back to the sender's address and port. Pure: the actions are callbacks, so the host
 * test drives it directly.
 *
 *   status          -> "ok status key=value ..."
 *   start [port]    -> stream to the sender's IP at `port` (default 5004): "ok start a.b.c.d:port"
 *   stop            -> "ok stop"
 *   keepalive       -> "ok keepalive" (from the streaming peer), else "err idle"/"err not-owner"
 *   help            -> "ok help ..."
 * The stream stops when nothing has come from the peer's IP for CTRL_TIMEOUT_MS. */
#ifndef PUMP_CTRL_H
#define PUMP_CTRL_H
#include <stdint.h>
#include "inet.h"

#define CTRL_PORT           5000
#define STREAM_PORT_DEFAULT 5004
#define CTRL_TIMEOUT_MS     5000u   /* clients send a keepalive every 1 s */
#define CTRL_MAX_CMD        256

struct ctrl_ops {
	void *ctx;
	/* NULL if streaming started, else a short reason ("link-down", ...) */
	const char *(*start)(void *ctx, uint32_t ip, uint16_t port, const uint8_t mac[6]);
	void (*stop)(void *ctx, const char *why);
	/* "key=value ..." into buf; returns the length */
	unsigned (*status)(void *ctx, char *buf, unsigned cap);
};

struct ctrl {
	struct ctrl_ops ops;
	int streaming;
	uint32_t peer_ip;
	uint16_t peer_port;         /* stream destination port */
	uint32_t last_ms;           /* last datagram from peer_ip */
	uint32_t timeout_ms;
	uint32_t n_req, n_err, n_timeouts;
};

void ctrl_init(struct ctrl *c, const struct ctrl_ops *ops);
/* One request; writes the reply (not NUL-terminated) and returns its length (0 = none). */
unsigned ctrl_request(struct ctrl *c, const struct net_udp_meta *m, const uint8_t *data,
                      unsigned len, uint32_t now_ms, char *reply, unsigned cap);
/* Call periodically: stops the stream on a keepalive timeout. Returns 1 if it did. */
int ctrl_poll(struct ctrl *c, uint32_t now_ms);
/* The stream ended some other way (UART `stop`, link loss): forget the peer. */
void ctrl_stream_ended(struct ctrl *c);

#endif
