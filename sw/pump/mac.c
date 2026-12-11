/* MAC address source (mac.h). The QSPI controller (UG585 ch. 12, appendix B.21 qspi) is used in
 * I/O mode with a manual chip select for two read-only commands, RDID (0x9F) and, on a Spansion
 * S25FL-S only, OTPR (0x4B: 3 address bytes, 8 dummy clocks). Nothing else is ever sent: no
 * write enable, no register write, no erase. The controller's config, linear-mode setting and
 * enable are restored afterwards. 12.5 MHz SCK (200 MHz ref / 16), mode 3. */
#include "mac.h"
#include "util.h"
#include "zynq.h"

#ifndef PUMP_MAC_FIXED
#define PUMP_MAC_FIXED { 0x02, 0x5A, 0x31, 0x00, 0x00, 0x01 }
#endif

#define QSPI_BASE   0xE000D000u
#define Q_CR        (QSPI_BASE + 0x00)
#define Q_SR        (QSPI_BASE + 0x04)
#define Q_IDR       (QSPI_BASE + 0x0C)
#define Q_ER        (QSPI_BASE + 0x14)
#define Q_TXD0      (QSPI_BASE + 0x1C)
#define Q_RXD       (QSPI_BASE + 0x20)
#define Q_LQSPI_CFG (QSPI_BASE + 0xA0)
#define APER_CLK_CTRL  (SLCR_BASE + 0x12C)   /* bit 23 LQSPI_CPU_1XCLKACT */
#define LQSPI_CLK_CTRL (SLCR_BASE + 0x14C)   /* bit 0 CLKACT (ps7_init: IO PLL / 5 = 200 MHz) */

#define CR_IFMODE   (1u << 31)
#define CR_HOLDB_DR (1u << 19)
#define CR_MANCS    (1u << 14)
#define CR_PCS      (1u << 10)    /* 1 = chip select deasserted */
#define CR_FIFO32   (3u << 6)
#define CR_BAUD16   (3u << 3)     /* ref / 16 */
#define CR_CPHA     (1u << 2)
#define CR_CPOL     (1u << 1)
#define CR_MASTER   (1u << 0)
#define SR_RXNEMPTY (1u << 4)
#define SR_TXNFULL  (1u << 2)

static int qspi_word(uint32_t tx, uint32_t *rx)
{
	uint32_t i;
	for (i = 0; i < 100000u && !(REG(Q_SR) & SR_TXNFULL); i++)
		;
	REG(Q_TXD0) = tx;
	for (i = 0; i < 100000u; i++)
		if (REG(Q_SR) & SR_RXNEMPTY) {
			*rx = REG(Q_RXD);
			return 0;
		}
	return -1;
}

/* One chip-select-framed transfer of n bytes (n multiple of 4), LSB byte of each word first. */
static int qspi_xfer(const uint8_t *tx, uint8_t *rx, unsigned n)
{
	int err = 0;
	uint32_t cr = REG(Q_CR);
	REG(Q_CR) = cr & ~CR_PCS;                    /* CS low */
	for (unsigned i = 0; i < n && !err; i += 4) {
		uint32_t w = (uint32_t)tx[i] | (uint32_t)tx[i + 1] << 8 | (uint32_t)tx[i + 2] << 16 |
		             (uint32_t)tx[i + 3] << 24, r = 0;
		err = qspi_word(w, &r);
		for (int k = 0; k < 4; k++)
			rx[i + (unsigned)k] = (uint8_t)(r >> (8 * k));
	}
	for (volatile int d = 0; d < 100; d++)
		;
	REG(Q_CR) = cr | CR_PCS;                     /* CS high */
	return err;
}

static int flash_read(struct mac_info *in)
{
	uint8_t tx[48], rx[48];
	uint32_t cr0 = REG(Q_CR), lq0 = REG(Q_LQSPI_CFG), er0 = REG(Q_ER);
	int err;

	REG(Q_ER) = 0;
	REG(Q_LQSPI_CFG) = lq0 & ~(1u << 31);        /* linear mode off */
	REG(Q_IDR) = 0x7F;
	REG(Q_CR) = CR_IFMODE | CR_HOLDB_DR | CR_MANCS | CR_PCS | CR_FIFO32 | CR_BAUD16 | CR_CPHA |
	            CR_CPOL | CR_MASTER;
	REG(Q_ER) = 1;
	while (REG(Q_SR) & SR_RXNEMPTY)
		(void)REG(Q_RXD);

	mem_set(tx, 0, sizeof tx);
	tx[0] = 0x9F;                                 /* RDID */
	err = qspi_xfer(tx, rx, 4);
	in->jedec[0] = rx[1];
	in->jedec[1] = rx[2];
	in->jedec[2] = rx[3];

	/* Spansion/Cypress S25FL-S (01 20 xx; 0x18 = 128 Mbit, 0x19 = 256 Mbit) */
	if (!err && in->jedec[0] == 0x01 && in->jedec[1] == 0x20) {
		mem_set(tx, 0, sizeof tx);
		tx[0] = 0x4B;                             /* OTPR, address 0x000000 */
		/* 4 command/address bytes, 1 dummy byte, then 0x28 data bytes: 48 bytes in all */
		err = qspi_xfer(tx, rx, 48);
		if (!err) {
			in->otp_read = 1;
			mem_copy(in->otp, rx + 5, sizeof in->otp);
		}
	}

	REG(Q_ER) = 0;
	REG(Q_CR) = cr0;
	REG(Q_LQSPI_CFG) = lq0;
	REG(Q_ER) = er0;
	return err;
}

static int all_same(const uint8_t *p, unsigned n, uint8_t v)
{
	for (unsigned i = 0; i < n; i++)
		if (p[i] != v)
			return 0;
	return 1;
}

enum mac_source board_mac(uint8_t mac[6], struct mac_info *info)
{
	static const uint8_t fixed[6] = PUMP_MAC_FIXED;
	struct mac_info local;
	struct mac_info *in = info ? info : &local;
	mem_set(in, 0, sizeof *in);

	int clocked = (REG(APER_CLK_CTRL) >> 23 & 1) && (REG(LQSPI_CLK_CTRL) & 1);
	if (clocked && flash_read(in) == 0 && in->otp_read) {
		if (mac_valid_unicast(in->otp + 0x20)) {
			mem_copy(mac, in->otp + 0x20, 6);
			return in->source = MAC_OTP;
		}
		if (!all_same(in->otp, 16, 0xFF) && !all_same(in->otp, 16, 0x00)) {
			mac_derive_laa(mac, in->otp, 16);
			return in->source = MAC_FLASH_RANDOM;
		}
	}
	mem_copy(mac, fixed, 6);
	return in->source = MAC_FIXED;
}

const char *mac_source_name(enum mac_source s)
{
	switch (s) {
	case MAC_OTP: return "QSPI flash OTP 0x20 (factory)";
	case MAC_FLASH_RANDOM: return "locally administered, from the QSPI flash's factory random number";
	default: return "locally administered, fixed at build time (PUMP_MAC_FIXED)";
	}
}
