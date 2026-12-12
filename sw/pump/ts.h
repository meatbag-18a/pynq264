/* MPEG-2 transport stream building blocks (ISO/IEC 13818-1): CRC-32, PAT, PMT, PES header,
 * TS packets with adaptation field (PCR, stuffing), null packets. Pure: no hardware access,
 * also built for the host test (make pump-test), which compares the bytes against an
 * independent Python model (test/ts_model.py). The stream layout (PIDs, descriptors) is in
 * docs/protocol.md "MPEG-TS". */
#ifndef PUMP_TS_H
#define PUMP_TS_H
#include <stdint.h>

#define TS_PKT          188u
#define TS_PER_DGRAM    7u                       /* TS packets per UDP datagram */
#define TS_DGRAM        (TS_PKT * TS_PER_DGRAM)  /* 1316 */

#define PID_PAT         0x0000u
#define PID_PMT         0x1000u
#define PID_VIDEO       0x0100u   /* H.264 (mode A) */
#define PID_AUDIO       0x0101u   /* SMPTE 302M; also the PCR PID (both modes) */
#define PID_NULL        0x1FFFu
#define TS_PROGRAM      1u
#define TS_TSID         1u

#define STREAM_TYPE_PRIVATE_PES 0x06u   /* + registration descriptor 'BSSD' = SMPTE 302M */
#define PES_SID_PRIVATE1        0xBDu   /* private_stream_1 (SMPTE 302M) */
#define STREAM_TYPE_H264        0x1Bu
#define PES_SID_VIDEO           0xE0u

/* User-private PMT descriptor carrying the audio sample rate (docs/protocol.md): tag, then
 * 'PMAI', then the rate in Hz (u32 big-endian). SMPTE 302M is defined at 48 kHz only; this
 * tells a receiver (mirrorctl) the true rate of a 32 or 44.1 kHz source. */
#define PMAI_TAG        0xE5u
#define PMAI_ID         0x504D4149u      /* 'PMAI' */

#define PTS_MASK        0x1FFFFFFFFull   /* 33 bits */

/* MPEG-2 CRC-32 (poly 0x04C11DB7, init 0xFFFFFFFF, MSB first, no final xor) */
uint32_t ts_crc32(const uint8_t *p, unsigned len);

/* 4-byte TS header */
void ts_header(uint8_t *p, unsigned pid, int pusi, unsigned afc, unsigned cc);

/* Whole 188-byte packets. PSI tables are one section each, pointer_field 0, rest 0xFF.
 * pmt: with video, first the H.264 stream (stream_type 0x1B, PID_VIDEO, no descriptors);
 * then the SMPTE 302M audio (stream_type 0x06, 'BSSD' registration descriptor, PMAI
 * descriptor with audio_hz); PCR_PID = PID_AUDIO. */
void ts_pat(uint8_t *p, unsigned cc);
void ts_pmt(uint8_t *p, unsigned cc, unsigned version, uint32_t audio_hz, int video);
void ts_null(uint8_t *p);
/* Adaptation-field-only packet carrying a PCR (base 90 kHz, extension 0). CC unchanged by
 * the standard (no payload), so the caller passes the PID's current cc. */
void ts_pcr_only(uint8_t *p, unsigned pid, unsigned cc, uint64_t pcr_base);

/* 6-byte PCR field */
void ts_put_pcr(uint8_t *p, uint64_t base, unsigned ext);
/* 5-byte PTS field with the '0010' prefix */
void ts_put_pts(uint8_t *p, uint64_t pts);

/* PES header for private_stream_1 with a PTS, data_alignment_indicator set: 14 bytes.
 * payload_len = bytes after the header. Returns 14. */
unsigned pes_header(uint8_t *p, unsigned sid, unsigned payload_len, uint64_t pts);
#define PES_HDR_LEN 14u

/* Video PES header (stream_id 0xE0, PES_packet_length 0 = unbounded, as ISO/IEC 13818-1
 * allows for video in a TS; data_alignment_indicator; PTS only: no B frames, so DTS = PTS
 * and is left out) with `stuff` (0..32) 0xFF stuffing bytes. Returns 14 + stuff. */
unsigned pes_header_video(uint8_t *p, uint64_t pts, unsigned stuff);

/* One TS packet of a PES: copies up to 184 bytes (less with a PCR or at the end, where the
 * adaptation field stuffs the packet to 188) from pes[off..len). pusi when off == 0.
 * pcr >= 0: insert a PCR (base; extension 0). Returns the number of PES bytes consumed. */
unsigned ts_pes_packet(uint8_t *p, unsigned pid, unsigned cc, const uint8_t *pes, unsigned len,
                       unsigned off, int64_t pcr);

#endif
