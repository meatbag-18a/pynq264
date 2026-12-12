#include "ts.h"
#include "util.h"

uint32_t ts_crc32(const uint8_t *p, unsigned len)
{
	uint32_t c = 0xFFFFFFFFu;
	while (len--) {
		c ^= (uint32_t)*p++ << 24;
		for (int i = 0; i < 8; i++)
			c = c & 0x80000000u ? c << 1 ^ 0x04C11DB7u : c << 1;
	}
	return c;
}

void ts_header(uint8_t *p, unsigned pid, int pusi, unsigned afc, unsigned cc)
{
	p[0] = 0x47;
	p[1] = (uint8_t)((pusi ? 0x40 : 0) | (pid >> 8 & 0x1F));
	p[2] = (uint8_t)pid;
	p[3] = (uint8_t)(afc << 4 | (cc & 0xF));
}

/* PSI packet: header, pointer_field 0, the section (+ CRC), 0xFF stuffing */
static void psi_packet(uint8_t *p, unsigned pid, unsigned cc, uint8_t *sec, unsigned sec_len)
{
	uint32_t crc = ts_crc32(sec, sec_len);
	ts_header(p, pid, 1, 1, cc);
	p[4] = 0;
	mem_copy(p + 5, sec, sec_len);
	put32(p + 5 + sec_len, crc);
	mem_set(p + 9 + sec_len, 0xFF, TS_PKT - 9 - sec_len);
}

void ts_pat(uint8_t *p, unsigned cc)
{
	uint8_t s[12];
	s[0] = 0x00;                        /* table_id: program_association_section */
	put16(s + 1, 0xB000u | 13);         /* syntax 1, '0', reserved '11', section_length */
	put16(s + 3, TS_TSID);
	s[5] = 0xC1;                        /* reserved, version 0, current_next 1 */
	s[6] = 0;                           /* section_number */
	s[7] = 0;                           /* last_section_number */
	put16(s + 8, TS_PROGRAM);
	put16(s + 10, 0xE000u | PID_PMT);
	psi_packet(p, PID_PAT, cc, s, sizeof s);
}

void ts_pmt(uint8_t *p, unsigned cc, unsigned version, uint32_t audio_hz, int video)
{
	uint8_t s[48];
	unsigned n = 0;
	s[n++] = 0x02;                      /* table_id: TS_program_map_section */
	n += 2;                             /* section_length, below */
	put16(s + n, TS_PROGRAM);
	n += 2;
	s[n++] = (uint8_t)(0xC1 | (version & 0x1F) << 1);
	s[n++] = 0;
	s[n++] = 0;
	put16(s + n, 0xE000u | PID_AUDIO);  /* PCR_PID */
	n += 2;
	put16(s + n, 0xF000u);              /* program_info_length 0 */
	n += 2;
	if (video) {
		s[n++] = STREAM_TYPE_H264;
		put16(s + n, 0xE000u | PID_VIDEO);
		n += 2;
		put16(s + n, 0xF000u);          /* ES_info_length 0 */
		n += 2;
	}
	s[n++] = STREAM_TYPE_PRIVATE_PES;
	put16(s + n, 0xE000u | PID_AUDIO);
	n += 2;
	put16(s + n, 0xF000u | 16);         /* ES_info_length */
	n += 2;
	s[n++] = 0x05;                      /* registration_descriptor */
	s[n++] = 4;
	s[n++] = 'B'; s[n++] = 'S'; s[n++] = 'S'; s[n++] = 'D';
	s[n++] = PMAI_TAG;                  /* user private: sample rate */
	s[n++] = 8;
	put32(s + n, PMAI_ID);
	n += 4;
	put32(s + n, audio_hz);
	n += 4;
	put16(s + 1, 0xB000u | (n - 3 + 4)); /* syntax 1, '0', reserved; length incl. CRC: 34/39 */
	psi_packet(p, PID_PMT, cc, s, n);
}

void ts_null(uint8_t *p)
{
	ts_header(p, PID_NULL, 0, 1, 0);
	mem_set(p + 4, 0xFF, TS_PKT - 4);
}

void ts_put_pcr(uint8_t *p, uint64_t base, unsigned ext)
{
	base &= PTS_MASK;
	p[0] = (uint8_t)(base >> 25);
	p[1] = (uint8_t)(base >> 17);
	p[2] = (uint8_t)(base >> 9);
	p[3] = (uint8_t)(base >> 1);
	p[4] = (uint8_t)((base & 1) << 7 | 0x7E | (ext >> 8 & 1));
	p[5] = (uint8_t)ext;
}

void ts_put_pts(uint8_t *p, uint64_t pts)
{
	pts &= PTS_MASK;
	p[0] = (uint8_t)(0x21 | (pts >> 29 & 0x0E));
	put16(p + 1, (uint32_t)(pts >> 14 & 0xFFFE) | 1);
	put16(p + 3, (uint32_t)(pts << 1 & 0xFFFE) | 1);
}

void ts_pcr_only(uint8_t *p, unsigned pid, unsigned cc, uint64_t pcr_base)
{
	ts_header(p, pid, 0, 2, cc);
	p[4] = 183;                         /* adaptation_field_length: the rest of the packet */
	p[5] = 0x10;                        /* PCR_flag */
	ts_put_pcr(p + 6, pcr_base, 0);
	mem_set(p + 12, 0xFF, TS_PKT - 12);
}

unsigned pes_header(uint8_t *p, unsigned sid, unsigned payload_len, uint64_t pts)
{
	p[0] = 0;
	p[1] = 0;
	p[2] = 1;
	p[3] = (uint8_t)sid;
	put16(p + 4, 8 + payload_len);      /* 3 flag/length bytes + 5 PTS bytes + payload */
	p[6] = 0x84;                        /* '10', not scrambled, data_alignment_indicator */
	p[7] = 0x80;                        /* PTS only */
	p[8] = 5;                           /* PES_header_data_length */
	ts_put_pts(p + 9, pts);
	return PES_HDR_LEN;
}

unsigned pes_header_video(uint8_t *p, uint64_t pts, unsigned stuff)
{
	p[0] = 0;
	p[1] = 0;
	p[2] = 1;
	p[3] = PES_SID_VIDEO;
	p[4] = 0;                           /* PES_packet_length 0: unbounded */
	p[5] = 0;
	p[6] = 0x84;                        /* '10', not scrambled, data_alignment_indicator */
	p[7] = 0x80;                        /* PTS only */
	p[8] = (uint8_t)(5 + stuff);        /* PES_header_data_length */
	ts_put_pts(p + 9, pts);
	mem_set(p + 14, 0xFF, stuff);
	return PES_HDR_LEN + stuff;
}

unsigned ts_pes_packet(uint8_t *p, unsigned pid, unsigned cc, const uint8_t *pes, unsigned len,
                       unsigned off, int64_t pcr)
{
	unsigned rem = len - off;
	unsigned af = pcr >= 0 ? 8 : 0;     /* adaptation field bytes incl. its length byte */
	unsigned room = 184 - af;
	unsigned take = rem < room ? rem : room;
	if (take < room)
		af = 184 - take;                /* stuffing to 188; 1 = a lone length byte of 0 */
	ts_header(p, pid, off == 0, af ? 3 : 1, cc);
	if (af) {
		p[4] = (uint8_t)(af - 1);
		if (af > 1) {
			p[5] = pcr >= 0 ? 0x10 : 0x00;
			unsigned k = 6;
			if (pcr >= 0) {
				ts_put_pcr(p + 6, (uint64_t)pcr, 0);
				k = 12;
			}
			mem_set(p + k, 0xFF, 4 + af - k);
		}
	}
	mem_copy(p + 4 + af, pes + off, take);
	return take;
}
