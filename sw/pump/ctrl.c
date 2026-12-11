#include "ctrl.h"
#include "fmt.h"
#include "util.h"

void ctrl_init(struct ctrl *c, const struct ctrl_ops *ops)
{
	mem_set(c, 0, sizeof *c);
	c->ops = *ops;
	c->timeout_ms = CTRL_TIMEOUT_MS;
}

/* fmt_snprintf returns the untruncated length */
static unsigned clamp(int n, unsigned cap)
{
	return n < 0 ? 0 : (unsigned)n < cap ? (unsigned)n : cap - 1;
}

static unsigned reply_str(char *r, unsigned cap, const char *s)
{
	unsigned n = (unsigned)str_len(s);
	if (n > cap)
		n = cap;
	mem_copy(r, s, n);
	return n;
}

unsigned ctrl_request(struct ctrl *c, const struct net_udp_meta *m, const uint8_t *data,
                      unsigned len, uint32_t now_ms, char *r, unsigned cap)
{
	char cmd[CTRL_MAX_CMD + 1];
	char ipb[16];
	c->n_req++;
	if (cap < 64)
		return 0;
	/* one line of printable ASCII; trailing CR/LF/space ignored */
	while (len && (data[len - 1] == '\n' || data[len - 1] == '\r' || data[len - 1] == ' ' ||
	               data[len - 1] == 0))
		len--;
	if (len == 0 || len > CTRL_MAX_CMD) {
		c->n_err++;
		return reply_str(r, cap, "err bad-request");
	}
	for (unsigned i = 0; i < len; i++) {
		if (data[i] < 0x20 || data[i] > 0x7E) {
			c->n_err++;
			return reply_str(r, cap, "err bad-request");
		}
		cmd[i] = (char)data[i];
	}
	cmd[len] = 0;

	if (c->streaming && m->src_ip == c->peer_ip)
		c->last_ms = now_ms;                /* anything from the peer counts as a keepalive */

	const char *s = skip_ws(cmd);
	const char *arg = skip_ws(s + word_len(s));

	if (word_is(s, "status")) {
		unsigned n = reply_str(r, cap, "ok status ");
		return n + c->ops.status(c->ops.ctx, r + n, cap - n);
	}
	if (word_is(s, "start")) {
		uint32_t port = STREAM_PORT_DEFAULT;
		if (*arg) {
			size_t k = parse_uint(arg, &port);
			if (k == 0 || *skip_ws(arg + k) || port == 0 || port > 65535) {
				c->n_err++;
				return reply_str(r, cap, "err bad-port");
			}
		}
		const char *why = c->ops.start(c->ops.ctx, m->src_ip, (uint16_t)port, m->src_mac);
		if (why) {
			c->n_err++;
			return clamp(fmt_snprintf(r, cap, "err %s", why), cap);
		}
		c->streaming = 1;
		c->peer_ip = m->src_ip;
		c->peer_port = (uint16_t)port;
		c->last_ms = now_ms;
		return clamp(fmt_snprintf(r, cap, "ok start %s:%u", fmt_ip(ipb, m->src_ip),
		                          (unsigned)port), cap);
	}
	if (word_is(s, "stop")) {
		if (!c->streaming)
			return reply_str(r, cap, "ok stop idle");
		c->ops.stop(c->ops.ctx, "stop command");
		c->streaming = 0;
		return reply_str(r, cap, "ok stop");
	}
	if (word_is(s, "keepalive")) {
		if (!c->streaming)
			return reply_str(r, cap, "err idle");
		if (m->src_ip != c->peer_ip)
			return reply_str(r, cap, "err not-owner");
		return reply_str(r, cap, "ok keepalive");
	}
	if (word_is(s, "help"))
		return reply_str(r, cap, "ok help status | start [port] | stop | keepalive");
	c->n_err++;
	return reply_str(r, cap, "err unknown-command");
}

int ctrl_poll(struct ctrl *c, uint32_t now_ms)
{
	if (c->streaming && now_ms - c->last_ms > c->timeout_ms) {
		c->ops.stop(c->ops.ctx, "keepalive timeout");
		c->streaming = 0;
		c->n_timeouts++;
		return 1;
	}
	return 0;
}

void ctrl_stream_ended(struct ctrl *c)
{
	c->streaming = 0;
}
