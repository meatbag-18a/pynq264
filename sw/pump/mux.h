/* MPEG-TS multiplexer for the stream (docs/protocol.md "MPEG-TS"): one program, PAT + PMT
 * every 100 ms, SMPTE 302M audio on PID_AUDIO (one PES per audio block, PTS = the block's PL
 * PTS), PCR on the audio PID, and null packets that pad the output to a constant TS rate.
 *
 * Video (mode A, Phase 7, mux_set_video): H.264 on PID_VIDEO, one PES per access unit
 * (PES_packet_length 0, PTS only = the frame's PL PTS, data_alignment_indicator), the AU
 * being an access unit delimiter, SPS + PPS before every IDR, then the core's slice NAL
 * (struct vid_au, up to two spans of the NAL ring). The first packet of an IDR access unit
 * has random_access_indicator = 1 in its adaptation field. A few PES header stuffing bytes
 * put the slice bytes at the same word alignment in the packets as in the ring (fast copy).
 * Packet priority: PAT/PMT, audio, a due PCR-only packet, video, null. The PCR stays on the
 * audio PID (decision, docs/protocol.md): one rule for both modes, its spacing independent of
 * the video's packet bursts, and the PCR-only fallback already covers a missing source.
 * drop_nulls (capped VBR): null packets are left out of the datagrams (the packet clock still
 * advances, so the PCRs stay exact), except where a datagram would otherwise span more than
 * MUX_VBR_SPAN_90 of packet time.
 *
 * Timing: packet k of a stream has the time t0 + k * 1504 / rate (90 kHz units, exact
 * rational accumulation), where t0 is the 90 kHz capture clock (the PL's PTS counter) when
 * the stream started. The caller sends a datagram once its first packet's time has passed,
 * so the stream leaves at exactly `rate` on average. PCR = packet time - delay (base only,
 * extension 0): the delay is the receiver's buffering headroom; audio blocks reach pump
 * ~4 ms after their PTS, so PTS - PCR at sending is about delay - 4 ms. A PCR goes into an
 * audio packet when >= 20 ms have passed since the last one, or into an adaptation-only
 * packet when >= 30 ms have passed and no audio packet is due (so the interval stays well
 * under the 40 ms limit, also without audio).
 *
 * Silence (mux_set_silence, mode A): an HDMI source sends no audio while it has nothing to
 * play, and the PL then delivers no blocks. So that the stream always has a continuous audio
 * track (players and recorders need one), the mux then makes SMPTE 302M PES of digital
 * silence itself: all-zero samples, V = U = 0, C = a consumer channel status block for the
 * rate, F on each silence PES's first sample; blocks of MUX_SIL_BLK samples at the current
 * PMT rate (the last real rate, else the first PMT's), PTS = sample-exact continuation of
 * the last audio PES (real or silence) on the capture clock. A silence block [p, p + d) is
 * made once the packet clock has passed p + d + grace without a real block (grace =
 * MUX_SIL_GRACE_90, at most half the PCR delay): a real block is seen ~4 ms after its last
 * sample, so it is never overtaken by silence for the same time. Real audio after silence:
 * the gap from the end of the silence to the real block's PTS is filled with silence first
 * (rounded to whole samples, so the PTS continue within a sample), then the real block goes
 * out unchanged. Real blocks always win: silence is made only when the source has none.
 * Pure: the audio comes from a source callback; host-tested. */
#ifndef PUMP_MUX_H
#define PUMP_MUX_H
#include <stdint.h>
#include "s302m.h"
#include "ts.h"

#define MUX_MAX_SAMPLES 256u    /* per PES; the PL's blocks have <= 192 */
#define PES_MAX         (PES_HDR_LEN + S302M_HDR + MUX_MAX_SAMPLES * S302M_PAIR)
#define MUX_PSI_90      9000u   /* PAT/PMT every 100 ms */
#define MUX_PCR_90      1800u   /* PCR in an audio packet after 20 ms */
#define MUX_PCR_MAX_90  2700u   /* adaptation-only PCR packet after 30 ms */
#define TS_PKT_BITS     (TS_PKT * 8u)
#define MUX_VBR_SPAN_90 900u    /* VBR: a datagram spans at most 10 ms of packet time */
#define MUX_SIL_BLK     192u    /* samples per silence block (as the PL's blocks) */
#define MUX_SIL_GRACE_90 9000u  /* silence after 100 ms without real audio */
#define MUX_VPRE_MAX    (PES_HDR_LEN + 3u + 6u + 64u)   /* PES hdr + stuffing + AUD + SPS/PPS */

/* One audio block as the capture path delivers it: index fields and the sample words
 * (headers excluded), in up to two spans (the ring wraps). */
struct aud_block {
	uint64_t pts;
	uint8_t fs_code, seq, disc;
	uint16_t dropped;
	const uint64_t *w[2];
	uint32_t n[2];
};

struct mux_src {
	void *ctx;
	/* 1: the next block is in *b and stays valid until release(); 0: none ready */
	int (*get)(void *ctx, struct aud_block *b);
	void (*release)(void *ctx);
};

/* One H.264 access unit for the mux: the slice NAL in up to two spans (the ring wraps) and,
 * for an IDR, the SPS + PPS to put in front of it. */
struct vid_au {
	uint64_t pts;
	uint8_t idr;
	const uint8_t *hdr;
	uint32_t hdr_len;
	const uint8_t *p[2];
	uint32_t n[2];
};

struct mux_vsrc {
	void *ctx;
	/* 1: the next AU is in *a and stays valid until release(); 0: none ready */
	int (*get)(void *ctx, struct vid_au *a);
	void (*release)(void *ctx);
};

struct mux_counters {
	uint32_t blocks, samples, skipped_fs, truncated, disc, seq_gaps, dropped_samples;
	uint32_t late;                 /* blocks whose PTS was already behind the PCR */
	int32_t min_lead90;            /* smallest PTS - PCR seen (90 kHz) */
	uint32_t rate_changes;
	uint32_t sil_blocks, sil_samples;   /* silence PES made (mux_set_silence) */
	uint32_t sil_runs;             /* silence runs started */
	uint32_t sil_jumps;            /* real audio after silence that does not continue it:
	                                * starts > 2 ticks before the silence's end (overlap),
	                                * or > 1 s after it (not filled); should be 0 */
	uint64_t pkts, null_pkts, aud_pkts, psi_pkts, pcr_pkts, pcrs;
	/* video */
	uint32_t v_aus, v_idrs;
	uint32_t v_late;               /* AUs whose last packet left after PTS - delay (PCR) */
	int32_t v_min_lead90;          /* smallest PTS - PCR at an AU's last packet */
	int32_t v_max_lead90;          /* largest PTS - PCR at an AU's first packet */
	uint64_t v_pkts, v_bytes;      /* TS packets, slice NAL bytes */
	uint64_t null_dropped;         /* VBR: null packets left out */
};

struct mux {
	struct mux_src src;
	uint32_t rate;                 /* TS bits/s */
	uint32_t delay90;
	uint64_t t0;                   /* 90 kHz time of packet 0 (33-bit) */
	uint64_t t;                    /* time of the next packet relative to t0 */
	uint32_t q, r, acc;            /* per-packet step = q + r / rate */
	uint8_t cc_pat, cc_pmt, cc_aud;
	uint8_t pmt_ver;
	uint32_t aud_hz;               /* rate in the PMT (PMAI descriptor) */
	int psi;                       /* 0 none due, 1 PAT next, 2 PMT next */
	uint64_t next_psi;
	int pcr_valid;
	uint64_t last_pcr_t;
	int have_seq;
	uint8_t last_seq;
	uint32_t pes_len, pes_off;
	uint8_t pes[PES_MAX];
	/* video */
	int video, drop_nulls;
	struct mux_vsrc vsrc;
	uint8_t cc_vid;
	int v_active, v_first, v_idr;
	uint64_t v_pts;
	uint8_t vpre[MUX_VPRE_MAX];
	uint32_t vpre_len, vpre_off;
	const uint8_t *vp[2];
	uint32_t vn[2], vseg, voff;
	/* silence */
	int sil;                       /* enabled */
	int sil_run;                   /* the last audio PES was silence */
	uint32_t sil_grace90;
	uint64_t a_end;                /* PTS where the last audio PES ended (start: t0) */
	uint64_t sil_t0, sil_n;        /* the silence run: first PTS, samples made */
	uint32_t sil_hz;
	int pend;                      /* a real block taken from the source, behind gap fill */
	struct aud_block pend_b;
	uint64_t sil_w[MUX_SIL_BLK];   /* the silence sample words (C bits for sil_hz) */
	struct mux_counters c;
};

/* rate: TS bits/s (> 0); delay_ms: PCR behind the capture clock; t0: capture clock now */
void mux_init(struct mux *m, const struct mux_src *src, uint32_t rate, uint32_t delay_ms,
              uint64_t t0);
/* Mode A: add the H.264 stream (before the first datagram). drop_nulls: capped VBR. */
void mux_set_video(struct mux *m, const struct mux_vsrc *vsrc, int drop_nulls);
/* Make silence when the source has no audio (before the first datagram) */
void mux_set_silence(struct mux *m, int on);
/* 90 kHz capture-clock time of the next packet (33-bit) */
uint64_t mux_next_time(const struct mux *m);
/* Fill one datagram payload: TS_PER_DGRAM packets */
void mux_datagram(struct mux *m, uint8_t *out);
/* PES for one block (header + AES3 header + packed samples); returns its length */
unsigned mux_pes(uint8_t *pes, const struct aud_block *b, unsigned *samples);
/* (a - b) on the 33-bit clock, as a signed number */
static inline int64_t pts_diff(uint64_t a, uint64_t b)
{
	return (int64_t)(((a - b) & PTS_MASK) << 31) >> 31;
}

#endif
