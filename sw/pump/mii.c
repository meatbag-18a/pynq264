#include "mii.h"

int mii_resolve(uint16_t bmsr, uint16_t adv, uint16_t lpa, uint16_t ctrl1000, uint16_t stat1000,
                struct link *l)
{
	l->up = 0;
	l->mbps = 0;
	l->full = 0;
	if (!(bmsr & BMSR_ANEGDONE))
		return 0;
	l->up = (bmsr & BMSR_LSTATUS) != 0;
	/* STAT1000's partner bits sit two places above our CTRL1000 bits */
	uint16_t g = (uint16_t)(ctrl1000 & (stat1000 >> 2));
	uint16_t c = adv & lpa;
	if (g & CTRL1000_1000F)      { l->mbps = 1000; l->full = 1; }
	else if (g & CTRL1000_1000H) { l->mbps = 1000; l->full = 0; }
	else if (c & ADV_100F)       { l->mbps = 100;  l->full = 1; }
	else if (c & ADV_100H)       { l->mbps = 100;  l->full = 0; }
	else if (c & ADV_10F)        { l->mbps = 10;   l->full = 1; }
	else if (c & ADV_10H)        { l->mbps = 10;   l->full = 0; }
	else                         { l->up = 0; }
	return 1;
}

int rtl_physr_decode(uint16_t physr, struct link *l)
{
	static const int speed[4] = { 10, 100, 1000, 0 };
	l->up = (physr & PHYSR_LINK) != 0;
	l->mbps = 0;
	l->full = 0;
	if (!(physr & PHYSR_RESOLVED))
		return 0;
	l->mbps = speed[(physr >> PHYSR_SPEED_SHIFT) & 3];
	l->full = (physr & PHYSR_DUPLEX) != 0;
	if (l->mbps == 0)
		l->up = 0;
	return l->mbps != 0;
}

uint16_t rtl_delay_reg(uint16_t old, enum rgmii_delay mode)
{
	uint16_t v = old & (uint16_t)~(RTL_DLY_FORCE | RTL_DLY_TX | RTL_DLY_RX);
	switch (mode) {
	case DLY_NONE: v |= RTL_DLY_FORCE; break;
	case DLY_TX:   v |= RTL_DLY_FORCE | RTL_DLY_TX; break;
	case DLY_RX:   v |= RTL_DLY_FORCE | RTL_DLY_RX; break;
	case DLY_BOTH: v |= RTL_DLY_FORCE | RTL_DLY_TX | RTL_DLY_RX; break;
	default:       break;     /* strap: force bit clear, bits 12/11 cleared too */
	}
	return v;
}

enum rgmii_delay rtl_delay_mode(uint16_t reg)
{
	if (!(reg & RTL_DLY_FORCE))
		return DLY_STRAP;
	switch (reg & (RTL_DLY_TX | RTL_DLY_RX)) {
	case RTL_DLY_TX: return DLY_TX;
	case RTL_DLY_RX: return DLY_RX;
	case RTL_DLY_TX | RTL_DLY_RX: return DLY_BOTH;
	default: return DLY_NONE;
	}
}

static const char *const dly_names[DLY_N] = { "strap", "none", "tx", "rx", "both" };

const char *rgmii_delay_name(enum rgmii_delay mode)
{
	return (unsigned)mode < DLY_N ? dly_names[mode] : "?";
}

int rgmii_delay_parse(const char *w, unsigned len)
{
	for (int i = 0; i < DLY_N; i++) {
		const char *n = dly_names[i];
		unsigned k = 0;
		while (k < len && n[k] && n[k] == w[k])
			k++;
		if (k == len && n[k] == 0)
			return i;
	}
	return -1;
}
