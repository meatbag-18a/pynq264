/* UDP stream from DDR (B4): zero-copy scatter-gather TX of test datagrams (tput.h) to one
 * destination, as fast as the ring takes them or at a set rate. Started by the UART `tput`
 * command or by `start` on the control port; later phases replace the pattern payload with
 * the PL's capture rings. */
#ifndef PUMP_STREAM_H
#define PUMP_STREAM_H
#include <stdint.h>

enum stream_origin { ORIGIN_UART = 0, ORIGIN_CTRL };

struct stream_cfg {
	uint32_t ip;
	uint16_t port;
	const uint8_t *mac;        /* NULL: resolve by ARP */
	uint32_t seconds;          /* 0 = until stopped */
	uint32_t mbps;             /* UDP payload rate cap, 0 = as fast as possible */
	uint32_t len;              /* UDP payload bytes per datagram, 16..1472 */
	enum stream_origin origin;
};

#define STREAM_SPORT 5004      /* source port of stream datagrams */

void stream_init(void);        /* fill and clean the DDR pattern area */
void stream_start(const struct stream_cfg *cfg);
void stream_stop(const char *why);
int stream_active(void);
enum stream_origin stream_origin(void);
void stream_poll(void);        /* main loop: queue frames */
unsigned stream_status(char *buf, unsigned cap);   /* key=value list */

#endif
