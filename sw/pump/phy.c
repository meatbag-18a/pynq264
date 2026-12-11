#include "phy.h"
#include "gem.h"
#include "timer.h"
#include "uart.h"
#include "zynq.h"

/* PS GPIO bank 0 = MIO 0-31 (UG585 appendix B.19) */
#define GPIO_BASE       0xE000A000u
#define GPIO_MASK_DATA0_LSW (GPIO_BASE + 0x000)   /* [31:16] mask (0 = write), [15:0] data */
#define GPIO_DATA0_RO   (GPIO_BASE + 0x060)
#define GPIO_DIRM0      (GPIO_BASE + 0x204)
#define GPIO_OEN0       (GPIO_BASE + 0x208)
#define PHY_RST_MIO     9
#define PHY_INT_MIO     10

struct phy_state phy = { .addr = -1, .delay = PUMP_RGMII_DELAY };

static void gpio0_write(unsigned pin, int v)
{
	REG(GPIO_MASK_DATA0_LSW) = (~(1u << pin) & 0xFFFFu) << 16 | (v ? 1u << pin : 0);
}

void phy_hw_reset(void)
{
	REG(GPIO_DIRM0) |= 1u << PHY_RST_MIO;
	REG(GPIO_OEN0) |= 1u << PHY_RST_MIO;
	gpio0_write(PHY_RST_MIO, 0);
	delay_ms(20);              /* RTL8211E: PHYRSTB low >= 10 ms */
	gpio0_write(PHY_RST_MIO, 1);
	delay_ms(150);             /* registers accessible >= 30 ms after reset (margin) */
}

int phy_int_pin(void)
{
	return (REG(GPIO_DATA0_RO) >> PHY_INT_MIO) & 1;
}

static int rd(unsigned reg) { return gem_mdio_read((unsigned)phy.addr, reg); }
static int wr(unsigned reg, uint16_t v) { return gem_mdio_write((unsigned)phy.addr, reg, v); }

int phy_scan(int verbose)
{
	int found = -1, any = -1;
	if (verbose)
		printf("  MDIO scan 0-31:");
	for (unsigned a = 0; a < 32; a++) {
		int id1 = gem_mdio_read(a, MII_PHYID1), id2 = gem_mdio_read(a, MII_PHYID2);
		if (id1 < 0 || id2 < 0) {
			if (verbose)
				printf(" [MDIO timeout at %u]", a);
			break;
		}
		if ((id1 == 0xFFFF && id2 == 0xFFFF) || (id1 == 0 && id2 == 0))
			continue;
		uint32_t id = (uint32_t)id1 << 16 | (uint32_t)id2;
		if (verbose)
			printf(" %u:0x%08x%s", a, (unsigned)id, id == RTL8211E_ID ? "(RTL8211E)" : "");
		if (any < 0)
			any = (int)a;
		/* address 0 may be a broadcast alias on Realtek PHYs: prefer a non-zero match */
		if (id == RTL8211E_ID && (found <= 0))
			found = (int)a;
	}
	if (found < 0)
		found = any;
	if (verbose && found < 0)
		printf(" no PHY answers\n");
	else if (verbose)
		printf(" -> using %d\n", found);
	phy.addr = found;
	if (found >= 0)
		phy.id = (uint32_t)gem_mdio_read((unsigned)found, MII_PHYID1) << 16 |
		         (uint32_t)gem_mdio_read((unsigned)found, MII_PHYID2);
	return found;
}

/* reg 28 on extension page 0xA4: page 7 (extension pages) in reg 31, page number in reg 30 */
static int ext_page(void)
{
	if (wr(RTL_PAGE_REG, 7) || wr(RTL_EXT_PAGE_REG, RTL_DELAY_PAGE))
		return -1;
	return 0;
}

int phy_read_delay(uint16_t *reg)
{
	if (phy.addr < 0 || ext_page())
		return -1;
	int v = rd(RTL_DELAY_REG);
	wr(RTL_PAGE_REG, 0);
	if (v < 0)
		return -1;
	*reg = (uint16_t)v;
	return 0;
}

int phy_set_delay(enum rgmii_delay d)
{
	if (phy.addr < 0 || ext_page())
		return -1;
	int v = rd(RTL_DELAY_REG);
	if (v >= 0)
		wr(RTL_DELAY_REG, rtl_delay_reg((uint16_t)v, d));
	wr(RTL_PAGE_REG, 0);
	phy.delay = d;
	uint16_t r = 0;
	if (v < 0 || phy_read_delay(&r))
		return -1;
	phy.delay_reg = r;
	return 0;
}

void phy_restart_an(void)
{
	if (phy.addr < 0)
		return;
	wr(MII_BMCR, BMCR_ANENABLE | BMCR_ANRESTART);
	phy.link.up = 0;
}

int phy_configure(enum rgmii_delay d)
{
	if (phy.addr < 0)
		return -1;
	wr(MII_BMCR, BMCR_RESET);
	for (int i = 0; i < 100; i++) {          /* self-clearing, < 0.5 s */
		delay_ms(5);
		int v = rd(MII_BMCR);
		if (v >= 0 && !(v & BMCR_RESET))
			break;
	}
	int r = phy_set_delay(d);
	wr(MII_ADV, ADV_100F | ADV_100H | ADV_10F | ADV_10H | ADV_CSMA);
	wr(MII_CTRL1000, CTRL1000_1000F | CTRL1000_1000H);
	phy_restart_an();
	return r;
}

int phy_poll(void)
{
	struct link l = { 0, 0, 0 };
	if (phy.addr >= 0) {
		int bmsr = rd(MII_BMSR);
		bmsr = rd(MII_BMSR);                 /* link status is latched low: read twice */
		int physr = rd(RTL_PHYSR);
		if (bmsr >= 0 && physr >= 0 && (bmsr & BMSR_LSTATUS)) {
			if (phy.id == RTL8211E_ID) {
				rtl_physr_decode((uint16_t)physr, &l);
			} else {
				int adv = rd(MII_ADV), lpa = rd(MII_LPA);
				int c1000 = rd(MII_CTRL1000), s1000 = rd(MII_STAT1000);
				mii_resolve((uint16_t)bmsr, (uint16_t)adv, (uint16_t)lpa, (uint16_t)c1000,
				            (uint16_t)s1000, &l);
			}
		}
	}
	if (l.up != phy.link.up || (l.up && (l.mbps != phy.link.mbps || l.full != phy.link.full))) {
		phy.link = l;
		phy.link_changes++;
		return 1;
	}
	return 0;
}

void phy_dump(void)
{
	if (phy.addr < 0) {
		printf("  no PHY\n");
		return;
	}
	printf("  PHY %d id 0x%08x, page 0 registers:\n", phy.addr, (unsigned)phy.id);
	wr(RTL_PAGE_REG, 0);
	for (unsigned r = 0; r < 32; r++) {
		int v = rd(r);
		printf("   %2u:%04x%s", r, (unsigned)(v & 0xFFFF), r % 8 == 7 ? "\n" : "");
	}
	uint16_t d = 0;
	if (phy_read_delay(&d) == 0)
		printf("  RGMII delay reg (ext page 0xA4 reg 28) 0x%04x = %s (requested %s)\n",
		       (unsigned)d, rgmii_delay_name(rtl_delay_mode(d)), rgmii_delay_name(phy.delay));
	printf("  INTB (MIO 10) = %d\n", phy_int_pin());
}
