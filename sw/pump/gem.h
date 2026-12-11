/* GEM0 (Cadence GEM r1p23, UG585 ch. 16) on MIO 16-27 RGMII: reset, clocks, MAC setup,
 * RX/TX descriptor rings (netmem.h), MDIO, polled operation (no interrupts: see README).
 * TX is scatter-gather: a frame is a header in the slot's own buffer plus up to GEM_MAX_SEG
 * segments pointing straight at DDR, with IP/UDP/TCP checksum offload. */
#ifndef PUMP_GEM_H
#define PUMP_GEM_H
#include <stdint.h>

#define GEM_MAX_SEG 6

struct gem_seg {
	uint32_t addr;     /* DDR address; the caller keeps it clean in DDR (no dirty lines) */
	uint32_t len;
};

struct gem_counters {
	/* software */
	uint32_t rx_frames, rx_bytes_lo, rx_multi_buf, rx_csum_ok;
	uint32_t tx_frames, tx_full, tx_err_ahb, tx_err_retry, tx_err_late, tx_kicks, tx_restarts,
	         tx_recoveries;
	uint32_t tx_csum_status[8];       /* TX descriptor checksum-offload status codes */
	/* hardware statistics registers (clear on read, accumulated here) */
	uint64_t hw_tx_octets, hw_rx_octets;
	uint32_t hw_tx_frames, hw_tx_underrun, hw_rx_frames, hw_rx_fcs, hw_rx_len, hw_rx_symbol,
	         hw_rx_align, hw_rx_resource, hw_rx_overrun, hw_rx_ip_csum, hw_rx_udp_csum,
	         hw_rx_undersize, hw_rx_oversize, hw_rx_jabber;
	/* status register events (write-1-to-clear bits seen) */
	uint32_t rxsr_buf_na, rxsr_overrun, rxsr_hresp, txsr_underrun, txsr_hresp, txsr_ahb;
};

extern struct gem_counters gem_c;

/* Reset GEM0 (SLCR GEM_RST_CTRL), program the MAC, rings, DMA (checksum offload on), MDIO
 * clock (net_cfg code from clk_mdc_div), and enable MDIO + RX + TX. Speed: 1000 until
 * gem_set_speed. */
void gem_init(const uint8_t mac[6], uint32_t mdc_code);
/* Link speed: GEM0_CLK_CTRL divisors for 125/25/2.5 MHz from the IO PLL, net_cfg speed and
 * duplex. Returns the TX clock in Hz. */
uint32_t gem_set_speed(int mbps, int full, uint32_t io_pll_hz);
void gem_set_tx_csum(int on);       /* dma_cfg.TCP/UDP/IP TX checksum offload */
int gem_tx_csum(void);

/* Clause-22 MDIO; return -1 on a timeout */
int gem_mdio_read(unsigned phy, unsigned reg);
int gem_mdio_write(unsigned phy, unsigned reg, uint16_t val);

/* Receive: up to `budget` frames to fn (buffer is only valid during the call). Returns the
 * number of frames handled. */
typedef void (*gem_rx_fn)(void *ctx, const uint8_t *frame, unsigned len);
int gem_rx_poll(gem_rx_fn fn, void *ctx, int budget);

/* Transmit. Free descriptors (one is kept empty, see ring.h). */
unsigned gem_tx_free(void);
/* Copy a whole frame (<= 1536 B) into the next slot and queue it. 0 = queued, -1 = full. */
int gem_tx_copy(const uint8_t *frame, unsigned len);
/* Zero-copy: gem_tx_hdr returns the next slot's buffer (TX_BUF_SIZE bytes) for the caller to
 * build a header in, or NULL if fewer than 1 + nseg descriptors are free. gem_tx_commit then
 * queues the header (hlen bytes, cleaned to DDR here) plus the segments as one frame. */
uint8_t *gem_tx_hdr(unsigned nseg);
void gem_tx_commit(unsigned hlen, const struct gem_seg *seg, unsigned nseg);
/* Start the DMA on what has been queued (once per batch). */
void gem_tx_kick(void);
/* Retire sent frames, count errors, restart a stalled transmitter. */
void gem_tx_reclaim(void);
unsigned gem_tx_pending(void);       /* descriptors queued, not yet retired */

/* Accumulate the hardware statistics and status bits into gem_c (call every ~100 ms or
 * more often: the counters are 32-bit/clear-on-read; also before printing). */
void gem_stats_poll(void);
uint32_t gem_reg(uint32_t off);      /* raw register read, for the `net` dump */

#endif
