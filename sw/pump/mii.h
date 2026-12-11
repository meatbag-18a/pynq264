/* MII register decoding (IEEE 802.3 clause 22) and the RTL8211E's vendor registers. Pure:
 * also built for the host test. The MDIO access itself is in phy.c. */
#ifndef PUMP_MII_H
#define PUMP_MII_H
#include <stdint.h>

/* Clause 22 registers */
#define MII_BMCR        0
#define MII_BMSR        1
#define MII_PHYID1      2
#define MII_PHYID2      3
#define MII_ADV         4
#define MII_LPA         5
#define MII_CTRL1000    9
#define MII_STAT1000    10
#define MII_ESTATUS     15

#define BMCR_RESET      0x8000
#define BMCR_ANENABLE   0x1000
#define BMCR_ANRESTART  0x0200
#define BMCR_FULLDPLX   0x0100
#define BMCR_SPEED1000  0x0040
#define BMSR_ANEGDONE   0x0020
#define BMSR_LSTATUS    0x0004
#define ADV_10H         0x0020
#define ADV_10F         0x0040
#define ADV_100H        0x0080
#define ADV_100F        0x0100
#define ADV_PAUSE       0x0400
#define ADV_CSMA        0x0001
#define CTRL1000_1000F  0x0200
#define CTRL1000_1000H  0x0100
#define STAT1000_LP_F   0x0800   /* link partner 1000BASE-T full duplex */
#define STAT1000_LP_H   0x0400

/* RTL8211E (datasheet rev 1.x; 0x001CC915 = OUI 00-E0-4C, model 0x11, rev 5) */
#define RTL8211E_ID         0x001CC915u
#define RTL_PHYCR           16    /* PHY specific control */
#define RTL_PHYSR           17    /* PHY specific status */
#define RTL_INER            18
#define RTL_INSR            19
#define RTL_RXERC           24    /* RX error counter */
#define RTL_EXT_PAGE_REG    30    /* extension page number (page 7 selected in reg 31) */
#define RTL_PAGE_REG        31
#define RTL_DELAY_PAGE      0xA4  /* extension page holding reg 28 below */
#define RTL_DELAY_REG       28
/* Reg 28 of extension page 0xA4 (undocumented in the public datasheet; used by U-Boot's and
 * Linux's realtek drivers for rgmii/-id/-rxid/-txid): bit 13 = the delays follow bits 12/11
 * instead of the RXDLY/TXDLY strap pins. Bit 12 is "TX delay" and bit 11 "RX delay" in both
 * drivers' #defines (Linux's comment says the reverse); the four combinations cover either
 * reading. */
#define RTL_DLY_FORCE       0x2000
#define RTL_DLY_TX          0x1000
#define RTL_DLY_RX          0x0800

#define PHYSR_SPEED_SHIFT   14    /* 10 = 1000, 01 = 100, 00 = 10 */
#define PHYSR_DUPLEX        0x2000
#define PHYSR_RESOLVED      0x0800
#define PHYSR_LINK          0x0400  /* real-time link */
#define PHYSR_MDI_CROSSOVER 0x0040

enum rgmii_delay { DLY_STRAP = 0, DLY_NONE, DLY_TX, DLY_RX, DLY_BOTH, DLY_N };

struct link {
	int up;
	int mbps;       /* 10, 100, 1000; 0 = unknown */
	int full;       /* full duplex */
};

/* Link from the standard registers: highest common ability of what we advertised and the
 * partner's. Returns 0 if autonegotiation hasn't completed (then *l is down). */
int mii_resolve(uint16_t bmsr, uint16_t adv, uint16_t lpa, uint16_t ctrl1000, uint16_t stat1000,
                struct link *l);
/* Link from the RTL8211E's PHYSR (reg 17). Returns 0 if speed/duplex isn't resolved. */
int rtl_physr_decode(uint16_t physr, struct link *l);
/* New reg 28 value for a delay mode, keeping the other (test/debug) bits of `old`. */
uint16_t rtl_delay_reg(uint16_t old, enum rgmii_delay mode);
/* The mode reg 28 bits mean (DLY_STRAP if bit 13 is clear) */
enum rgmii_delay rtl_delay_mode(uint16_t reg);
const char *rgmii_delay_name(enum rgmii_delay mode);
int rgmii_delay_parse(const char *word, unsigned len);   /* -1 if unknown */

#endif
