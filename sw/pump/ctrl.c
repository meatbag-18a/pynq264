#include "ctrl.h"
#include "fmt.h"
#include "util.h"

static const char *const fmt_names[] = { "ts", "rtx", "test" };
static const char *const src_names[] = { "synth", "pl" };

const char *ctrl_format_name(unsigned f)
{
	return f < 3 ? fmt_names[f] : "?";
}

void ctrl_init(struct ctrl *c, const struct ctrl_ops *ops)
{
	mem_set(c, 0, sizeof *c);
	c->ops = *ops;
	c->timeout_ms = CTRL_TIMEOUT_MS;
	c->cfg.port = STREAM_PORT_DEFAULT;
	c->cfg.format = CFG_FMT_TS;
	c->cfg.source = CFG_SRC_SYNTH;
	c->cfg.ts_rate = TS_RATE_DEFAULT;
	c->cfg.rtx_mbps = RTX_MBPS_DEFAULT;
	c->cfg.delay_ms = DELAY_MS_DEFAULT;
	c->cfg.synth_fs = 48000;
	c->cfg.mode = CFG_MODE_AUDIO;
	c->cfg.rc = CFG_RC_CBR;
	c->cfg.qp_min = QP_MIN_DEFAULT;
	c->cfg.qp_max = QP_MAX_DEFAULT;
	c->cfg.full_range = 1;
	c->cfg.every_frame = 0;
	c->cfg.in_range = CFG_IN_RANGE_AUTO;
	c->cfg.idr = IDR_DEFAULT;
	c->cfg.bitrate = BITRATE_DEFAULT;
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

unsigned ctrl_cfg_str(const struct ctrl_cfg *cfg, char *buf, unsigned cap)
{
	char d[12];
	if (cfg->delay_ms == CFG_DELAY_AUTO)
		mem_copy(d, "auto", 5);
	else
		fmt_snprintf(d, sizeof d, "%u", (unsigned)cfg->delay_ms);
	return clamp(fmt_snprintf(buf, cap, "port=%u format=%s source=%s ts_rate=%u rtx_mbps=%u "
	                          "delay_ms=%s synth_fs=%u mode=%s bitrate=%u rc=%s qp_min=%u "
	                          "qp_max=%u idr=%u range=%s frames=%s in_range=%s", (unsigned)cfg->port,
	                          ctrl_format_name(cfg->format), src_names[cfg->source & 1],
	                          (unsigned)cfg->ts_rate, (unsigned)cfg->rtx_mbps, d,
	                          (unsigned)cfg->synth_fs, cfg->mode == CFG_MODE_A ? "a" : "audio",
	                          (unsigned)cfg->bitrate, cfg->rc == CFG_RC_VBR ? "vbr" : "cbr",
	                          (unsigned)cfg->qp_min, (unsigned)cfg->qp_max, (unsigned)cfg->idr,
	                          cfg->full_range ? "full" : "limited", cfg->every_frame ? "all" : "half",
	                          cfg->in_range == CFG_IN_RANGE_FULL ? "full" :
	                          cfg->in_range == CFG_IN_RANGE_LIM ? "limited" : "auto"), cap);
}

/* word w (length n) equals s */
static int eqn(const char *w, size_t n, const char *s)
{
	return str_len(s) == n && mem_cmp(w, s, n) == 0;
}

static int format_of(const char *w, size_t n)
{
	for (int i = 0; i < 3; i++)
		if (eqn(w, n, fmt_names[i]))
			return i;
	return -1;
}

/* a whole word as a number */
static int word_uint(const char *w, size_t n, uint32_t *v)
{
	return n && parse_uint(w, v) == n;
}

/* bits/s: a number with an optional k or M suffix (240M, 500k, 240000000) */
static int word_rate(const char *w, size_t n, uint32_t *v)
{
	uint32_t mul = 1, x;
	if (n > 1 && (w[n - 1] == 'M' || w[n - 1] == 'm')) {
		mul = 1000000;
		n--;
	} else if (n > 1 && (w[n - 1] == 'k' || w[n - 1] == 'K')) {
		mul = 1000;
		n--;
	}
	if (!n || parse_uint(w, &x) != n || (mul > 1 && x > 0xFFFFFFFFu / mul))
		return 0;
	*v = x * mul;
	return 1;
}

/* One key=value into cfg; NULL if fine, else the error reply */
static const char *set_one(struct ctrl_cfg *cfg, const char *w, size_t n)
{
	size_t k = 0;
	while (k < n && w[k] != '=')
		k++;
	if (k == n || k == 0)
		return "err bad-request";
	const char *v = w + k + 1;
	size_t vn = n - k - 1;
	uint32_t x;
	if (eqn(w, k, "port")) {
		if (!word_uint(v, vn, &x) || x == 0 || x > 65535)
			return "err bad-value port";
		cfg->port = (uint16_t)x;
	} else if (eqn(w, k, "format")) {
		int f = format_of(v, vn);
		if (f < 0)
			return "err bad-value format";
		cfg->format = (uint8_t)f;
	} else if (eqn(w, k, "source")) {
		if (eqn(v, vn, "synth"))
			cfg->source = CFG_SRC_SYNTH;
		else if (eqn(v, vn, "pl"))
			cfg->source = CFG_SRC_PL;
		else
			return "err bad-value source";
	} else if (eqn(w, k, "ts_rate")) {
		if (!word_uint(v, vn, &x) || x < TS_RATE_MIN || x > TS_RATE_MAX)
			return "err bad-value ts_rate";
		cfg->ts_rate = x;
	} else if (eqn(w, k, "rtx_mbps")) {
		if (!word_uint(v, vn, &x) || x == 0 || x > 1000)
			return "err bad-value rtx_mbps";
		cfg->rtx_mbps = x;
	} else if (eqn(w, k, "delay_ms")) {
		if (eqn(v, vn, "auto"))
			x = CFG_DELAY_AUTO;
		else if (!word_uint(v, vn, &x) || x < 10 || x > 2000)
			return "err bad-value delay_ms";
		cfg->delay_ms = x;
	} else if (eqn(w, k, "mode")) {
		if (eqn(v, vn, "audio"))
			cfg->mode = CFG_MODE_AUDIO;
		else if (eqn(v, vn, "a"))
			cfg->mode = CFG_MODE_A;
		else if (eqn(v, vn, "b"))
			return "err bad-value mode (mode b is parked)";
		else
			return "err bad-value mode";
	} else if (eqn(w, k, "bitrate")) {
		if (!word_rate(v, vn, &x) || x < BITRATE_MIN || x > BITRATE_MAX)
			return "err bad-value bitrate";
		cfg->bitrate = x;
	} else if (eqn(w, k, "rc")) {
		if (eqn(v, vn, "cbr"))
			cfg->rc = CFG_RC_CBR;
		else if (eqn(v, vn, "vbr"))
			cfg->rc = CFG_RC_VBR;
		else
			return "err bad-value rc";
	} else if (eqn(w, k, "qp_min")) {
		if (!word_uint(v, vn, &x) || x > 51)
			return "err bad-value qp_min";
		cfg->qp_min = (uint8_t)x;
	} else if (eqn(w, k, "qp_max")) {
		if (!word_uint(v, vn, &x) || x > 51)
			return "err bad-value qp_max";
		cfg->qp_max = (uint8_t)x;
	} else if (eqn(w, k, "idr")) {
		if (!word_uint(v, vn, &x) || x == 0 || x > IDR_MAX)
			return "err bad-value idr";
		cfg->idr = (uint16_t)x;
	} else if (eqn(w, k, "range")) {
		if (eqn(v, vn, "full"))
			cfg->full_range = 1;
		else if (eqn(v, vn, "limited"))
			cfg->full_range = 0;
		else
			return "err bad-value range";
	} else if (eqn(w, k, "frames")) {
		if (eqn(v, vn, "half"))
			cfg->every_frame = 0;
		else if (eqn(v, vn, "all"))
			cfg->every_frame = 1;
		else
			return "err bad-value frames";
	} else if (eqn(w, k, "in_range")) {
		if (eqn(v, vn, "auto"))
			cfg->in_range = CFG_IN_RANGE_AUTO;
		else if (eqn(v, vn, "full"))
			cfg->in_range = CFG_IN_RANGE_FULL;
		else if (eqn(v, vn, "limited"))
			cfg->in_range = CFG_IN_RANGE_LIM;
		else
			return "err bad-value in_range";
	} else if (eqn(w, k, "synth_fs")) {
		if (!word_uint(v, vn, &x) || (x != 32000 && x != 44100 && x != 48000))
			return "err bad-value synth_fs";
		cfg->synth_fs = x;
	} else {
		return "err bad-key";
	}
	return 0;
}

static unsigned do_set(struct ctrl *c, const char *a, char *r, unsigned cap)
{
	struct ctrl_cfg t = c->cfg;               /* all or nothing */
	if (!*a) {
		c->n_err++;
		return reply_str(r, cap, "err bad-request");
	}
	while (*a) {
		size_t n = word_len(a);
		const char *e = set_one(&t, a, n);
		if (e) {
			c->n_err++;
			return reply_str(r, cap, e);
		}
		a = skip_ws(a + n);
	}
	if (t.qp_min > t.qp_max) {
		c->n_err++;
		return reply_str(r, cap, "err bad-value qp_min>qp_max");
	}
	c->cfg = t;
	unsigned n = reply_str(r, cap, "ok set ");
	return n + ctrl_cfg_str(&c->cfg, r + n, cap - n);
}

static unsigned do_nack(struct ctrl *c, const struct net_udp_meta *m, const char *a, char *r,
                        unsigned cap)
{
	uint32_t v[2 * CTRL_NACK_RANGES];
	unsigned nv = 0;
	while (*a) {
		size_t n = word_len(a);
		if (nv == 2 * CTRL_NACK_RANGES || !word_uint(a, n, &v[nv])) {
			c->n_err++;
			return reply_str(r, cap, "err bad-request");
		}
		nv++;
		a = skip_ws(a + n);
	}
	if (nv == 1)
		v[nv++] = 1;
	if (nv == 0 || nv % 2) {
		c->n_err++;
		return reply_str(r, cap, "err bad-request");
	}
	if (!c->streaming)
		return reply_str(r, cap, "err idle");
	if (m->src_ip != c->peer_ip)
		return reply_str(r, cap, "err not-owner");
	if (c->stream_format != CFG_FMT_RTX)
		return reply_str(r, cap, "err not-rtx");
	uint32_t queued = 0, expired = 0;
	for (unsigned i = 0; i < nv; i += 2) {
		if (v[i + 1] == 0)
			continue;
		int32_t q = c->ops.nack(c->ops.ctx, v[i], v[i + 1], &expired);
		if (q < 0)
			return reply_str(r, cap, "err not-rtx");
		queued += (uint32_t)q;
	}
	c->n_nack++;
	return clamp(fmt_snprintf(r, cap, "ok nack queued=%u expired=%u", (unsigned)queued,
	                          (unsigned)expired), cap);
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

	if (word_is(s, "nack"))                 /* first: the frequent one in rtx mode */
		return do_nack(c, m, arg, r, cap);
	if (word_is(s, "status")) {
		unsigned n = reply_str(r, cap, "ok status ");
		n += c->ops.status(c->ops.ctx, r + n, cap - n);
		if (n + 2 < cap) {
			r[n++] = ' ';
			n += ctrl_cfg_str(&c->cfg, r + n, cap - n);   /* the settings, last */
		}
		return n;
	}
	if (word_is(s, "set"))
		return do_set(c, arg, r, cap);
	if (word_is(s, "start")) {
		struct ctrl_cfg cfg = c->cfg;
		int have_port = 0, have_fmt = 0;
		while (*arg) {
			size_t n = word_len(arg);
			uint32_t port;
			int f;
			if (!have_port && !have_fmt && word_uint(arg, n, &port)) {
				if (port == 0 || port > 65535) {
					c->n_err++;
					return reply_str(r, cap, "err bad-port");
				}
				cfg.port = (uint16_t)port;
				have_port = 1;
			} else if (!have_fmt && (f = format_of(arg, n)) >= 0) {
				cfg.format = (uint8_t)f;
				have_fmt = 1;
			} else {
				c->n_err++;
				return reply_str(r, cap, (arg[0] >= '0' && arg[0] <= '9') ? "err bad-port"
				                                                           : "err bad-format");
			}
			arg = skip_ws(arg + n);
		}
		const char *why = c->ops.start(c->ops.ctx, m->src_ip, m->src_mac, &cfg);
		if (why) {
			c->n_err++;
			return clamp(fmt_snprintf(r, cap, "err %s", why), cap);
		}
		c->streaming = 1;
		c->stream_format = cfg.format;
		c->peer_ip = m->src_ip;
		c->peer_port = cfg.port;
		c->last_ms = now_ms;
		return clamp(fmt_snprintf(r, cap, "ok start %s:%u %s", fmt_ip(ipb, m->src_ip),
		                          (unsigned)cfg.port, ctrl_format_name(cfg.format)), cap);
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
		return reply_str(r, cap, "ok help status | set key=value ... | start [port] [ts|rtx|test]"
		                 " | stop | keepalive | nack first [count] ...");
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
