/* Minimal IPv4 for sw/pump: Ethernet II, ARP (reply + small cache + requests), IPv4 (no
 * options sent, none needed on receive, no fragments), ICMP echo reply, UDP. Everything else
 * is dropped and counted. Pure: no hardware access; frames go out through a callback, so the
 * host test (make pump-test) runs the same code against reference packets. */
#ifndef PUMP_INET_H
#define PUMP_INET_H
#include <stdint.h>

#define ETH_HLEN        14
#define IP_HLEN         20
#define UDP_HLEN        8
#define ICMP_HLEN       8
#define ARP_LEN         28
#define ETH_MTU         1500
#define UDP_MAX_PAYLOAD (ETH_MTU - IP_HLEN - UDP_HLEN)   /* 1472 */
#define ETH_FRAME_MAX   (ETH_HLEN + ETH_MTU)             /* 1514, without FCS */
#define UDP_HDRS        (ETH_HLEN + IP_HLEN + UDP_HLEN)  /* 42: Eth + IPv4 + UDP */

#define ETHERTYPE_IPV4  0x0800
#define ETHERTYPE_ARP   0x0806
#define IPPROTO_ICMP    1
#define IPPROTO_UDP     17
#define IP_TTL_DEFAULT  64

#define ARP_CACHE_N     8
#define ARP_MAX_AGE_MS  300000u   /* 5 min */

struct arp_entry {
	uint32_t ip;          /* 0 = empty */
	uint32_t t_ms;        /* last update */
	uint8_t mac[6];
};

struct net_counters {
	uint32_t rx_frames, rx_arp, rx_icmp_echo, rx_udp;
	/* drops */
	uint32_t d_short, d_ethertype, d_not_us, d_arp, d_ip_hdr, d_ip_csum, d_ip_frag, d_proto,
	         d_icmp, d_udp_csum, d_udp_port;
	uint32_t tx_arp_reply, tx_arp_req, tx_icmp, tx_udp, tx_fail;
};

/* Who sent a UDP datagram to us */
struct net_udp_meta {
	uint32_t src_ip, dst_ip;
	uint16_t src_port, dst_port;
	uint8_t src_mac[6];
};

/* Send one complete frame (Ethernet header first, no FCS). Returns 0 if queued, < 0 if not. */
typedef int (*net_tx_fn)(void *ctx, const uint8_t *frame, unsigned len);
/* A UDP datagram for us. Returns 1 if a listener took it, 0 if the port is closed. */
typedef int (*net_udp_fn)(void *ctx, const struct net_udp_meta *m, const uint8_t *data,
                          unsigned len);

struct net {
	uint8_t mac[6];
	uint32_t ip, mask;              /* host order */
	uint16_t ip_id;
	uint8_t udp_csum_hw;            /* 1: UDP checksum left 0 for the GEM to insert */
	uint32_t now_ms;                /* set by the caller before net_input */
	net_tx_fn tx;
	void *tx_ctx;
	net_udp_fn udp_rx;
	void *udp_ctx;
	struct arp_entry arp[ARP_CACHE_N];
	struct net_counters c;
};

void net_init(struct net *n, const uint8_t mac[6], uint32_t ip, uint32_t mask);
/* One received frame (FCS already stripped). Replies go out through n->tx. */
void net_input(struct net *n, const uint8_t *frame, unsigned len);

/* ARP cache */
const uint8_t *arp_lookup(struct net *n, uint32_t ip);    /* NULL if unknown or too old */
void arp_learn(struct net *n, uint32_t ip, const uint8_t mac[6]);
int arp_send_request(struct net *n, uint32_t ip);          /* broadcast who-has; 0 = sent */

/* Send a UDP datagram (len <= UDP_MAX_PAYLOAD) as one frame. 0 = queued. */
int net_udp_send(struct net *n, const uint8_t dst_mac[6], uint32_t dst_ip, uint16_t sport,
                 uint16_t dport, const uint8_t *data, unsigned len);

/* Internet checksum: add bytes as big-endian 16-bit words (odd tail padded with 0) to a
 * running 32-bit sum; fold and complement. */
uint32_t csum_add(uint32_t sum, const uint8_t *p, unsigned len);
uint16_t csum_fold(uint32_t sum);

/* Header builders. Return the bytes written. */
unsigned build_eth(uint8_t *f, const uint8_t dst[6], const uint8_t src[6], uint16_t type);
/* 20-byte IPv4 header, DF set, header checksum filled in */
unsigned build_ipv4(uint8_t *p, uint32_t src, uint32_t dst, uint8_t proto, unsigned payload_len,
                    uint16_t id);
/* 8-byte UDP header. payload != NULL: checksum over the pseudo-header, header and payload;
 * payload == NULL: checksum field 0 (left for the GEM's offload, or "no checksum"). */
unsigned build_udp(uint8_t *p, uint32_t src_ip, uint32_t dst_ip, uint16_t sport, uint16_t dport,
                   const uint8_t *payload, unsigned payload_len);
/* Eth + IPv4 + UDP headers (UDP_HDRS bytes) for a datagram of `payload_len` bytes whose
 * payload is not in this buffer: UDP checksum 0. Takes the next IP ID from n. */
unsigned net_udp_headers(struct net *n, uint8_t *f, const uint8_t dst_mac[6], uint32_t dst_ip,
                         uint16_t sport, uint16_t dport, unsigned payload_len);

#endif
