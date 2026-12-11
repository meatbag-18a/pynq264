/* RTL8211E on GEM0's MDIO (MIO 52/53): hardware reset on MIO 9 (active low, through the PS
 * GPIO; ps7_init pulses it too, "ENET0 RESET"), interrupt on MIO 10 (read only, not used),
 * address scan, RGMII delay setting, autonegotiation, link polling. */
#ifndef PUMP_PHY_H
#define PUMP_PHY_H
#include <stdint.h>
#include "mii.h"

#ifndef PUMP_RGMII_DELAY
#define PUMP_RGMII_DELAY DLY_BOTH   /* = DT "rgmii-id": the Zynq MIO adds no delay itself */
#endif

struct phy_state {
	int addr;                   /* -1 = none found */
	uint32_t id;
	enum rgmii_delay delay;     /* requested */
	uint16_t delay_reg;         /* ext page 0xA4 reg 28 as read back */
	struct link link;
	uint32_t link_changes;
};
extern struct phy_state phy;

void phy_hw_reset(void);                   /* MIO 9 low 20 ms, then 150 ms to settle */
int phy_scan(int verbose);                 /* MDIO 0..31; picks the RTL8211E; returns addr */
/* Soft reset, delays, advertise 1000F/H + 100F/H + 10F/H, restart autonegotiation */
int phy_configure(enum rgmii_delay d);
int phy_set_delay(enum rgmii_delay d);     /* write reg 28 + read back; no AN restart */
int phy_read_delay(uint16_t *reg);
void phy_restart_an(void);
/* Read the link; returns 1 if it changed (phy.link updated). */
int phy_poll(void);
void phy_dump(void);                       /* registers 0-31 of page 0, delay reg, MIO 10 */
int phy_int_pin(void);                     /* MIO 10 level (INTB, active low) */

#endif
