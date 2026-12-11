#include "inet.h"
#include "util.h"

static const uint8_t bcast_mac[6] = { 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF };

/* Replies are built here, then copied by the tx callback into a DMA buffer */
static uint8_t txf[ETH_FRAME_MAX] __attribute__((aligned(32)));

void net_init(struct net *n, const uint8_t mac[6], uint32_t ip, uint32_t mask)
{
	mem_set(n, 0, sizeof *n);
	mem_copy(n->mac, mac, 6);
	n->ip = ip;
	n->mask = mask;
	n->ip_id = 1;
	n->udp_csum_hw = 1;
}

uint32_t csum_add(uint32_t sum, const uint8_t *p, unsigned len)
{
	unsigned i;
	for (i = 0; i + 1 < len; i += 2)
		sum += (uint32_t)(p[i] << 8 | p[i + 1]);
	if (len & 1)
		sum += (uint32_t)p[len - 1] << 8;
	/* keep the sum from overflowing on long buffers */
	return (sum & 0xFFFF) + (sum >> 16);
}

uint16_t csum_fold(uint32_t sum)
{
	while (sum >> 16)
		sum = (sum & 0xFFFF) + (sum >> 16);
	return (uint16_t)~sum;
}

unsigned build_eth(uint8_t *f, const uint8_t dst[6], const uint8_t src[6], uint16_t type)
{
	mem_copy(f, dst, 6);
	mem_copy(f + 6, src, 6);
	put16(f + 12, type);
	return ETH_HLEN;
}

unsigned build_ipv4(uint8_t *p, uint32_t src, uint32_t dst, uint8_t proto, unsigned payload_len,
                    uint16_t id)
{
	p[0] = 0x45;                     /* v4, IHL 5 */
	p[1] = 0;                        /* DSCP/ECN */
	put16(p + 2, IP_HLEN + payload_len);
	put16(p + 4, id);
	put16(p + 6, 0x4000);            /* DF, offset 0 */
	p[8] = IP_TTL_DEFAULT;
	p[9] = proto;
	put16(p + 10, 0);
	put32(p + 12, src);
	put32(p + 16, dst);
	put16(p + 10, csum_fold(csum_add(0, p, IP_HLEN)));
	return IP_HLEN;
}

static uint32_t pseudo_sum(uint32_t src, uint32_t dst, uint8_t proto, unsigned len)
{
	uint8_t ph[12];
	put32(ph, src);
	put32(ph + 4, dst);
	ph[8] = 0;
	ph[9] = proto;
	put16(ph + 10, len);
	return csum_add(0, ph, sizeof ph);
}

unsigned build_udp(uint8_t *p, uint32_t src_ip, uint32_t dst_ip, uint16_t sport, uint16_t dport,
                   const uint8_t *payload, unsigned payload_len)
{
	unsigned ulen = UDP_HLEN + payload_len;
	put16(p, sport);
	put16(p + 2, dport);
	put16(p + 4, ulen);
	put16(p + 6, 0);
	if (payload) {
		uint32_t s = pseudo_sum(src_ip, dst_ip, IPPROTO_UDP, ulen);
		s = csum_add(s, p, UDP_HLEN);
		s = csum_add(s, payload, payload_len);
		uint16_t c = csum_fold(s);
		put16(p + 6, c ? c : 0xFFFF);    /* 0 means "no checksum" in UDP/IPv4 */
	}
	return UDP_HLEN;
}

unsigned net_udp_headers(struct net *n, uint8_t *f, const uint8_t dst_mac[6], uint32_t dst_ip,
                         uint16_t sport, uint16_t dport, unsigned payload_len)
{
	build_eth(f, dst_mac, n->mac, ETHERTYPE_IPV4);
	build_ipv4(f + ETH_HLEN, n->ip, dst_ip, IPPROTO_UDP, UDP_HLEN + payload_len, n->ip_id++);
	build_udp(f + ETH_HLEN + IP_HLEN, n->ip, dst_ip, sport, dport, 0, payload_len);
	return UDP_HDRS;
}

static int net_send(struct net *n, unsigned len)
{
	if (n->tx(n->tx_ctx, txf, len) < 0) {
		n->c.tx_fail++;
		return -1;
	}
	return 0;
}

/* ---- ARP ---- */

const uint8_t *arp_lookup(struct net *n, uint32_t ip)
{
	for (int i = 0; i < ARP_CACHE_N; i++)
		if (n->arp[i].ip == ip && ip != 0 && n->now_ms - n->arp[i].t_ms < ARP_MAX_AGE_MS)
			return n->arp[i].mac;
	return 0;
}

void arp_learn(struct net *n, uint32_t ip, const uint8_t mac[6])
{
	int slot = -1;
	uint32_t oldest = 0;
	if (ip == 0 || !mac_valid_unicast(mac))
		return;
	for (int i = 0; i < ARP_CACHE_N; i++) {
		if (n->arp[i].ip == ip) {
			slot = i;
			break;
		}
		uint32_t age = n->arp[i].ip ? n->now_ms - n->arp[i].t_ms : 0xFFFFFFFFu;
		if (slot < 0 || age > oldest) {   /* empty slots count as the oldest */
			slot = i;
			oldest = age;
		}
	}
	n->arp[slot].ip = ip;
	n->arp[slot].t_ms = n->now_ms;
	mem_copy(n->arp[slot].mac, mac, 6);
}

static unsigned build_arp(struct net *n, uint8_t *f, uint16_t op, const uint8_t eth_dst[6],
                          const uint8_t tha[6], uint32_t tpa)
{
	build_eth(f, eth_dst, n->mac, ETHERTYPE_ARP);
	uint8_t *a = f + ETH_HLEN;
	put16(a, 1);                 /* Ethernet */
	put16(a + 2, ETHERTYPE_IPV4);
	a[4] = 6;
	a[5] = 4;
	put16(a + 6, op);
	mem_copy(a + 8, n->mac, 6);
	put32(a + 14, n->ip);
	mem_copy(a + 18, tha, 6);
	put32(a + 24, tpa);
	/* pad to the 60-byte minimum ourselves (the GEM would too) so the frame is deterministic */
	mem_set(f + ETH_HLEN + ARP_LEN, 0, 60 - ETH_HLEN - ARP_LEN);
	return 60;
}

int arp_send_request(struct net *n, uint32_t ip)
{
	static const uint8_t zero[6];
	unsigned len = build_arp(n, txf, 1, bcast_mac, zero, ip);
	if (net_send(n, len) < 0)
		return -1;
	n->c.tx_arp_req++;
	return 0;
}

static void arp_input(struct net *n, const uint8_t *f, unsigned len)
{
	const uint8_t *a = f + ETH_HLEN;
	if (len < ETH_HLEN + ARP_LEN || get16(a) != 1 || get16(a + 2) != ETHERTYPE_IPV4 ||
	    a[4] != 6 || a[5] != 4) {
		n->c.d_arp++;
		return;
	}
	uint16_t op = get16(a + 6);
	const uint8_t *sha = a + 8;
	uint32_t spa = get32(a + 14), tpa = get32(a + 24);
	n->c.rx_arp++;
	if (tpa != n->ip) {
		/* not for us: only refresh an entry we already have (RFC 826 merge) */
		for (int i = 0; i < ARP_CACHE_N; i++)
			if (n->arp[i].ip == spa && spa != 0)
				arp_learn(n, spa, sha);
		return;
	}
	arp_learn(n, spa, sha);
	if (op == 1) {
		unsigned l = build_arp(n, txf, 2, sha, sha, spa);
		if (net_send(n, l) == 0)
			n->c.tx_arp_reply++;
	} else if (op != 2) {
		n->c.d_arp++;
	}
}

/* ---- IPv4 ---- */

static void icmp_input(struct net *n, const uint8_t *f, const uint8_t *ip, unsigned ihl,
                       unsigned tot)
{
	const uint8_t *ic = ip + ihl;
	unsigned ilen = tot - ihl;
	if (ilen < ICMP_HLEN || ic[0] != 8 || ic[1] != 0 || csum_fold(csum_add(0, ic, ilen)) != 0) {
		n->c.d_icmp++;         /* not an echo request, or a bad checksum */
		return;
	}
	n->c.rx_icmp_echo++;
	if (ETH_HLEN + IP_HLEN + ilen > sizeof txf) {
		n->c.d_icmp++;
		return;
	}
	build_eth(txf, f + 6, n->mac, ETHERTYPE_IPV4);
	build_ipv4(txf + ETH_HLEN, n->ip, get32(ip + 12), IPPROTO_ICMP, ilen, n->ip_id++);
	uint8_t *r = txf + ETH_HLEN + IP_HLEN;
	mem_copy(r, ic, ilen);
	r[0] = 0;                  /* echo reply */
	put16(r + 2, 0);
	put16(r + 2, csum_fold(csum_add(0, r, ilen)));
	unsigned l = ETH_HLEN + IP_HLEN + ilen;
	if (l < 60) {
		mem_set(txf + l, 0, 60 - l);
		l = 60;
	}
	if (net_send(n, l) == 0)
		n->c.tx_icmp++;
}

static void udp_input(struct net *n, const uint8_t *f, const uint8_t *ip, unsigned ihl,
                      unsigned tot)
{
	const uint8_t *u = ip + ihl;
	unsigned ulen = tot - ihl;
	if (ulen < UDP_HLEN || get16(u + 4) < UDP_HLEN || get16(u + 4) > ulen) {
		n->c.d_ip_hdr++;
		return;
	}
	ulen = get16(u + 4);
	if (get16(u + 6) != 0) {
		uint32_t s = pseudo_sum(get32(ip + 12), get32(ip + 16), IPPROTO_UDP, ulen);
		if (csum_fold(csum_add(s, u, ulen)) != 0) {
			n->c.d_udp_csum++;
			return;
		}
	}
	n->c.rx_udp++;
	struct net_udp_meta m;
	m.src_ip = get32(ip + 12);
	m.dst_ip = get32(ip + 16);
	m.src_port = get16(u);
	m.dst_port = get16(u + 2);
	mem_copy(m.src_mac, f + 6, 6);
	if (!n->udp_rx || !n->udp_rx(n->udp_ctx, &m, u + UDP_HLEN, ulen - UDP_HLEN))
		n->c.d_udp_port++;
}

static void ipv4_input(struct net *n, const uint8_t *f, unsigned len)
{
	const uint8_t *ip = f + ETH_HLEN;
	unsigned avail = len - ETH_HLEN;
	if (avail < IP_HLEN || (ip[0] >> 4) != 4) {
		n->c.d_ip_hdr++;
		return;
	}
	unsigned ihl = (ip[0] & 15) * 4u, tot = get16(ip + 2);
	if (ihl < IP_HLEN || tot < ihl || tot > avail) {   /* tot < avail: Ethernet padding */
		n->c.d_ip_hdr++;
		return;
	}
	if (csum_fold(csum_add(0, ip, ihl)) != 0) {
		n->c.d_ip_csum++;
		return;
	}
	uint32_t dst = get32(ip + 16);
	uint32_t bcast = n->ip | ~n->mask;
	int unicast = dst == n->ip;
	if (!unicast && dst != 0xFFFFFFFFu && dst != bcast) {
		n->c.d_not_us++;
		return;
	}
	if (get16(ip + 6) & 0x3FFF) {          /* MF or a fragment offset */
		n->c.d_ip_frag++;
		return;
	}
	/* a sender on our subnet talking to us: remember its MAC (saves an ARP round trip) */
	uint32_t src = get32(ip + 12);
	if (unicast && (src & n->mask) == (n->ip & n->mask))
		arp_learn(n, src, f + 6);
	switch (ip[9]) {
	case IPPROTO_ICMP:
		if (unicast)
			icmp_input(n, f, ip, ihl, tot);
		else
			n->c.d_icmp++;            /* no replies to broadcast pings */
		break;
	case IPPROTO_UDP:
		udp_input(n, f, ip, ihl, tot);
		break;
	default:
		n->c.d_proto++;
	}
}

void net_input(struct net *n, const uint8_t *f, unsigned len)
{
	n->c.rx_frames++;
	if (len < ETH_HLEN) {
		n->c.d_short++;
		return;
	}
	if (mem_cmp(f, n->mac, 6) != 0 && mem_cmp(f, bcast_mac, 6) != 0) {
		n->c.d_not_us++;           /* the GEM filters these already; multicast lands here */
		return;
	}
	switch (get16(f + 12)) {
	case ETHERTYPE_ARP:
		arp_input(n, f, len);
		break;
	case ETHERTYPE_IPV4:
		ipv4_input(n, f, len);
		break;
	default:
		n->c.d_ethertype++;
	}
}

int net_udp_send(struct net *n, const uint8_t dst_mac[6], uint32_t dst_ip, uint16_t sport,
                 uint16_t dport, const uint8_t *data, unsigned len)
{
	if (len > UDP_MAX_PAYLOAD)
		return -1;
	build_eth(txf, dst_mac, n->mac, ETHERTYPE_IPV4);
	build_ipv4(txf + ETH_HLEN, n->ip, dst_ip, IPPROTO_UDP, UDP_HLEN + len, n->ip_id++);
	mem_copy(txf + UDP_HDRS, data, len);
	/* With TX checksum offload the GEM inserts the UDP checksum and needs the field zeroed
	 * (Linux macb_clear_csum: Zynq gets it wrong otherwise for short datagrams). */
	build_udp(txf + ETH_HLEN + IP_HLEN, n->ip, dst_ip, sport, dport,
	          n->udp_csum_hw ? 0 : txf + UDP_HDRS, len);
	unsigned l = UDP_HDRS + len;
	if (l < 60) {
		mem_set(txf + l, 0, 60 - l);
		l = 60;
	}
	if (net_send(n, l) < 0)
		return -1;
	n->c.tx_udp++;
	return 0;
}
