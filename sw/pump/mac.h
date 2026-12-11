/* The board's MAC address (PLAN.md §6). In order:
 *   1. a factory MAC in the QSPI flash's OTP area (Digilent programs one at OTP 0x20 on its
 *      Spansion S25FL-S boards; read-only access, see mac.c);
 *   2. a locally administered MAC hashed from the S25FL-S's factory 128-bit random number
 *      (OTP 0x00-0x0F, programmed by Spansion, unique per chip): stable per board;
 *   3. PUMP_MAC_FIXED (locally administered, build-time).
 * The device DNA, which PLAN.md names, is a PL feature (DNA_PORT, or JTAG): the PS can't read
 * it without a PL design that exposes it. */
#ifndef PUMP_MAC_H
#define PUMP_MAC_H
#include <stdint.h>

enum mac_source { MAC_OTP = 0, MAC_FLASH_RANDOM, MAC_FIXED };

struct mac_info {
	enum mac_source source;
	uint8_t jedec[3];           /* RDID: manufacturer, type, capacity */
	int otp_read;               /* 1 if the OTP read was attempted */
	uint8_t otp[0x28];          /* OTP 0x00-0x27 */
};

/* Fills mac; returns the source. info may be NULL. */
enum mac_source board_mac(uint8_t mac[6], struct mac_info *info);
const char *mac_source_name(enum mac_source s);

#endif
