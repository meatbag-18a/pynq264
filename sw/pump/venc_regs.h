/* PL H.264 encoder register map, M_AXI_GP0 (Phase 7). DRAFT: docs/encoder-interface.md is
 * the proposal the PL side will implement (or change, together with this file). Single-beat
 * 32-bit accesses only; never before ps7_init + bitstream + post_config. */
#ifndef PUMP_VENC_REGS_H
#define PUMP_VENC_REGS_H

#define ENC_BASE            0x43C10000u

#define ENC_MAGIC           0x00u   /* RO 0x56454E43 "VENC" */
#define ENC_VERSION         0x04u   /* RO [15:0] interface version, [23:16] log2 index depth */
#define ENC_CTRL            0x08u   /* RW */
#define ENC_STATUS          0x0Cu   /* RO */
#define ENC_RING_BASE       0x10u   /* RW byte address, 4 KiB aligned */
#define ENC_RING_SIZE       0x14u   /* RW bytes, power of two, >= 1 MiB */
#define ENC_RD_PTR          0x18u   /* RW bytes released by the PS (free-running, [2:0] = 0) */
#define ENC_WR_PTR          0x1Cu   /* RO end of the last committed frame */
#define ENC_NEXT            0x20u   /* RW [5:0] QP of the next frame, [8] force IDR */
#define ENC_IDR_INTERVAL    0x24u   /* RW [15:0] */
#define ENC_SIZE            0x28u   /* RO [15:0] width, [31:16] height (displayed) */
#define ENC_WD_LIMIT        0x2Cu   /* RW core watchdog, cycles without MB progress */
#define ENC_IDX_OFFSET      0x30u   /* RO head entry: ring offset of the NAL (8-aligned) */
#define ENC_IDX_LEN         0x34u   /* RO head entry: NAL bytes incl. start code */
#define ENC_IDX_PTS_LO      0x38u   /* RO head entry: PTS[31:0] */
#define ENC_IDX_INFO        0x3Cu   /* RO head entry: ENC_INFO_* */
#define ENC_IDX_ID          0x40u   /* RO head entry: [15:0] idr_pic_id, [31] valid */
#define ENC_IDX_BITS        0x44u   /* RO head entry: slice bits */
#define ENC_IDX_CYCLES      0x48u   /* RO head entry: cycles start..done */
#define ENC_IDX_MBCYC       0x4Cu   /* RO head entry: [15:0] max cycles of one MB */
#define ENC_IDX_COUNTS      0x50u   /* RO head entry: [15:0] intra MBs, [31:16] skip MBs */
#define ENC_IDX_POP         0x54u   /* WO any value: drop the head entry */
#define ENC_FRAMES          0x58u
#define ENC_DROP_IN         0x5Cu
#define ENC_ABORTS          0x60u
#define ENC_AXI_ERR         0x64u
#define ENC_FILL            0x68u
#define ENC_PTS_LO          0x6Cu
#define ENC_PTS_HI          0x70u

#define ENC_MAGIC_VAL       0x56454E43u
#define ENC_IF_VERSION      1u

#define ENC_CTRL_EN         (1u << 0)
#define ENC_CTRL_IRQ_EN     (1u << 1)
#define ENC_CTRL_RESET      (1u << 8)
#define ENC_CTRL_CACHE(x)   ((uint32_t)(x) << 16)

#define ENC_ST_ACTIVE       (1u << 0)
#define ENC_ST_RST_BUSY     (1u << 1)
#define ENC_ST_AXI_ERR      (1u << 2)
#define ENC_ST_BUSY         (1u << 4)   /* a frame is being encoded (QP latched) */
#define ENC_ST_RING_WAIT    (1u << 5)
#define ENC_ST_ENTRIES(s)   ((s) >> 16)

#define ENC_NEXT_FORCE_IDR  (1u << 8)

#define ENC_INFO_PTS32(i)   ((i) & 1u)
#define ENC_INFO_IDR        (1u << 1)
#define ENC_INFO_ERR        (1u << 2)
#define ENC_INFO_AXI_ERR    (1u << 3)
#define ENC_INFO_QP(i)      (((i) >> 8) & 0x3Fu)
#define ENC_INFO_FNUM(i)    (((i) >> 16) & 0xFu)
#define ENC_INFO_DROPPED(i) ((i) >> 24)
#define ENC_ID_VALID        (1u << 31)

#endif
