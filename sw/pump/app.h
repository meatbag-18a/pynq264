/* State shared by main.c, console.c and stream.c */
#ifndef PUMP_APP_H
#define PUMP_APP_H
#include <stdint.h>
#include "clk.h"
#include "ctrl.h"
#include "inet.h"
#include "mac.h"

#define BOARD_IP    0xC0A802FEu   /* 192.168.2.254 (PLAN.md; 192.168.1.0/24 is another network at the user's) */
#define BOARD_MASK  0xFFFFFF00u   /* /24, no gateway */

extern struct net netif;
extern struct ctrl ctl;
extern struct ps_clocks clk;
extern uint8_t board_mac_addr[6];
extern struct mac_info mac_info;

uint32_t now_ms(void);
void net_bringup(int hw_reset);   /* PHY reset/scan/configure (GEM already initialised) */
void net_summary(void);           /* one-line counters (heartbeat) */

#endif
