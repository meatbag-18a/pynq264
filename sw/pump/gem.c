/* GEM0 driver, polled. Register map: UG585 appendix B.18 (gem); statistics offsets as in
 * Linux's macb.h. Descriptor format and ring rules: ring.h; memory: netmem.h. */
#include "gem.h"
#include "cache.h"
#include "clk.h"
#include "netmem.h"
#include "ring.h"
#include "util.h"
#include "zynq.h"

#define GEM0_BASE       0xE000B000u
#define G(off)          REG(GEM0_BASE + (off))

#define NET_CTRL        0x000
#define NET_CFG         0x004
#define NET_STATUS      0x008
#define DMA_CFG         0x010
#define TX_STATUS       0x014
#define RX_QBAR         0x018
#define TX_QBAR         0x01C
#define RX_STATUS       0x020
#define INTR_STATUS     0x024
#define INTR_DIS        0x02C
#define PHY_MAINT       0x034
#define HASH_BOT        0x080
#define HASH_TOP        0x084
#define SPEC1_BOT       0x088
#define SPEC1_TOP       0x08C

#define NC_RXEN         (1u << 2)
#define NC_TXEN         (1u << 3)
#define NC_MDEN         (1u << 4)
#define NC_CLRSTAT      (1u << 5)
#define NC_TSTART       (1u << 9)

#define CFG_SPEED100    (1u << 0)
#define CFG_FD          (1u << 1)
#define CFG_RX1536      (1u << 8)
#define CFG_GIGE        (1u << 10)
#define CFG_FCS_REMOVE  (1u << 17)
#define CFG_MDC_SHIFT   18
#define CFG_RX_CSUM     (1u << 24)

#define DMA_BURST16     0x10u
#define DMA_RXPBUF_8K   (3u << 8)
#define DMA_TXPBUF_4K   (1u << 10)
#define DMA_TX_CSUM     (1u << 11)
#define DMA_RXBUF(sz)   (((sz) / 64u) << 16)
#define DMA_DISC_NO_BUF (1u << 24)

#define NS_MDIO_IDLE    (1u << 2)
#define TSR_TGO         (1u << 3)

/* SLCR */
#define GEM0_RCLK_CTRL  (SLCR_BASE + 0x138)
#define GEM0_CLK_CTRL   (SLCR_BASE + 0x140)
#define GEM_RST_CTRL    (SLCR_BASE + 0x214)

struct gem_counters gem_c;

static struct gem_desc *const rxd = (struct gem_desc *)RX_DESC_BASE;
static struct gem_desc *const txd = (struct gem_desc *)TX_DESC_BASE;
static uint32_t rx_next;                    /* free-running RX consumer */
static uint32_t tx_head, tx_tail;           /* free-running producer / consumer */
static uint8_t tx_ndesc[TX_RING_N];         /* descriptors in the frame starting at a slot */
static uint32_t ncr;                        /* net_ctrl shadow */
static int rx_in_frame;                     /* inside a multi-buffer frame (dropped) */

static inline uint8_t *tx_buf(uint32_t slot) { return (uint8_t *)(TX_BUF_BASE + slot * TX_BUF_SIZE); }
static inline uint32_t rx_buf(uint32_t slot) { return RX_BUF_BASE + slot * RX_BUF_SIZE; }

uint32_t gem_reg(uint32_t off) { return G(off); }

void gem_init(const uint8_t mac[6], uint32_t mdc_code)
{
	/* Peripheral reset of GEM0 (CPU_1x, RX and ref clock domains): stops any DMA a
	 * previous run left going. Not the SLCR soft reset (docs/board/pynq-z1.md). */
	REG(SLCR_UNLOCK) = SLCR_UNLOCK_KEY;
	REG(GEM0_RCLK_CTRL) = 1;                    /* RX clock from MIO (RGMII RXC), on */
	REG(GEM_RST_CTRL) = 0x51;                   /* GEM0_REF_RST | GEM0_RX_RST | GEM0_CPU1X_RST */
	dsb();
	for (volatile int i = 0; i < 1000; i++)
		;
	REG(GEM_RST_CTRL) = 0;
	REG(SLCR_LOCK) = SLCR_LOCK_KEY;
	dsb();

	G(NET_CTRL) = 0;
	G(NET_CTRL) = NC_CLRSTAT;
	G(TX_STATUS) = 0xFFu;
	G(RX_STATUS) = 0x0Fu;
	G(INTR_DIS) = 0x07FFFFFFu;                  /* polled: no interrupts */
	(void)G(INTR_STATUS);
	G(HASH_BOT) = 0;
	G(HASH_TOP) = 0;

	G(NET_CFG) = CFG_FD | CFG_GIGE | CFG_RX1536 | CFG_FCS_REMOVE | CFG_RX_CSUM |
	             (mdc_code & 7u) << CFG_MDC_SHIFT;          /* 32-bit AHB (DBW 00) */
	G(SPEC1_BOT) = (uint32_t)mac[0] | (uint32_t)mac[1] << 8 | (uint32_t)mac[2] << 16 |
	               (uint32_t)mac[3] << 24;
	G(SPEC1_TOP) = (uint32_t)mac[4] | (uint32_t)mac[5] << 8;   /* writing top enables it */

	G(DMA_CFG) = DMA_RXBUF(RX_BUF_SIZE) | DMA_DISC_NO_BUF | DMA_TX_CSUM | DMA_TXPBUF_4K |
	             DMA_RXPBUF_8K | DMA_BURST16;

	/* RX ring: every buffer owned by the GEM; RX buffers are never written by the CPU, so
	 * one clean+invalidate leaves no dirty line that could be evicted over DMA data. */
	dcache_flush_range(RX_BUF_BASE, RX_RING_N * RX_BUF_SIZE);
	for (uint32_t i = 0; i < RX_RING_N; i++) {
		rxd[i].ctrl = 0;
		rxd[i].addr = rxd_addr(rx_buf(i), ring_is_last(i, RX_RING_N));
	}
	/* TX ring: all used (= software's) */
	for (uint32_t i = 0; i < TX_RING_N; i++) {
		txd[i].addr = 0;
		txd[i].ctrl = TXD_USED | (ring_is_last(i, TX_RING_N) ? TXD_WRAP : 0);
		tx_ndesc[i] = 0;
	}
	rx_next = tx_head = tx_tail = 0;
	rx_in_frame = 0;
	dsb();
	G(RX_QBAR) = RX_DESC_BASE;
	G(TX_QBAR) = TX_DESC_BASE;

	ncr = NC_MDEN | NC_RXEN | NC_TXEN;
	G(NET_CTRL) = ncr;
}

uint32_t gem_set_speed(int mbps, int full, uint32_t io_pll_hz)
{
	uint32_t target = mbps == 1000 ? 125000000u : mbps == 100 ? 25000000u : 2500000u;
	uint32_t d0 = 8, d1 = 1;
	uint32_t hz = clk_gem_divisors(io_pll_hz, target, &d0, &d1);
	REG(SLCR_UNLOCK) = SLCR_UNLOCK_KEY;
	REG(GEM0_CLK_CTRL) = d1 << 20 | d0 << 8 | 1u;    /* SRCSEL 0 = IO PLL, CLKACT */
	REG(SLCR_LOCK) = SLCR_LOCK_KEY;

	uint32_t cfg = G(NET_CFG) & ~(CFG_SPEED100 | CFG_GIGE | CFG_FD);
	if (mbps == 1000)
		cfg |= CFG_GIGE;
	else if (mbps == 100)
		cfg |= CFG_SPEED100;
	if (full)
		cfg |= CFG_FD;
	G(NET_CFG) = cfg;
	return hz;
}

void gem_set_tx_csum(int on)
{
	/* only while nothing is queued: the packet buffer mode must not change mid-frame */
	for (uint32_t i = 0; i < 1000000u && gem_tx_pending(); i++)
		gem_tx_reclaim();
	uint32_t v = G(DMA_CFG);
	G(DMA_CFG) = on ? v | DMA_TX_CSUM : v & ~DMA_TX_CSUM;
}

int gem_tx_csum(void) { return (G(DMA_CFG) & DMA_TX_CSUM) != 0; }

/* ---- MDIO ---- */

static int mdio_wait(void)
{
	for (uint32_t i = 0; i < 100000u; i++)
		if (G(NET_STATUS) & NS_MDIO_IDLE)
			return 0;
	return -1;
}

int gem_mdio_read(unsigned phy, unsigned reg)
{
	if (mdio_wait())
		return -1;
	G(PHY_MAINT) = 1u << 30 | 2u << 28 | (phy & 31u) << 23 | (reg & 31u) << 18 | 2u << 16;
	if (mdio_wait())
		return -1;
	return (int)(G(PHY_MAINT) & 0xFFFF);
}

int gem_mdio_write(unsigned phy, unsigned reg, uint16_t val)
{
	if (mdio_wait())
		return -1;
	G(PHY_MAINT) = 1u << 30 | 1u << 28 | (phy & 31u) << 23 | (reg & 31u) << 18 | 2u << 16 | val;
	return mdio_wait();
}

/* ---- RX ---- */

static void rx_return(uint32_t slot)
{
	rxd[slot].ctrl = 0;
	dmb();
	rxd[slot].addr = rxd_addr(rx_buf(slot), ring_is_last(slot, RX_RING_N));   /* OWN = 0 */
}

int gem_rx_poll(gem_rx_fn fn, void *ctx, int budget)
{
	int n = 0;
	while (n < budget) {
		uint32_t slot = ring_slot(rx_next, RX_RING_N);
		if (!(rxd[slot].addr & RXD_OWN))
			break;
		dmb();                                  /* status after the ownership bit */
		uint32_t st = rxd[slot].ctrl;
		unsigned len = st & RXD_LEN_MASK;
		if ((st & (RXD_SOF | RXD_EOF)) == (RXD_SOF | RXD_EOF) && !rx_in_frame) {
			uint32_t buf = rx_buf(slot);
			dcache_invalidate_range(buf, len);
			gem_c.rx_frames++;
			gem_c.rx_bytes_lo += len;
			if (((st >> RXD_CSUM_SHIFT) & 3) != 0)
				gem_c.rx_csum_ok++;
			fn(ctx, (const uint8_t *)buf, len);
		} else {
			/* a frame over several buffers can't happen with 1536-byte buffers and
			 * 1536-byte max frames; drop it whole if it does */
			gem_c.rx_multi_buf++;
			rx_in_frame = !(st & RXD_EOF);
		}
		rx_return(slot);
		rx_next++;
		n++;
	}
	return n;
}

/* ---- TX ---- */

unsigned gem_tx_free(void) { return ring_free(tx_head, tx_tail, TX_RING_N); }
unsigned gem_tx_pending(void) { return ring_used(tx_head, tx_tail); }

/* Write a frame's descriptors at tx_head. The first one's USED bit is cleared last, so the
 * GEM (which may be running) never starts a half-written frame. */
static void tx_queue(const struct gem_seg *seg, unsigned nseg)
{
	uint32_t first = ring_slot(tx_head, TX_RING_N);
	for (unsigned k = nseg; k-- > 0;) {
		uint32_t s = ring_slot(tx_head + k, TX_RING_N);
		txd[s].addr = seg[k].addr;
		uint32_t c = txd_ctrl(seg[k].len, k == nseg - 1, ring_is_last(s, TX_RING_N));
		if (k == 0)
			dmb();                          /* the other descriptors first */
		txd[s].ctrl = c;
	}
	tx_ndesc[first] = (uint8_t)nseg;
	tx_head += nseg;
	gem_c.tx_frames++;
}

int gem_tx_copy(const uint8_t *frame, unsigned len)
{
	if (len > TX_BUF_SIZE || gem_tx_free() < 1) {
		gem_c.tx_full++;
		return -1;
	}
	uint32_t slot = ring_slot(tx_head, TX_RING_N);
	uint8_t *b = tx_buf(slot);
	mem_copy(b, frame, len);
	dcache_clean_range((uintptr_t)b, len);
	struct gem_seg s = { (uint32_t)(uintptr_t)b, len };
	tx_queue(&s, 1);
	gem_tx_kick();
	return 0;
}

uint8_t *gem_tx_hdr(unsigned nseg)
{
	if (nseg > GEM_MAX_SEG || gem_tx_free() < 1 + nseg) {
		gem_c.tx_full++;
		return 0;
	}
	return tx_buf(ring_slot(tx_head, TX_RING_N));
}

void gem_tx_commit(unsigned hlen, const struct gem_seg *seg, unsigned nseg)
{
	struct gem_seg all[1 + GEM_MAX_SEG];
	uint8_t *b = tx_buf(ring_slot(tx_head, TX_RING_N));
	dcache_clean_range((uintptr_t)b, hlen);
	all[0].addr = (uint32_t)(uintptr_t)b;
	all[0].len = hlen;
	for (unsigned k = 0; k < nseg; k++)
		all[1 + k] = seg[k];
	tx_queue(all, 1 + nseg);
}

void gem_tx_kick(void)
{
	dsb();                                      /* descriptors + buffers before the kick */
	G(NET_CTRL) = ncr | NC_TSTART;
	gem_c.tx_kicks++;
}

void gem_tx_reclaim(void)
{
	while (tx_tail != tx_head) {
		uint32_t s = ring_slot(tx_tail, TX_RING_N);
		uint32_t c = txd[s].ctrl;
		if (!(c & TXD_USED))
			break;
		dmb();
		unsigned nd = tx_ndesc[s] ? tx_ndesc[s] : 1;
		gem_c.tx_csum_status[(c >> TXD_CSUM_SHIFT) & 7]++;
		if (c & TXD_AHB_ERR) gem_c.tx_err_ahb++;
		if (c & TXD_RETRY_LIM) gem_c.tx_err_retry++;
		if (c & TXD_LATE_COLL) gem_c.tx_err_late++;
		/* the GEM set USED only on the first descriptor: set it on the others */
		for (unsigned k = 0; k < nd; k++) {
			uint32_t t = ring_slot(tx_tail + k, TX_RING_N);
			txd[t].ctrl = TXD_USED | (ring_is_last(t, TX_RING_N) ? TXD_WRAP : 0);
		}
		tx_ndesc[s] = 0;
		tx_tail += nd;
	}
	/* Frames queued but the transmitter idle: a TSTART that arrived while the GEM was
	 * still finishing (it had already read the old USED bit) is ignored. Kick again. */
	if (tx_tail != tx_head && !(G(TX_STATUS) & TSR_TGO)) {
		gem_c.tx_restarts++;
		gem_tx_kick();
	}
}

/* After an AHB error or underrun the transmitter stops and goes back to TX_QBAR (UG585
 * 16.3.8): start the ring over. The frames in flight are lost (counted in gem_c). */
static void tx_recover(void)
{
	G(NET_CTRL) = ncr & ~NC_TXEN;
	for (uint32_t i = 0; i < TX_RING_N; i++) {
		txd[i].addr = 0;
		txd[i].ctrl = TXD_USED | (ring_is_last(i, TX_RING_N) ? TXD_WRAP : 0);
		tx_ndesc[i] = 0;
	}
	tx_head = tx_tail = 0;
	dsb();
	G(TX_QBAR) = TX_DESC_BASE;
	G(NET_CTRL) = ncr;
	gem_c.tx_recoveries++;
}

void gem_stats_poll(void)
{
	uint32_t lo = G(0x100), hi = G(0x104);
	gem_c.hw_tx_octets += (uint64_t)hi << 32 | lo;
	gem_c.hw_tx_frames += G(0x108);
	gem_c.hw_tx_underrun += G(0x134);
	lo = G(0x150);
	hi = G(0x154);
	gem_c.hw_rx_octets += (uint64_t)hi << 32 | lo;
	gem_c.hw_rx_frames += G(0x158);
	gem_c.hw_rx_undersize += G(0x184);
	gem_c.hw_rx_oversize += G(0x188);
	gem_c.hw_rx_jabber += G(0x18C);
	gem_c.hw_rx_fcs += G(0x190);
	gem_c.hw_rx_len += G(0x194);
	gem_c.hw_rx_symbol += G(0x198);
	gem_c.hw_rx_align += G(0x19C);
	gem_c.hw_rx_resource += G(0x1A0);
	gem_c.hw_rx_overrun += G(0x1A4);
	gem_c.hw_rx_ip_csum += G(0x1A8);
	gem_c.hw_rx_udp_csum += G(0x1B0);

	uint32_t rs = G(RX_STATUS);
	if (rs) {
		G(RX_STATUS) = rs;
		if (rs & 1) gem_c.rxsr_buf_na++;
		if (rs & 4) gem_c.rxsr_overrun++;
		if (rs & 8) gem_c.rxsr_hresp++;
	}
	uint32_t ts = G(TX_STATUS);
	uint32_t tclr = ts & ~(TSR_TGO | 1u);       /* keep "used bit read": it's routine */
	if (tclr) {
		G(TX_STATUS) = tclr;
		if (ts & (1u << 4)) gem_c.txsr_ahb++;
		if (ts & (1u << 6)) gem_c.txsr_underrun++;
		if (ts & (1u << 8)) gem_c.txsr_hresp++;
		if (ts & (1u << 4 | 1u << 6 | 1u << 8))
			tx_recover();
	}
}
