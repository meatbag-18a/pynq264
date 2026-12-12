// h264_coefbuf: the S2 -> S3 join of the intra core (Phase 6b R4 prep,
// docs/h264-core.md section 2 "coefficient buffer" / "MB record FIFO",
// section 5 ownership rules, D5). Not yet built or simulated.
//
// Holds:
//   * the coefficient buffer: 4 MB slots x 128 words x 64 bit (one BRAM36,
//     512 x 64), address {slot[1:0], blk[4:0], row[1:0]} with S2's block
//     numbering (s2_xform co_blk: 0-15 luma4x4BlkIdx, 16-19 Cb AC, 20-23 Cr
//     AC, 24 I16 luma DC, 25/26 Cb/Cr DC) = the layout h264_coef_feed reads.
//     Write port: S2's co_* beats. Read port: h264_coef_feed (cb_rd and
//     cb_raddr registered there; data RD_LAT = 2 cycles later: BRAM read +
//     output register).
//   * the MB-record FIFO (8 entries, LUT/FF): the S1 decision of every MB,
//     pushed when the record goes S1 -> S2 (mi_*), completed here with
//     CBP and TotalCoeff from S2's co_tc, popped by h264_mbwriter (r_*).
//
// MB identity of a co_* beat. co_* carries no MB number, and S2 interleaves
// the blocks of up to three consecutive MBs (two issuing contexts plus the
// deferred DC paths of an older one). But per block index the order is MB
// order (s2_xform: a block slot is owned until its reconstruction, the
// next MB's block of that index is issued after it; the quantiser is in
// order), and every MB sends blocks 0-23, 25 and 26 exactly once, I16 MBs
// also 24. So:
//   * blocks 0-23, 25, 26: a sequence counter per index (gen[b]) names the
//     MB of its next occurrence; +1 at the block's last row;
//   * block 24: the k-th occurrence belongs to the k-th I16 MB; their
//     sequence numbers are queued at push time (i16q), popped at the last
//     row.
// MB sequence numbers are 4 bits (mod 16; at most 8 MBs are live between
// push and slot release). MB s owns slot s mod 4.
//
// Slot ownership (section 5): the writer may write slot s mod 4 only when
// S3 has released MB s - 4 (fcnt = slot_free pulses, owned by this side's
// counter of h264_coef_feed's pulses): co_ready is low for a beat whose MB
// does not own its slot yet. Deadlock-free with 4 slots: the beat at the
// head belongs to MB k + 1 at most, while MBs <= k - 2 are complete on co_*
// (only k - 1 .. k + 1 interleave), so MB k - 3 is complete, its record can
// go to S3, and S3 releases it without needing anything from S2.
//
// Per slot: co_last count (an MB is complete at 26 blocks, 27 for I16),
// TotalCoeff of blocks 0-23, chroma DC nonzero flags. The record at the FIFO
// head is valid when its MB is complete (records leave in MB order even if
// a newer MB completes first). The count is cleared when the record leaves;
// the slot cannot be written again before S3 releases it, later.
//
// CBP (7.4.5): I4x4 and P_L0_16x16 luma bit i = any TotalCoeff of blocks 4i..4i+3; I16
// luma = 15 if any AC TotalCoeff, else 0; chroma = 2 if any chroma AC
// TotalCoeff, else 1 if any chroma DC level, else 0. rec_tc: luma 0-15 (I16:
// AC blocks; s2_quant forces the DC position to 0, so co_tc counts the AC
// levels only), Cb 0-3, Cr 0-3, 5 bits each (h264_mbwriter's layout).
//
// The intra core codes one QP per frame: mb_qp_delta is always 0.
`timescale 1ps / 1ps
module h264_coefbuf (
    input              clk,
    input              rst,
    // MB decisions in MB order (tap of the S1 -> S2 record transfer)
    input              mi_valid,
    output             mi_ready,
    input              mi_i16,
    input      [31:0]  mi_i4modes,  // 2 bits per luma4x4BlkIdx (0 V, 1 H, 2 DC)
    input      [1:0]   mi_i16mode,
    input      [1:0]   mi_cmode,
    // Track P: P_L0_16x16 (mi_i16 = 0), the "MV == P_Skip MV" flag and mvd
    // (S1's record, h264_mbwriter rec_skip / rec_mvdx / rec_mvdy)
    input              mi_inter,
    input              mi_skip,
    input      [11:0]  mi_mvdx,
    input      [11:0]  mi_mvdy,
    // S2 levels (s2_xform co_*)
    input              co_valid,
    output             co_ready,
    input      [63:0]  co_data,
    input      [4:0]   co_blk,
    input      [1:0]   co_row,
    input              co_last,
    input      [4:0]   co_tc,
    // MB records to h264_mbwriter
    output             r_valid,
    input              r_ready,
    output     [1:0]   r_kind,      // 0 I4x4, 1 I16x16, 2 P_L0_16x16
    output     [63:0]  r_i4modes,   // 4 bits per block
    output     [1:0]   r_i16mode,
    output     [1:0]   r_cmode,
    output     [5:0]   r_cbp,
    output     [119:0] r_tc,
    output     [1:0]   r_slot,
    output             r_skip,
    output     [11:0]  r_mvdx,
    output     [11:0]  r_mvdy,
    // coefficient buffer read port (h264_coef_feed)
    input              cb_rd,
    input      [8:0]   cb_raddr,
    output reg [63:0]  cb_rdata,
    input              slot_free,   // h264_coef_feed: S3 released the oldest slot
    // sticky: an impossible condition (a block 24 with no I16 MB queued, a
    // block count beyond the MB's, a beat for an MB not pushed yet)
    output reg         err
);
    // ---------------------------------------------------------------- record FIFO
    reg  [3:0]  iw, ir;             // push / pop sequence numbers
    reg         mi_rdy;             // (iw - ir) != 8, registered (S1's mb_start depends on it)
    // copies of ir (fanout, closure step 3), counting on their own feedback
    // so yosys keeps them: ir_f reads the record fields, ir_t the TotalCoeff
    // store; ir itself the accounting and r_slot
    reg  [3:0]  ir_f, ir_t;
    reg         f_i16 [0:7];
    reg  [31:0] f_modes [0:7];
    reg  [1:0]  f_i16m [0:7], f_cm [0:7];
    reg         f_inter [0:7], f_skip [0:7];
    reg  [11:0] f_mvdx [0:7], f_mvdy [0:7];
    assign mi_ready = mi_rdy;
    wire        push = mi_valid && mi_ready;
    wire        pop = r_valid && r_ready;
    wire [3:0]  iw_n = iw + {3'd0, push}, ir_n = ir + {3'd0, pop};
    always @(posedge clk) begin
        if (push) begin
            f_i16[iw[2:0]] <= mi_i16;
            f_modes[iw[2:0]] <= mi_i4modes;
            f_i16m[iw[2:0]] <= mi_i16mode;
            f_cm[iw[2:0]] <= mi_cmode;
            f_inter[iw[2:0]] <= mi_inter;
            f_skip[iw[2:0]] <= mi_skip;
            f_mvdx[iw[2:0]] <= mi_mvdx;
            f_mvdy[iw[2:0]] <= mi_mvdy;
        end
        if (rst) begin
            iw <= 4'd0;
            ir <= 4'd0;
            ir_f <= 4'd0;
            ir_t <= 4'd0;
            mi_rdy <= 1'b1;
        end else begin
            iw <= iw_n;
            ir <= ir_n;
            ir_f <= ir_f + {3'd0, pop};
            ir_t <= ir_t + {3'd0, pop};
            mi_rdy <= (iw_n - ir_n) != 4'd8;
        end
    end

    // ---------------------------------------------------------------- I16 queue (block 24 owners)
    reg  [3:0]  q16 [0:7];
    reg  [3:0]  qw, qr;
    wire        q_empty = qw == qr;

    // ---------------------------------------------------------------- beat -> MB
    reg  [3:0]  gen [0:26];         // 24 unused
    reg  [3:0]  fcnt;               // slot_free pulses
    wire [3:0]  bseq = (co_blk == 5'd24) ? q16[qr[2:0]] : gen[co_blk];
    wire [3:0]  own = bseq - fcnt;  // < 4: slot owned
    wire        blk_ok = co_blk <= 5'd26 && !(co_blk == 5'd24 && q_empty);
    // qualified by co_valid: with the FIFO empty, co_blk is stale / undefined
    // memory (X in simulation) and must not reach ready
    assign co_ready = co_valid && own[3:2] == 2'b00 && blk_ok;
    wire        co_acc = co_valid && co_ready;
    wire        co_end = co_acc && co_last;
    integer     k;
    always @(posedge clk) begin
        if (push && mi_i16) q16[qw[2:0]] <= iw;
        if (rst) begin
            for (k = 0; k < 27; k = k + 1) gen[k] <= 4'd0;
            qw <= 4'd0;
            qr <= 4'd0;
            fcnt <= 4'd0;
        end else begin
            if (push && mi_i16) qw <= qw + 1'b1;
            if (co_end) begin
                if (co_blk == 5'd24) qr <= qr + 1'b1;
                else gen[co_blk] <= gen[co_blk] + 1'b1;
            end
            if (slot_free) fcnt <= fcnt + 1'b1;
        end
    end

    // ---------------------------------------------------------------- W stage: write + accounting
    reg         w_we, w_end;
    reg  [8:0]  w_addr;
    reg  [63:0] w_data;
    reg  [4:0]  w_tc;
    always @(posedge clk) begin
        w_we <= !rst && co_acc;
        w_end <= !rst && co_end;
        w_addr <= {bseq[1:0], co_blk, co_row};
        w_data <= co_data;
        w_tc <= co_tc;
    end
    wire [1:0]  w_slot = w_addr[8:7];
    wire [4:0]  w_blk = w_addr[6:2];

    // coefficient buffer (BRAM, registered output: h264_coef_feed RD_LAT = 2)
    reg  [63:0] cbm [0:511];
    reg  [63:0] cb_q0;
    always @(posedge clk) begin
        if (w_we) cbm[w_addr] <= w_data;
        if (cb_rd) cb_q0 <= cbm[cb_raddr];
        cb_rdata <= cb_q0;
    end

    reg  [4:0]  cnt [0:3];
    reg  [4:0]  tcs [0:95];         // {slot, blk 0..23}
    reg  [1:0]  dcnz [0:3];         // {Cr, Cb} DC has a level
    wire [1:0]  r_s = ir[1:0];
    wire [6:0]  w_ti = {w_slot, 4'd0} + {1'b0, w_slot, 3'd0} + {2'd0, w_blk};   // slot * 24 + blk
    wire [6:0]  r_t0 = {ir_t[1:0], 4'd0} + {1'b0, ir_t[1:0], 3'd0};
    always @(posedge clk) begin
        if (w_end && w_blk < 5'd24) tcs[w_ti] <= w_tc;
        if (w_end && w_blk == 5'd25) dcnz[w_slot][0] <= w_tc != 5'd0;
        if (w_end && w_blk == 5'd26) dcnz[w_slot][1] <= w_tc != 5'd0;
        if (rst)
            for (k = 0; k < 4; k = k + 1) cnt[k] <= 5'd0;
        else begin
            if (w_end) cnt[w_slot] <= cnt[w_slot] + 1'b1;
            if (pop) cnt[r_s] <= 5'd0;  // never w_slot: that slot is not released yet
        end
    end

    // ---------------------------------------------------------------- record out
    wire        h_i16 = f_i16[ir_f[2:0]];
    wire [4:0]  need = h_i16 ? 5'd27 : 5'd26;
    assign r_valid = (iw != ir) && cnt[r_s] == need;
    reg  [119:0] tcv;
    reg  [63:0]  mv;
    reg  [3:0]   l8;
    reg          lany, cac;
    always @* begin
        for (k = 0; k < 24; k = k + 1) tcv[5 * k +: 5] = tcs[r_t0 + k];
        for (k = 0; k < 16; k = k + 1) mv[4 * k +: 4] = {2'b00, f_modes[ir_f[2:0]][2 * k +: 2]};
        for (k = 0; k < 4; k = k + 1)
            l8[k] = |{tcv[5 * (4 * k) +: 5], tcv[5 * (4 * k + 1) +: 5],
                      tcv[5 * (4 * k + 2) +: 5], tcv[5 * (4 * k + 3) +: 5]};
        lany = |l8;
        cac = |tcv[119:80];
    end
    assign r_kind = f_inter[ir_f[2:0]] ? 2'd2 : h_i16 ? 2'd1 : 2'd0;
    assign r_skip = f_inter[ir_f[2:0]] && f_skip[ir_f[2:0]];
    assign r_mvdx = f_mvdx[ir_f[2:0]];
    assign r_mvdy = f_mvdy[ir_f[2:0]];
    assign r_i4modes = mv;
    assign r_i16mode = f_i16m[ir_f[2:0]];
    assign r_cmode = f_cm[ir_f[2:0]];
    assign r_cbp = {cac ? 2'd2 : (|dcnz[r_s]) ? 2'd1 : 2'd0, h_i16 ? {4{lany}} : l8};
    assign r_tc = tcv;
    assign r_slot = r_s;

    // ---------------------------------------------------------------- impossible conditions
    wire [3:0]  live = bseq - ir;   // the beat's MB relative to the FIFO head
    always @(posedge clk)
        if (rst)
            err <= 1'b0;
        else if ((co_valid && co_blk == 5'd24 && q_empty)
                 || (co_valid && co_blk > 5'd26)
                 || (co_valid && live >= iw - ir)
                 || (w_end && cnt[w_slot] >= 5'd27))
            err <= 1'b1;

`ifdef SIM
    always @(posedge clk)
        if (!rst && co_valid && (live >= iw - ir || (co_blk == 5'd24 && q_empty) || co_blk > 5'd26))
            $display("%0t ps: h264_coefbuf: ERROR: co beat blk %0d for no pushed MB", $time, co_blk);
`endif
endmodule
