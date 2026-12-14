/* PL capture engine (rtl/ps7/cap_audio.v) register map, M_AXI_GP0. Owned by the PL side (F1);
 * full description: docs/capture-interface.md.
 *
 * All registers are 32-bit, single-beat (volatile uint32_t loads/stores; no LDM/STM, no
 * 64-bit accesses). The block aliases every 256 bytes inside 0x43C00000-0x43C00FFF.
 * Never touch the PL bus before ps7_init + the bitstream + post_config (level shifters on,
 * FPGA resets released): an access to a dead PL hangs the interconnect.
 *
 * Ring: the PL writes the audio FIFO's 64-bit words (block header, then its samples) as a
 * little-endian byte stream into DDR at RING_BASE, wrapping at RING_SIZE. Pointers are
 * free-running byte counts (mod 2^32); ring offset = count & (RING_SIZE - 1).
 * Index: one entry per completed block, pushed only after all its data is in DDR (B
 * responses received). Read the head (IDX_OFFSET..IDX_HDR_HI, no side effects), then write
 * IDX_POP. Release data in order by writing RD_PTR += 8 * length.
 * The ring is written by the PL behind the CPU caches: invalidate (or map non-cacheable)
 * before reading a block.
 */
#ifndef PUMP_CAPTURE_REGS_H
#define PUMP_CAPTURE_REGS_H

#define CAP_BASE            0x43C00000u     /* GP0; Gate A's ps7_regs stay at 0x40000000 */

#define CAP_MAGIC           0x00u   /* RO 0x56434150 "VCAP" */
#define CAP_VERSION         0x04u   /* RO [15:0] interface version, [23:16] log2 index depth */
#define CAP_CTRL            0x08u   /* RW */
#define CAP_STATUS          0x0Cu   /* RO */
#define CAP_RING_BASE       0x10u   /* RW byte address, 4 KiB aligned ([11:0] read 0) */
#define CAP_RING_SIZE       0x14u   /* RW bytes, power of two, 4 KiB .. 1 GiB */
#define CAP_RD_PTR          0x18u   /* RW bytes released by the PS (free-running, [2:0] = 0) */
#define CAP_WR_PTR          0x1Cu   /* RO end of the last committed block (free-running) */
#define CAP_IDX_OFFSET      0x20u   /* RO head entry: ring byte offset of its header word */
#define CAP_IDX_INFO        0x24u   /* RO head entry: see CAP_INFO_* */
#define CAP_IDX_HDR_LO      0x28u   /* RO head entry: header word [31:0]  = PTS[31:0] */
#define CAP_IDX_HDR_HI      0x2Cu   /* RO head entry: header word [63:32], see CAP_HDR_* */
#define CAP_IDX_POP         0x30u   /* WO any value: drop the head entry (ignored if empty) */
#define CAP_DROP_RING       0x34u   /* RO blocks dropped: ring full (unreleased data) */
#define CAP_DROP_IDX        0x38u   /* RO blocks dropped: index FIFO full */
#define CAP_SKIP_WORDS      0x3Cu   /* RO words skipped outside a block (no header yet, oversize) */
#define CAP_BLOCKS          0x40u   /* RO blocks committed (index entries pushed) */
#define CAP_AXI_ERR         0x44u   /* RO HP0 write responses that were not OKAY */
#define CAP_FILL            0x48u   /* RO bytes allocated in the ring and not yet released */
#define CAP_IN_WORDS        0x4Cu   /* RO stream words taken from the audio FIFO */
#define CAP_PTS_LO          0x50u   /* RO current 90 kHz PTS [31:0]; the read latches bit 32 */
#define CAP_PTS_HI          0x54u   /* RO [0] PTS bit 32 as of the last PTS_LO read */
/* Bring-up status of the HDMI side (mode A build: hdmi_rx_board STATUS_GP0 = 1; all four
 * read 0 otherwise). Each bit is synchronised on its own: read twice while a field changes. */
#define CAP_HDMI_ST         0x58u   /* RO see CAP_HST_*; any write clears CAP_HST_ERR_STICKY */
#define CAP_HDMI_MODE       0x5Cu   /* RO [12:0] active width, [27:16] active height */
#define CAP_HDMI_TOTAL      0x60u   /* RO [12:0] total width, [27:16] total height */
#define CAP_HDMI_CLK        0x64u   /* RO [17:0] TMDS clock, kHz */

/* CTRL. Defaults after reset: 0x00030000 (disabled, AWCACHE 3, AWPROT 0). */
#define CAP_CTRL_EN         (1u << 0)   /* capture enable */
#define CAP_CTRL_IRQ_EN     (1u << 1)   /* IRQF2P[0] (GIC ID 61, level) while the index is non-empty */
#define CAP_CTRL_RESET      (1u << 8)   /* write 1: soft reset (reads back 1 while it waits) */
#define CAP_CTRL_AWCACHE(x) (((x) & 0xFu) << 16)    /* HP0 AWCACHE, default 3 */
#define CAP_CTRL_AWPROT(x)  (((x) & 0x5u) << 20)    /* HP0 AWPROT; bit 1 (non-secure) forced 0 */

/* STATUS */
#define CAP_ST_ACTIVE       (1u << 0)   /* enabled and not in reset */
#define CAP_ST_RST_BUSY     (1u << 1)   /* soft reset waiting for outstanding HP0 writes */
#define CAP_ST_AXI_ERR      (1u << 2)   /* sticky: a write response was not OKAY */
#define CAP_ST_IRQ          (1u << 3)   /* interrupt line (IRQ_EN && entries) */
#define CAP_ST_COUNT(s)     ((s) >> 16) /* index entries waiting (head included) */

/* HDMI_ST (rtl/hdmi/hdmi_gp0_status.v) */
#define CAP_HST_CLS_VALID   (1u << 0)   /* RX clock class measured */
#define CAP_HST_RX_LOCKED   (1u << 1)   /* RX MMCM locked */
#define CAP_HST_IDELAY_RDY  (1u << 2)
#define CAP_HST_DESKEW      (1u << 3)   /* lanes deskewed: symbols valid, repeater on */
#define CAP_HST_HDMI        (1u << 4)   /* data islands seen (HDMI, not DVI) */
#define CAP_HST_SINK_HPD    (1u << 5)   /* HDMI OUT hot-plug level */
#define CAP_HST_SRC_HPD     (1u << 6)   /* HPD driven to the source */
#define CAP_HST_INTERLACED  (1u << 7)
#define CAP_HST_LANES(s)    (((s) >> 8) & 7u)       /* lane alignment locked, per lane */
#define CAP_HST_VPOL        (1u << 11)
#define CAP_HST_HPOL        (1u << 12)
#define CAP_HST_CLASS(s)    (((s) >> 13) & 3u)      /* RX clock class */
#define CAP_HST_DRP_ERR     (1u << 15)
#define CAP_HST_ERR_LAST    (1u << 16)  /* invalid TMDS symbols in the last full second */
#define CAP_HST_ERR_STICKY  (1u << 17)  /* an invalid symbol since the last clear */
#define CAP_HST_CORE_LOCKED (1u << 18)  /* sysclk MMCM (200 MHz, encoder clock) locked */
#define CAP_HST_LAYOUT(s)   ((s) >> 24)             /* 1; 0 = the design has no status words */

/* IDX_INFO */
#define CAP_INFO_LEN(i)     ((i) & 0xFFFFu)         /* 64-bit words incl. the header */
#define CAP_INFO_DROPPED(i) (((i) >> 16) & 0xFFu)   /* blocks dropped by the PL before this one (sat. 255) */
#define CAP_INFO_DISC       (1u << 24)  /* blocks dropped/words skipped/restart before this block */
#define CAP_INFO_ERR        (1u << 25)  /* a write of this block got an error response */
#define CAP_INFO_VALID      (1u << 31)  /* an entry is present (else the fields are stale) */

/* IDX_HDR_HI = audio block header [63:32] (rtl/hdmi/aud_fifo.v) */
#define CAP_HDR_PTS32(h)    ((h) & 1u)              /* PTS bit 32 */
#define CAP_HDR_FS(h)       (((h) >> 1) & 7u)       /* CEA-861 SF code of all samples */
#define CAP_HDR_B           (1u << 5)   /* first sample carries the IEC 60958 B flag */
#define CAP_HDR_DISC        (1u << 6)   /* audio FIFO: samples dropped / RX reset before block */
#define CAP_HDR_DROPPED(h)  (((h) >> 8) & 0xFFFFu)  /* samples dropped by the audio FIFO (sat.) */
#define CAP_HDR_SEQ(h)      (((h) >> 24) & 0x7Fu)   /* block sequence number (wraps) */
#define CAP_HDR_IS_HDR      (1u << 31)

/* Sample word in the ring (64-bit, little-endian): [23:0] L, [47:24] R, [58:48] flags
 * (hdmi_island_dec aud_flags: [0] B, [1] V L, [2] U L, [3] C L, [4] parity error L,
 * [5] V R, [6] U R, [7] C R, [8] parity error R, [9] flat, [10] uncorrectable ECC), [63] 0. */
#define CAP_SMP_FLAGS(w64)  ((unsigned)((w64) >> 48) & 0x7FFu)

#define CAP_MAGIC_VAL       0x56434150u
#define CAP_IF_VERSION      1u
#define CAP_RING_BASE_DEF   0x0A000000u
#define CAP_RING_SIZE_DEF   0x00100000u
#define CAP_IRQ_ID          61u         /* IRQF2P[0] */

/* Probe top only (ps7_hp0_probe_top): HP0 owner select and the synthetic audio source
 * (rtl/ps7/hp0_probe.v), at 0x43C01000. Absent in the HDMI capture top. */
#define HP0P_BASE           0x43C01000u
#define HP0P_MAGIC          0x00u       /* RO 0x48503050 "HP0P" */
#define HP0P_CTRL           0x04u       /* [1] HP0 to the capture engine, [2] source on, [7:4] AWCACHE */
#define HP0P_TS_RATE        0x28u       /* clocks (FCLK0) per word: HP0P_TS_RATE_48K = 48 kHz words */
#define HP0P_TS_RATE_48K    ((FCLK0_HZ + 24000u) / 48000u)   /* 1894 at 90.91 MHz (FCLK0_HZ: clk.h) */
#define HP0P_TS_BLK         0x2Cu       /* [7:0] samples per block, [31:16] PTS step */
#define HP0P_TS_WORDS       0x30u
#define HP0P_CTRL_CAP       (1u << 1)
#define HP0P_CTRL_SRC       (1u << 2)
#define HP0P_MAGIC_VAL      0x48503050u

#endif
