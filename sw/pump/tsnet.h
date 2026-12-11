/* The MPEG-TS stream on the board (formats ts and rtx, docs/protocol.md): tss.c's engine on
 * GEM0 (header buffer + one descriptor pointing at the DDR datagram slot), the capture source
 * (capture.c), and the control port's start/stop/nack/status. */
#ifndef PUMP_TSNET_H
#define PUMP_TSNET_H
#include <stdint.h>
#include "ctrl.h"

const char *tsnet_start(uint32_t ip, const uint8_t mac[6], const struct ctrl_cfg *cfg);
void tsnet_stop(const char *why);
int tsnet_active(void);
void tsnet_poll(void);
int32_t tsnet_nack(uint32_t first, uint32_t count, uint32_t *expired);
unsigned tsnet_status(char *buf, unsigned cap);
void tsnet_report(void);           /* UART `ts` */

#endif
