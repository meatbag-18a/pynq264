/* SMPTE 302M (AES3 data in MPEG-2 TS) packing for 2 channels of 24-bit LPCM, from the audio
 * FIFO's 64-bit sample words (rtl/hdmi/aud_fifo.v, docs/phases/04-results.md):
 *   [23:0] L, [47:24] R, [58:48] flags: [48] B, [49] V_L, [50] U_L, [51] C_L, [52] parity
 *   error L, [53] V_R, [54] U_R, [55] C_R, [56] parity error R, [57] flat, [58] ECC error.
 *
 * PES payload = a 4-byte AES3 header, then 7 bytes per sample pair:
 *   header: audio_packet_size (16 bits, = 7 x pairs), number_channels (2) = 0 (2 ch),
 *           channel_identification (8) = 0, bits_per_sample (2) = 2 (24 bit), alignment (4) = 0
 *   pair:   a 56-bit MSB-first bit string: L bits 0..23 (LSB first), then V U C F of the L
 *           subframe, R bits 0..23 (LSB first), then V U C F of the R subframe.
 * F (frame/block start) is set in the L subframe of the sample that carries the IEC 60958 B
 * flag. V = the source V bit, or 1 if the decoder saw a parity or ECC error on the sample.
 * This matches ffmpeg's s302m encoder/decoder (libavcodec/s302menc.c, s302m.c; checked
 * byte-exact by make pump-test and decode-exact by test/check_ts.py). Pure. */
#ifndef PUMP_S302M_H
#define PUMP_S302M_H
#include <stdint.h>

#define S302M_HDR       4u
#define S302M_PAIR      7u      /* bytes per stereo 24-bit sample pair */

#define AUDW_B          (1ull << 48)
#define AUDW_V_L        (1ull << 49)
#define AUDW_U_L        (1ull << 50)
#define AUDW_C_L        (1ull << 51)
#define AUDW_PAR_L      (1ull << 52)
#define AUDW_V_R        (1ull << 53)
#define AUDW_U_R        (1ull << 54)
#define AUDW_C_R        (1ull << 55)
#define AUDW_PAR_R      (1ull << 56)
#define AUDW_FLAT       (1ull << 57)
#define AUDW_ECC        (1ull << 58)

/* AES3 header for `pairs` sample pairs; returns 4 */
unsigned s302m_header(uint8_t *p, unsigned pairs);
/* Pack n sample words; returns 7 * n */
unsigned s302m_pack(uint8_t *p, const uint64_t *w, unsigned n);

#endif
