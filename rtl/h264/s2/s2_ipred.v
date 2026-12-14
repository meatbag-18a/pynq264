// s2_ipred: S2 intra prediction and wavefront issue scheduler of the mode A
// core (Phase 6b R3, R3b: two issuing MBs, compact plane parameters;
// docs/h264-core.md sections 1, 2, 3.2, 5; D1, D4, D9).
//
// Feeds s2_xform (out_* -> in_*) with one 4-sample row per beat: source
// and prediction, the prediction formed from RECONSTRUCTED neighbours,
// whatever S1 decided. Reconstructed blocks come back on ro_* (s2_xform's
// recon output), update the neighbour edge registers and the context
// store, and leave on rec_* (to the reference store / bench).
//
// Inputs per MB, in MB order (the k-th record goes with the k-th source MB):
//   mb_*  MB record (from S1): position, I16 flag, 16 I4x4 modes (2 bits
//         per luma4x4BlkIdx: 0 V, 1 H, 2 DC), I16 mode (0 V, 1 H, 2 DC,
//         3 plane), chroma mode (0 DC, 1 H, 2 V, 3 plane), QPy;
//   sp_*  source, 96 beats of 4 samples: 64 luma (16 rows x 4, raster),
//         16 Cb (8 x 2), 16 Cr; held in a 4-MB source buffer (BRAM18).
//
// Context store (the neighbour context of the MB row above, spec section 2;
// a 512 x 64 bit BRAM with registered output, CX_LAT cycles read latency):
//   word {mbx, 2'd0} luma x 0..7 of the bottom reconstructed row of MB
//   column mbx, {mbx, 2'd1} luma x 8..15, {mbx, 2'd2} Cb 0..7, {mbx, 2'd3}
//   Cr 0..7; sample i at [8i +: 8]. Written here (byte enables) as the
//   bottom-row blocks are reconstructed; read here at MB setup. The I4x4
//   modes / types of the row above are S1's part of the store (s1_intra).
//   Top-left samples: the last sample of the previous MB's top row, kept
//   from its setup (the store entry is overwritten by then).
//
// MB setup (next MB, before it issues): top row read, then (serial, 19
// cycles) the parameters that depend on the top row only: top sums, plane
// b / b_c and the column terms b(x - 7) / b_c(x - 3), the latter with the
// top row into a per-MB parameter RAM (kpar) read by the picker. The left-dependent
// parameters (left sums, c, a, DC; plane row bases a + c(4y - 7)) are
// computed when the left MB's right column is reconstructed (3 cycles).
//
// Scheduling (D1): two issuing MBs (contexts), the older one first; per
// block ready flags and a priority picker (wavefront rank: anti-diagonal
// x + y, then y; then chroma). I4x4 block (x, y) is ready when (x-1, y) and
// (x, y-1) are reconstructed (x = 0: the left MB's (3, y), tracked by MB
// generation tags); I16 luma and chroma blocks when their MB-level
// parameters are computed (they wait for the left MB's right column) and,
// in H mode, the block to their left in the same MB has been issued (the H
// prediction reads the left MB's column from the shared edge registers,
// which the MB's own right column overwrites). A block is never issued while its
// s2_xform slot is still owned (by the previous MB's block of the same
// index). A block of the newer MB also waits until the older MB has
// issued the blocks of the same index and those whose prediction reads its
// edge registers (right: x + 1; below: y + 1), so the per-index MB order
// (s2_xform's I16 / chroma DC-set input contract) and the shared edge
// registers stay exact. A context retires when all 24 blocks are issued.
//
// Inter MBs (Track P, phase 2; docs/h264-pframes.md "Phase 2"): every
// block is ready at once (no intra dependency, no MB-level parameters);
// the older-MB rules (same block index, edge registers) still apply, since
// the inter MB's recon writes the same edge registers and context store.
// The prediction comes from S1's prediction buffer (rows in the S1 source
// layout: luma rows 0-15, chroma line l in row 16 + l as {Cr, Cb}), read
// one cycle ahead of the P0 stage that uses it; out_inter selects
// s2_xform's inter rounding.
//
// Loop timing: recon transferred on ro_* at edge e -> edge registers and
// ready flags at e; picker + neighbour mux -> P0 at e+1; prediction ->
// out register at e+2; s2_xform accepts at e+3 (3 cycles added to its L).
`timescale 1ps / 1ps
module s2_ipred #(
    parameter CX_LAT = 2            // context store read latency (cycles)
) (
    input             clk,
    input             rst,
    // MB record
    input             mb_valid,
    output            mb_ready,
    input  [6:0]      mb_x,
    input  [6:0]      mb_y,
    input             mb_i16,
    input  [31:0]     mb_i4modes,   // mode of luma4x4BlkIdx b at [2b +: 2]
    input  [1:0]      mb_i16mode,
    input  [1:0]      mb_cmode,
    input  [5:0]      mb_qp,
    // Track P (phase 2): inter MB (P_L0_16x16) with its prediction in slot
    // mb_pslot of S1's prediction buffer (p_mc); mb_i16 is 0 for it
    input             mb_inter,
    input             mb_pslot,
    // source pixels
    input             sp_valid,
    output            sp_ready,
    input  [31:0]     sp_data,
    // context store
    output            cxr_en,
    output [8:0]      cxr_addr,
    input  [63:0]     cxr_data,
    output reg        cxw_en,
    output reg [8:0]  cxw_addr,
    output reg [7:0]  cxw_be,
    output reg [63:0] cxw_data,
    // to s2_xform
    output reg        out_valid,
    input             out_ready,
    output reg [31:0] out_src,
    output reg [31:0] out_pred,
    output reg [4:0]  out_blk,
    output reg [5:0]  out_qp,
    output reg        out_i16,
    output reg        out_inter,
    // from s2_xform
    input             ro_valid,
    output            ro_ready,
    input  [127:0]    ro_data,
    input  [4:0]      ro_blk,
    // reconstruction out
    output            rec_valid,
    input             rec_ready,
    output [127:0]    rec_data,
    output [4:0]      rec_blk,
    output [6:0]      rec_mbx,
    output [6:0]      rec_mby,
    // an MB is completely reconstructed (its bottom row is in the context store
    // from the next cycle's edge on); in MB order
    output reg        mb_done,
    // prediction buffer (p_mc, read latency 1): read every cycle at the
    // row of the block / row the P0 stage holds next; pb_free when an inter
    // MB has read its last row (the slot may be refilled)
    output            pb_rd,
    output            pb_slot,
    output     [4:0]  pb_row,
    input      [127:0] pb_data,
    output reg        pb_free
);

    // ================================================================ constants
    function [1:0] bx_of;           // luma4x4BlkIdx -> x
        input [3:0] b;
        bx_of = {b[2], b[0]};
    endfunction
    function [1:0] by_of;
        input [3:0] b;
        by_of = {b[3], b[1]};
    endfunction
    function [3:0] blk_of;          // (x, y) -> luma4x4BlkIdx
        input [1:0] x, y;
        blk_of = {y[1], x[1], y[0], x[0]};
    endfunction
    function [4:0] rank_blk;        // issue priority rank -> block
        input [4:0] k;
        case (k)
            5'd0: rank_blk = 5'd0;   5'd1: rank_blk = 5'd1;   5'd2: rank_blk = 5'd2;
            5'd3: rank_blk = 5'd4;   5'd4: rank_blk = 5'd3;   5'd5: rank_blk = 5'd8;
            5'd6: rank_blk = 5'd5;   5'd7: rank_blk = 5'd6;   5'd8: rank_blk = 5'd9;
            5'd9: rank_blk = 5'd10;  5'd10: rank_blk = 5'd7;  5'd11: rank_blk = 5'd12;
            5'd12: rank_blk = 5'd11; 5'd13: rank_blk = 5'd13; 5'd14: rank_blk = 5'd14;
            5'd15: rank_blk = 5'd15;
            default: rank_blk = k;  // chroma 16..23
        endcase
    endfunction
    function [7:0] px;              // sample i of a packed row
        input [127:0] v;
        input integer k;
        px = v[8*k +: 8];
    endfunction
    // DC of 4 + 4 / 4 / no samples as one adder: (A + B + 4) >> 3 with A, B
    // the top / left sums (both available), the same sum twice (one), 128
    function [7:0] dc4;
        input [9:0] st, sl;
        input       t, l;
        reg   [10:0] s;
        begin
`ifdef IP_BROKEN_DC
            // deliberately broken: "left only" treated as "both" (wrong availability rule)
            s = ((t || l) ? st : sl) + (l ? sl : st) + 11'd4;
`else
            s = (t ? st : sl) + (l ? sl : st) + 11'd4;
`endif
            dc4 = (t || l) ? s[10:3] : 8'd128;
        end
    endfunction
    localparam [3:0] X3_0 = 4'd5, X3_1 = 4'd7, X3_2 = 4'd13, X3_3 = 4'd15;   // blocks with x = 3, y = 0..3

    // ================================================================ source buffer (4 MBs, BRAM18)
    // registered read (out_src below): yosys maps it to one RAMB18
    (* ram_style = "block" *) reg [31:0] sbuf [0:511];      // {slot, beat}, beat 0..95
    reg  [6:0]  sw_beat;            // writer side
    reg  [2:0]  sw_mb;              // MBs fully written (writer side)
    reg  [2:0]  sr_mb;              // MBs released (reader side)
    assign sp_ready = (sw_mb - sr_mb) != 3'd4;
    wire        sp_acc = sp_valid && sp_ready;
    always @(posedge clk) begin
        if (sp_acc)
            sbuf[{sw_mb[1:0], sw_beat}] <= sp_data;
        if (rst) begin
            sw_beat <= 7'd0;
            sw_mb <= 3'd0;
        end else if (sp_acc) begin
            sw_beat <= sw_beat == 7'd95 ? 7'd0 : sw_beat + 1'b1;
            if (sw_beat == 7'd95)
                sw_mb <= sw_mb + 1'b1;
        end
    end

    // ================================================================ MB setup (next MB)
    localparam S_IDLE = 3'd0, S_HZ = 3'd1, S_RD = 3'd2, S_WT = 3'd3, S_TOP = 3'd4, S_FULL = 3'd5;
    reg  [2:0]  st;
    reg  [6:0]  nx_x, nx_y;
    reg         nx_i16;
    reg  [31:0] nx_modes;
    reg  [1:0]  nx_i16m, nx_cm;
    reg  [5:0]  nx_qp;
    reg         nx_inter, nx_pslot;
    reg  [127:0] nx_top;            // luma top row
    reg  [127:0] nx_ctop;           // {Cr 8, Cb 8}
    reg  [23:0] nx_tl;              // {Cr, Cb, Y} top-left
    reg  [23:0] tl_save;            // last samples of the previous MB's top rows
    reg  [1:0]  rd_k;
    reg  [CX_LAT-1:0] rd_pipe_v;
    reg  [2*CX_LAT-1:0] rd_pipe_k;
    reg  [2:0]  rd_got;
    reg  [4:0]  ns;                 // S_TOP step

    wire        hz_clear;
    wire        nx_load;            // the next MB enters an issuing context
    assign mb_ready = st == S_IDLE;
    wire        mb_acc = mb_valid && mb_ready;
    assign cxr_en   = st == S_RD;
    assign cxr_addr = {nx_x, rd_k};
    wire        rd_ret = rd_pipe_v[CX_LAT-1];
    wire [1:0]  rd_ret_k = rd_pipe_k[2*CX_LAT-1 -: 2];

    always @(posedge clk) begin
        if (rst) begin
            st <= S_IDLE;
            rd_pipe_v <= {CX_LAT{1'b0}};
        end else begin
            rd_pipe_v <= {rd_pipe_v[CX_LAT-2:0], cxr_en};
            case (st)
                S_IDLE:
                    if (mb_acc) begin
                        nx_x <= mb_x; nx_y <= mb_y; nx_i16 <= mb_i16; nx_modes <= mb_i4modes;
                        nx_i16m <= mb_i16mode; nx_cm <= mb_cmode; nx_qp <= mb_qp;
                        nx_inter <= mb_inter; nx_pslot <= mb_pslot;
                        rd_k <= 2'd0;
                        rd_got <= 3'd0;
                        ns <= 5'd0;
                        if (mb_y == 7'd0) begin         // no row above: defined (unused) values
                            nx_top <= 128'd0;
                            nx_ctop <= 128'd0;
                            nx_tl <= 24'd0;
                        end
                        // the MB above may still be in flight (narrow pictures): S_HZ waits for its bottom row
                        st <= mb_y == 7'd0 ? S_TOP : S_HZ;
                    end
                S_HZ:
                    if (hz_clear) st <= S_RD;
                S_RD: begin
                    rd_k <= rd_k + 1'b1;
                    if (rd_k == 2'd3) st <= S_WT;
                end
                S_WT:
                    if (rd_got == 3'd4) begin
                        st <= S_TOP;
                        nx_tl <= tl_save;
                        tl_save <= {nx_ctop[127:120], nx_ctop[63:56], nx_top[127:120]};
                    end
                S_TOP: begin
                    ns <= ns + 1'b1;
                    if (ns == 5'd18) st <= S_FULL;
                end
                S_FULL:
                    if (nx_load) st <= S_IDLE;
                default: st <= S_IDLE;
            endcase
            if (rd_ret) rd_got <= rd_got + 1'b1;
        end
        rd_pipe_k <= {rd_pipe_k[2*CX_LAT-3:0], rd_k};
        if (rd_ret)
            case (rd_ret_k)
                2'd0: nx_top[63:0]    <= cxr_data;
                2'd1: nx_top[127:64]  <= cxr_data;
                2'd2: nx_ctop[63:0]   <= cxr_data;
                2'd3: nx_ctop[127:64] <= cxr_data;
            endcase
    end

    // ---------------------------------------------------------------- top-row parameters (S_TOP, serial)
    // Steps 0..7 (x = 7 - step): top sum, H = sum (x + 1) d(x) as running
    // suffix sums (sh += d; H += sh); chroma the same at steps 4..7
    // (x = 3..0) with the two 4-sample top sums; step 8: the last H += sh;
    // step 9: b = (5H + 32) >> 6, b_c = (34H_c + 32) >> 6; step 10: the
    // row bases -7b, -3b_c and 3b, 3b_c; steps 11..18: one word per step
    // into the per-MB parameter RAM (kpar, below): luma block column j =
    // 0..3 (steps 11..14), then Cb x 0..3, Cb x 4..7, Cr x 0..3, Cr x 4..7
    // (steps 15..18).
    wire [2:0]  nsx = 3'd7 - ns[2:0];
    wire [1:0]  nsc = nsx[1:0];
    reg  [7:0]  tA, tB, tS;
    reg  [7:0]  bA [0:1], bB [0:1], bS [0:1];
    reg  [63:0] ctc;
    reg  [7:0]  ctlc;
    integer c0;
    always @* begin
        tA = px(nx_top, 8 + nsx);
        tB = nsx == 3'd7 ? nx_tl[7:0] : px(nx_top, 6 - nsx);
        tS = nsx == 3'd7 ? px(nx_top, 7) : px(nx_top, 6 - nsx);
        for (c0 = 0; c0 < 2; c0 = c0 + 1) begin
            ctc = c0 ? nx_ctop[127:64] : nx_ctop[63:0];
            ctlc = c0 ? nx_tl[23:16] : nx_tl[15:8];
            bA[c0] = px(ctc, 4 + nsc);
            bB[c0] = nsc == 2'd3 ? ctlc : px(ctc, 2 - nsc);
            bS[c0] = nsc == 2'd3 ? px(ctc, 3) : px(ctc, 2 - nsc);
        end
    end
    reg  [11:0] nx_st;
    reg  [9:0]  nx_cs [0:3];        // chroma top sums [2 comp + half]
    reg  signed [11:0] n_sh;
    reg  signed [15:0] n_H;
    reg  signed [10:0] n_csh [0:1];
    reg  signed [13:0] n_cH [0:1];
    reg  signed [15:0] n_b, n_cb [0:1];
    reg  signed [15:0] n_b3, n_cb3 [0:1];   // 3b, 3b_c
    reg  signed [15:0] n_rb, n_crb [0:1];   // row base of the next word: b(4j - 7), b_c(4h - 3)
    reg  signed [19:0] t5h;
    reg  signed [21:0] t34h;
    // the kpar word of step ns (11..18)
    wire        kw_ch = ns >= 5'd15;                    // steps 15..18: chroma
    wire [1:0]  kw_j = ns[1:0] + 2'd1;                  // step 11..14 -> j 0..3; 15..18 -> {comp, half}
    wire        kw_c = kw_j[1];
    wire [31:0] kw_top = kw_ch ? nx_ctop[32*kw_j +: 32] : nx_top[32*kw_j +: 32];
    wire [9:0]  kw_ts = px(kw_top, 0) + px(kw_top, 1) + px(kw_top, 2) + px(kw_top, 3);
    wire signed [15:0] kw_b = kw_ch ? n_cb[kw_c] : n_b;
    wire signed [15:0] kw_b3 = kw_ch ? n_cb3[kw_c] : n_b3;
    wire signed [15:0] kw_rb = kw_ch ? n_crb[kw_c] : n_rb;
    integer c1;
    always @(posedge clk) begin
        if (mb_acc) begin
            nx_st <= 12'd0; n_sh <= 12'sd0; n_H <= 16'sd0;
            for (c1 = 0; c1 < 2; c1 = c1 + 1) begin
                nx_cs[2*c1] <= 10'd0; nx_cs[2*c1 + 1] <= 10'd0;
                n_csh[c1] <= 11'sd0; n_cH[c1] <= 14'sd0;
            end
        end else if (st == S_TOP) begin
            if (ns < 5'd8) begin
                nx_st <= nx_st + tA + tS;
                n_sh <= n_sh + $signed({4'd0, tA}) - $signed({4'd0, tB});
            end
            if (ns < 5'd9) n_H <= n_H + n_sh;
            if (ns >= 5'd4 && ns < 5'd8)
                for (c1 = 0; c1 < 2; c1 = c1 + 1) begin
                    nx_cs[2*c1 + 1] <= nx_cs[2*c1 + 1] + bA[c1];
                    nx_cs[2*c1] <= nx_cs[2*c1] + bS[c1];
                    n_csh[c1] <= n_csh[c1] + $signed({3'd0, bA[c1]}) - $signed({3'd0, bB[c1]});
                end
            if (ns >= 5'd4 && ns < 5'd9)
                for (c1 = 0; c1 < 2; c1 = c1 + 1) n_cH[c1] <= n_cH[c1] + n_csh[c1];
            if (ns == 5'd9) begin
                t5h = (n_H <<< 2) + n_H + 32;
                n_b <= t5h >>> 6;
                for (c1 = 0; c1 < 2; c1 = c1 + 1) begin
                    t34h = (n_cH[c1] <<< 5) + (n_cH[c1] <<< 1) + 32;
                    n_cb[c1] <= t34h >>> 6;
                end
            end
            if (ns == 5'd10) begin
                n_b3 <= n_b + (n_b <<< 1);
                n_rb <= n_b - (n_b <<< 3);
                for (c1 = 0; c1 < 2; c1 = c1 + 1) begin
                    n_cb3[c1] <= n_cb[c1] + (n_cb[c1] <<< 1);
                    n_crb[c1] <= n_cb[c1] - (n_cb[c1] <<< 2);
                end
            end
            if (ns >= 5'd11 && ns < 5'd15) n_rb <= n_rb + (n_b <<< 2);
            if (ns >= 5'd15) n_crb[kw_c] <= n_crb[kw_c] + (n_cb[kw_c] <<< 2);
        end
    end
    wire nx_full = st == S_FULL;

    // ================================================================ issuing contexts
    // Context k holds MB seq kseq[k]; MBs alternate between the two (k =
    // seq[0]); the head (oldest issuing MB) is context hseq[0].
    reg         kv [0:1];
    reg  [2:0]  kseq [0:1];
    reg  [6:0]  kx [0:1], ky [0:1];
    reg         ki16 [0:1];
    reg  [31:0] kmodes [0:1];
    reg  [1:0]  ki16m [0:1], kcm [0:1];
    reg  [5:0]  kqp [0:1];
    reg         kinter [0:1], kpslot [0:1];
    reg  [23:0] ktl [0:1];
    reg  [11:0] kst [0:1];
    reg  [9:0]  kcs [0:7];          // [4k + 2 comp + half]
    reg  [7:0]  kt15 [0:1], kct7 [0:3];     // [2k + comp]
    reg  [23:0] kiss [0:1];         // blocks issued
    reg  [23:0] kdn [0:1];          // blocks reconstructed
    reg         klpd [0:1], kcpd [0:1];     // luma / chroma MB parameters taken
    reg  [2:0]  hseq;               // seq of the head MB
    reg  [2:0]  lseq;               // seq of the next MB to load
    wire        h = hseq[0], n = ~hseq[0];
    wire        lt = lseq[0];       // context the next MB loads into
    // copies of lt, one per group of context registers it selects (fanout
    // ~1,550 as one net; timing closure step 3). Each toggles with lseq[0]
    // on its own feedback, so yosys cannot merge them: [0] MB record,
    // [1] I4x4 modes, [2] top-row sums / samples, [3] issue state
    reg  [3:0]  ltc;
    reg  [1:0]  lsk;                // lseq[1:0], a copy (counts on its own) for kpar's write address
    wire        k_ret = kv[h] && &kiss[h];
    assign nx_load = nx_full && (!kv[lt] || (k_ret && lt == h));

    reg  [23:0] outs;               // s2_xform slot outstanding (any MB)
    reg  [1:0]  own [0:23];         // generation of the MB that issued the slot
    reg  [6:0]  tab_x [0:3], tab_y [0:3];

    // edge registers: right column (R) and bottom row (B) of each reconstructed block
    reg  [31:0] R [0:23];
    // the eight words read at constant addresses (x = 3 luma column 5, 7, 13, 15; chroma x = 1:
    // 17, 19, 21, 23) also as flip-flops: R then has one read port (m_vleft) and maps to one
    // LUT-RAM instead of three copies for nine ports (area; same contents and timing)
    reg  [31:0] Rc [0:7];
    reg  [31:0] B [0:15];
    reg  [1:0]  lgen [0:3];         // generation of the MB whose (3, y) block wrote R
    reg  [1:0]  cgen [0:3];         // {Cr, Cb} x {y0, y1}: chroma x = 1 blocks

    // ---------------------------------------------------------------- per-MB parameter RAM
    // kpar: 4 MB slots (seq mod 4) x 8 words x 96 bit, word {chroma, j}:
    // luma block column j: [95:64] the top row x 4j..4j+3, [16k +: 16]
    // b(4j + k - 7), [105:96] the sum of the 4 top samples (the I4x4 DC
    // top sum, so P0 adds no sum tree behind kq); chroma {comp, half}: the
    // top row x 4 half..+3 of the component, b_c(4 half + k - 3). Written by the setup of MB lseq (slot
    // lseq mod 4: never one of the two issuing MBs, seq lseq - 1 / - 2), read
    // (registered, 1 cycle) by the picker into P0: kq stands in for the P0
    // registers of the top row and the plane column terms. LUT-RAM (16
    // RAM32M) with kq in flip-flops, not BRAM: the BRAM's clock-to-out and
    // its column position started the worst P0 -> out_pred paths of P&R
    // run 4 (closure step 3)
    (* ram_style = "distributed" *) reg [105:0] kpar [0:31];
    always @(posedge clk)
        if (st == S_TOP && ns >= 5'd11)
            kpar[{lsk, kw_ch, kw_j}] <= {kw_ts, kw_top, kw_rb + kw_b3, kw_rb + (kw_b <<< 1), kw_rb + kw_b, kw_rb};

    // ---------------------------------------------------------------- recon capture
    wire        cap = ro_valid && rec_ready;
    assign ro_ready = rec_ready;
    assign rec_valid = ro_valid;
    assign rec_data = ro_data;
    assign rec_blk = ro_blk;
    wire [1:0]  cap_own = own[ro_blk];
    assign rec_mbx = tab_x[cap_own];
    assign rec_mby = tab_y[cap_own];
    wire        cap_luma = ro_blk < 5'd16;
    wire [1:0]  cap_x = bx_of(ro_blk[3:0]), cap_y = by_of(ro_blk[3:0]);
    wire [1:0]  cap_ci = ro_blk[1:0];               // chroma4x4BlkIdx (16-19 / 20-23)
    wire        cap_cr = ro_blk >= 5'd20;
    wire [31:0] cap_rcol = {ro_data[127:120], ro_data[95:88], ro_data[63:56], ro_data[31:24]};
    wire [31:0] cap_brow = ro_data[127:96];

    integer i1;
    always @(posedge clk) begin
        cxw_en <= 1'b0;
        if (cap) begin
            R[ro_blk] <= cap_rcol;
            case (ro_blk)
                5'd5:  Rc[0] <= cap_rcol;
                5'd7:  Rc[1] <= cap_rcol;
                5'd13: Rc[2] <= cap_rcol;
                5'd15: Rc[3] <= cap_rcol;
                5'd17: Rc[4] <= cap_rcol;
                5'd19: Rc[5] <= cap_rcol;
                5'd21: Rc[6] <= cap_rcol;
                5'd23: Rc[7] <= cap_rcol;
                default: ;
            endcase
            if (cap_luma) begin
                B[ro_blk[3:0]] <= cap_brow;
                if (cap_x == 2'd3) lgen[cap_y] <= cap_own;
                if (cap_y == 2'd3) begin
                    cxw_en <= 1'b1;
                    cxw_addr <= {tab_x[cap_own], 1'b0, cap_x[1]};
                    cxw_be <= cap_x[0] ? 8'hf0 : 8'h0f;
                    cxw_data <= {cap_brow, cap_brow};
                end
            end else begin
                if (cap_ci[0]) cgen[{cap_cr, cap_ci[1]}] <= cap_own;
                if (cap_ci[1]) begin
                    cxw_en <= 1'b1;
                    cxw_addr <= {tab_x[cap_own], 1'b1, cap_cr};
                    cxw_be <= cap_ci[0] ? 8'hf0 : 8'h0f;
                    cxw_data <= {cap_brow, cap_brow};
                end
            end
        end
        if (rst) begin
            cxw_en <= 1'b0;
            for (i1 = 0; i1 < 4; i1 = i1 + 1) begin
                lgen[i1] <= 2'd3;
                cgen[i1] <= 2'd3;
            end
        end
    end

    // MBs in flight (loaded into a context, not yet completely reconstructed),
    // by generation: the setup of an MB reads its context-store column only
    // when no MB in flight in the same column has bottom-row writes pending
    reg  [3:0]  tab_busy;
    reg  [1:0]  done_gen;
    reg         hz_col;
    integer i3;
    always @* begin
        hz_col = 1'b0;
        for (i3 = 0; i3 < 4; i3 = i3 + 1)
            if (tab_busy[i3] && tab_x[i3] == nx_x) hz_col = 1'b1;
    end
    assign hz_clear = !hz_col && !cxw_en && !mb_done;

    // MB completion: 24 reconstructed blocks per generation
    reg  [4:0]  rc [0:3];
    integer i2;
    always @(posedge clk) begin
        mb_done <= 1'b0;
        if (rst)
            for (i2 = 0; i2 < 4; i2 = i2 + 1) rc[i2] <= 5'd0;
        else if (cap) begin
            if (rc[cap_own] == 5'd23) begin
                rc[cap_own] <= 5'd0;
                mb_done <= 1'b1;
                done_gen <= cap_own;
            end else
                rc[cap_own] <= rc[cap_own] + 1'b1;
        end
    end

    // per-context derived flags
    wire [1:0]  k_top_av, k_left_av;
    wire [3:0]  k_gm1v;             // generation of the MB to the left, [2k +: 2]
    wire [1:0]  k_src_ok;
    wire [1:0]  k_lgen_ok, k_cgen_ok;
    genvar gk;
    generate
        for (gk = 0; gk < 2; gk = gk + 1) begin : g_k
            wire [2:0] src_d = sw_mb - kseq[gk];
            assign k_top_av[gk] = ky[gk] != 7'd0;
            assign k_left_av[gk] = kx[gk] != 7'd0;
            assign k_gm1v[2*gk +: 2] = kseq[gk][1:0] - 1'b1;
            assign k_src_ok[gk] = src_d != 3'd0 && src_d != 3'd7;
`ifdef IP_BROKEN_STALE
            // deliberately broken: MB-level parameters do not wait for the left MB's recon
            assign k_lgen_ok[gk] = 1'b1;
            assign k_cgen_ok[gk] = 1'b1;
`else
            assign k_lgen_ok[gk] = !k_left_av[gk] || (lgen[0] == k_gm1v[2*gk +: 2] && lgen[1] == k_gm1v[2*gk +: 2] &&
                                                     lgen[2] == k_gm1v[2*gk +: 2] && lgen[3] == k_gm1v[2*gk +: 2]);
            assign k_cgen_ok[gk] = !k_left_av[gk] || (cgen[0] == k_gm1v[2*gk +: 2] && cgen[1] == k_gm1v[2*gk +: 2] &&
                                                     cgen[2] == k_gm1v[2*gk +: 2] && cgen[3] == k_gm1v[2*gk +: 2]);
`endif
        end
    endgenerate

    // ---------------------------------------------------------------- MB parameters (left-dependent)
    // One luma (I16) and one chroma parameter set, computed for one MB at a
    // time, the head first; the newer MB's only once the head no longer
    // needs them (all its blocks of that kind issued). Luma: DC, plane row
    // bases a + c(4y - 7) + 16 (block rows y) and c; chroma per component:
    // DC per 4x4 block, plane row bases a + c(4y - 3) + 16 and c.
    // v * m for a constant m in -8..8, as shifts and adds
    function signed [19:0] cmul;
        input signed [17:0] v;
        input integer m;
        reg signed [19:0] a, p;
        integer am;
        begin
            a = v;
            am = m < 0 ? -m : m;
            case (am)
                0: p = 20'sd0;
                1: p = a;
                2: p = a <<< 1;
                3: p = (a <<< 1) + a;
                4: p = a <<< 2;
                5: p = (a <<< 2) + a;
                6: p = (a <<< 2) + (a <<< 1);
                7: p = (a <<< 3) - a;
                default: p = a <<< 3;
            endcase
            cmul = m < 0 ? -p : p;
        end
    endfunction
    wire [127:0] lcol = {Rc[3], Rc[2], Rc[1], Rc[0]};   // left column (R[15, 13, 7, 5]), sample y at [8y]
    wire [63:0]  lcol_cb = {Rc[5], Rc[4]}, lcol_cr = {Rc[7], Rc[6]};    // R[19, 17], R[23, 21]

    wire        lp_need_h = kv[h] && ki16[h] && !klpd[h];
    wire        lp_k = lp_need_h ? h : n;
    wire        lp_need = kv[lp_k] && ki16[lp_k] && !klpd[lp_k];
    wire        cp_need_h = kv[h] && !kcpd[h] && !kinter[h];
    wire        cp_k = cp_need_h ? h : n;
    wire        cp_need = kv[cp_k] && !kcpd[cp_k] && !kinter[cp_k];
    reg  [1:0]  lp_st, cp_st;       // 0 idle, 1..2 computing, 3 done
    reg         lp_own, cp_own;     // context of the parameters
    // the head still needs its parameters until all its blocks of the kind are issued
    wire        lp_held = kv[h] && ki16[h] && !(&kiss[h][15:0]);
    wire        cp_held = kv[h] && !kinter[h] && !(&kiss[h][23:16]);
    wire        lp_go = lp_need && lp_st[0] == lp_st[1] && k_lgen_ok[lp_k] && (lp_k == h || !lp_held);
    wire        cp_go = cp_need && cp_st[0] == cp_st[1] && k_cgen_ok[cp_k] && (cp_k == h || !cp_held);
    wire [1:0]  lp_ok = {lp_st == 2'd3 && lp_own == 1'b1 && klpd[1], lp_st == 2'd3 && lp_own == 1'b0 && klpd[0]};
    wire [1:0]  cp_ok = {cp_st == 2'd3 && cp_own == 1'b1 && kcpd[1], cp_st == 2'd3 && cp_own == 1'b0 && kcpd[0]};

    // luma
    reg  [11:0] s_l;
    reg  signed [15:0] v_acc;
    reg  [7:0]  tl_y;
    integer k3;
    always @* begin
        tl_y = ktl[lp_k][7:0];
        s_l = 0; v_acc = 0;
        for (k3 = 0; k3 < 16; k3 = k3 + 1)
            s_l = s_l + px(lcol, k3);
        for (k3 = 0; k3 < 8; k3 = k3 + 1)
            v_acc = v_acc + cmul($signed({8'd0, px(lcol, 8 + k3)})
                    - $signed({8'd0, (k3 == 7) ? tl_y : px(lcol, 6 - k3)}), k3 + 1);
    end
    reg  [11:0] l_st, l_sl;
    reg  signed [15:0] l_V;
    reg  [8:0]  l_a0;
    reg         l_tav, l_lav;
    reg  [7:0]  l_dc;
    reg  signed [15:0] l_c, l_a;
    reg  signed [15:0] l_rb4 [0:3];         // a + c(4y - 7) + 16, block rows y
    reg  [12:0] dcs16;
    reg  signed [19:0] t5v;
    always @(posedge clk) begin
        if (rst)
            lp_st <= 2'd0;
        else if (lp_go)
            lp_st <= 2'd1;
        else if (lp_st == 2'd1 || lp_st == 2'd2)
            lp_st <= lp_st + 1'b1;
        if (lp_go) begin                                    // stage 1: sums
            lp_own <= lp_k;
            l_st <= kst[lp_k]; l_sl <= s_l; l_V <= v_acc;
            l_a0 <= kt15[lp_k] + px(lcol, 15);
            l_tav <= k_top_av[lp_k]; l_lav <= k_left_av[lp_k];
        end
        if (lp_st == 2'd1) begin                            // stage 2: DC, a, c
            dcs16 = (l_tav ? {1'b0, l_st} : {1'b0, l_sl}) + (l_lav ? {1'b0, l_sl} : {1'b0, l_st}) + 13'd16;
            l_dc <= (l_tav || l_lav) ? dcs16[12:5] : 8'd128;
            t5v = (l_V <<< 2) + l_V + 32;
            l_c <= t5v >>> 6;
            l_a <= $signed({3'd0, l_a0, 4'd0}) + 16'sd16;
        end
        if (lp_st == 2'd2) begin                            // stage 3: row bases
            l_rb4[0] <= l_a - (l_c <<< 3) + l_c;
            l_rb4[1] <= l_a - (l_c <<< 1) - l_c;
            l_rb4[2] <= l_a + l_c;
            l_rb4[3] <= l_a + (l_c <<< 2) + l_c;
        end
    end

    // chroma: both components in parallel
    reg  [63:0] cl;
    reg  [7:0]  ctl;
    reg  [9:0]  cls [0:3];          // left sums [2 comp + half]
    reg  signed [15:0] cv [0:1];
    reg  [8:0]  ca0 [0:1];
    integer c5, k5;
    always @* begin
        for (c5 = 0; c5 < 2; c5 = c5 + 1) begin
            cl = c5 ? lcol_cr : lcol_cb;
            ctl = c5 ? ktl[cp_k][23:16] : ktl[cp_k][15:8];
            cls[2*c5] = px(cl, 0) + px(cl, 1) + px(cl, 2) + px(cl, 3);
            cls[2*c5 + 1] = px(cl, 4) + px(cl, 5) + px(cl, 6) + px(cl, 7);
            cv[c5] = 0;
            for (k5 = 0; k5 < 4; k5 = k5 + 1)
                cv[c5] = cv[c5] + cmul($signed({8'd0, px(cl, 4 + k5)})
                        - $signed({8'd0, (k5 == 3) ? ctl : px(cl, 2 - k5)}), k5 + 1);
            ca0[c5] = kct7[{cp_k, c5[0]}] + px(cl, 7);
        end
    end
    reg  [7:0]  c_dc [0:7];         // [comp*4 + blk]
    reg  [9:0]  c_s [0:7];          // [comp*4 + {t0, t1, l0, l1}]
    reg  signed [15:0] c_V [0:1], c_c [0:1], c_a [0:1];
    reg  [8:0]  c_a0 [0:1];
    reg         c_tav, c_lav;
    reg  signed [15:0] c_rb2 [0:3];         // [2 comp + y] a + c(4y - 3) + 16
    reg  signed [21:0] t34v;
    integer c6;
    always @(posedge clk) begin
        if (rst)
            cp_st <= 2'd0;
        else if (cp_go)
            cp_st <= 2'd1;
        else if (cp_st == 2'd1 || cp_st == 2'd2)
            cp_st <= cp_st + 1'b1;
        if (cp_go) begin
            cp_own <= cp_k;
            c_tav <= k_top_av[cp_k]; c_lav <= k_left_av[cp_k];
            for (c6 = 0; c6 < 2; c6 = c6 + 1) begin
                c_s[4*c6] <= kcs[{cp_k, c6[0], 1'b0}]; c_s[4*c6 + 1] <= kcs[{cp_k, c6[0], 1'b1}];
                c_s[4*c6 + 2] <= cls[2*c6]; c_s[4*c6 + 3] <= cls[2*c6 + 1];
                c_V[c6] <= cv[c6]; c_a0[c6] <= ca0[c6];
            end
        end
        if (cp_st == 2'd1)
            for (c6 = 0; c6 < 2; c6 = c6 + 1) begin
                // 8.3.4.1-3: blocks 0 and 3 top + left, 1 top first, 2 left first
                c_dc[4*c6+0] <= dc4(c_s[4*c6+0], c_s[4*c6+2], c_tav, c_lav);
                c_dc[4*c6+1] <= dc4(c_s[4*c6+1], c_s[4*c6+2], c_tav, !c_tav && c_lav);
                c_dc[4*c6+2] <= dc4(c_s[4*c6+0], c_s[4*c6+3], !c_lav && c_tav, c_lav);
                c_dc[4*c6+3] <= dc4(c_s[4*c6+1], c_s[4*c6+3], c_tav, c_lav);
                t34v = (c_V[c6] <<< 5) + (c_V[c6] <<< 1) + 32;
                c_c[c6] <= t34v >>> 6;
                c_a[c6] <= $signed({3'd0, c_a0[c6], 4'd0}) + 16'sd16;
            end
        if (cp_st == 2'd2)
            for (c6 = 0; c6 < 2; c6 = c6 + 1) begin
                c_rb2[2*c6] <= c_a[c6] - (c_c[c6] <<< 1) - c_c[c6];
                c_rb2[2*c6 + 1] <= c_a[c6] + c_c[c6];
            end
    end

    // ---------------------------------------------------------------- ready flags + picker
    reg  [23:0] rdy [0:1];
    reg  [3:0]  bl, bt, br, bd;
    reg  [1:0]  xx, yy;
    reg         o;                  // the other context is older and issuing
    reg         ld;                 // left dependency of an I4x4 block
    integer k7, kk;
    always @* begin
        for (kk = 0; kk < 2; kk = kk + 1) begin
            o = kk[0] == n && kv[h];
            for (k7 = 0; k7 < 16; k7 = k7 + 1) begin
                xx = bx_of(k7); yy = by_of(k7);
                bl = blk_of(xx - 1'b1, yy);
                bt = blk_of(xx, yy - 1'b1);
                br = blk_of(xx + 1'b1, yy);
                bd = blk_of(xx, yy + 1'b1);
`ifdef IP_BROKEN_OVL
                // deliberately broken: an x = 0 block of the newer MB waits only for the
                // older MB's (3, y) to be issued, not reconstructed
                if (xx == 2'd0)
                    ld = !k_left_av[kk] || (o ? kiss[h][blk_of(2'd3, yy)] : lgen[yy] == k_gm1v[2*kk +: 2]);
`else
                if (xx == 2'd0)
                    ld = !k_left_av[kk] || lgen[yy] == k_gm1v[2*kk +: 2];
`endif
`ifdef IP_BROKEN_DEP
                // deliberately broken: ignores the left neighbour inside the MB
                else ld = 1'b1;
`elsif IP_BROKEN_STALE
                else ld = kdn[kk][bl];
`else
                else ld = kdn[kk][bl];
`endif
`ifdef IP_BROKEN_STALE
                if (xx == 2'd0) ld = 1'b1;
`endif
                if (kinter[kk])
                    rdy[kk][k7] = 1'b1;
                else if (ki16[kk])
                    rdy[kk][k7] = lp_ok[kk] && (ki16m[kk] != 2'd1 || xx == 2'd0 || kiss[kk][bl]);
                else
                    rdy[kk][k7] = ld && (yy == 2'd0 || kdn[kk][bt]);
                // the older MB first: the same block, and the blocks reading this one's edges
                if (o)
                    rdy[kk][k7] = rdy[kk][k7] && kiss[h][k7] && (xx == 2'd3 || kiss[h][br])
                                  && (yy == 2'd3 || kiss[h][bd]);
            end
            for (k7 = 16; k7 < 24; k7 = k7 + 1) begin
                rdy[kk][k7] = kinter[kk] || (cp_ok[kk] && (kcm[kk] != 2'd1 || k7 % 2 == 0 || kiss[kk][k7 - 1]));
                if (o) rdy[kk][k7] = rdy[kk][k7] && kiss[h][k7];
            end
            rdy[kk] = rdy[kk] & ~kiss[kk] & ~outs & {24{kv[kk] && k_src_ok[kk]}};
        end
    end
    reg  [4:0]  pick, pk_b [0:1];
    reg         pick_any, pk_any [0:1];
    reg         pk;                 // context of the picked block
    integer k8, k9b;
    always @* begin
        for (k9b = 0; k9b < 2; k9b = k9b + 1) begin
            pk_b[k9b] = 5'd0; pk_any[k9b] = 1'b0;
            for (k8 = 23; k8 >= 0; k8 = k8 - 1)
                if (rdy[k9b][rank_blk(k8)]) begin
                    pk_b[k9b] = rank_blk(k8);
                    pk_any[k9b] = 1'b1;
                end
        end
        pk = pk_any[h] ? h : n;
        pick = pk_b[pk];
        pick_any = pk_any[pk];
    end

    // ---------------------------------------------------------------- P0: picked block, rows 0..3
    reg         p0_v;
    reg  [1:0]  p0_row;
    reg  [4:0]  p0_blk;
    reg  [2:0]  p0_seq;
    reg         p0_last;            // last block of its MB (releases the source slot)
    reg  [5:0]  p0_qp;
    reg         p0_i16;
    reg         p0_inter, p0_pslot;
    reg  [2:0]  p0_mode;            // 0 V, 1 H, 2 DC from vtop/vleft, 3 constant, 4 plane
    reg  [31:0] p0_vtop_r, p0_vleft;
    reg         p0_vk;              // the top row comes from kpar (kq), not from p0_vtop_r
    reg         p0_tav, p0_lav;
    reg  [7:0]  p0_dcv;
    reg  signed [15:0] p0_rowb, p0_c;       // plane: row base of the current row, row step
    // kpar word of the block (top row, plane column terms), read with p0_load
    reg  [105:0] kq;
    wire [31:0] p0_vtop = p0_vk ? kq[95:64] : p0_vtop_r;

    wire        adv = !out_valid || out_ready;
    wire        p0_free = !p0_v || (p0_row == 2'd3 && adv);
    wire        p0_load = p0_free && pick_any;

    // neighbour data of the picked block
    reg  [2:0]  m_mode;
    reg  [31:0] m_vtop, m_vleft;
    reg         m_tav, m_lav;
    reg  [7:0]  m_dcv;
    reg  signed [15:0] m_rb, m_c;
    reg         m_vk;
    reg  [1:0]  px_, py_;
    reg         ccr;
    reg  [1:0]  ci;
    always @* begin
        px_ = bx_of(pick[3:0]); py_ = by_of(pick[3:0]);
        ci = pick[1:0]; ccr = pick >= 5'd20;
        m_tav = 1'b0; m_lav = 1'b0; m_dcv = 8'd0; m_mode = 3'd0;
        m_vtop = 32'd0; m_vleft = 32'd0; m_rb = 16'sd0; m_c = 16'sd0;
        m_vk = 1'b1;
        if (pick < 5'd16) begin
            if (ki16[pk]) begin
                m_vleft = R[blk_of(2'd3, py_)];
                m_dcv = l_dc;
                m_rb = l_rb4[py_];
                m_c = l_c;
                m_mode = ki16m[pk] == 2'd0 ? 3'd0 : ki16m[pk] == 2'd1 ? 3'd1 : ki16m[pk] == 2'd2 ? 3'd3 : 3'd4;
            end else begin
                m_vk = py_ == 2'd0;
                m_vtop = B[blk_of(px_, py_ - 1'b1)];
                m_vleft = R[blk_of(px_ - 1'b1, py_)];
                m_tav = py_ != 2'd0 || k_top_av[pk];
                m_lav = px_ != 2'd0 || k_left_av[pk];
                m_mode = {1'b0, kmodes[pk][2*pick +: 2]};
            end
        end else begin
            m_vleft = R[{2'b10, ccr, ci[1], 1'b1}];
            m_dcv = c_dc[{ccr, ci}];
            m_rb = c_rb2[{ccr, ci[1]}];
            m_c = c_c[ccr];
`ifdef IP_BROKEN_HV
            // deliberately broken: chroma H and V swapped
            m_mode = kcm[pk] == 2'd0 ? 3'd3 : kcm[pk] == 2'd1 ? 3'd0 : kcm[pk] == 2'd2 ? 3'd1 : 3'd4;
`else
            m_mode = kcm[pk] == 2'd0 ? 3'd3 : kcm[pk] == 2'd1 ? 3'd1 : kcm[pk] == 2'd2 ? 3'd0 : 3'd4;
`endif
        end
    end

    // kpar read: the picked block's word, registered (BRAM), in P0 with the block
    wire [4:0]  kp_ra = {kseq[pk][1:0], pick[4], pick[4] ? {pick[2], pick[0]} : px_};
    always @(posedge clk)
        if (p0_load) kq <= kpar[kp_ra];

    // context load / retire and issue bookkeeping
    wire [23:0] pick_oh = 24'd1 << pick;
    integer k10, k11;
    always @(posedge clk) begin
        if (rst) begin
            kv[0] <= 1'b0; kv[1] <= 1'b0;
            hseq <= 3'd0; lseq <= 3'd0;
            ltc <= 4'd0;
            lsk <= 2'd0;
            outs <= 24'd0;
        end else begin
            if (k_ret) begin
                kv[h] <= 1'b0;
                hseq <= hseq + 1'b1;
            end
            if (nx_load) begin
                kv[lt] <= 1'b1;
                lseq <= lseq + 1'b1;
                ltc <= ~ltc;
                lsk <= lsk + 2'd1;
            end
            outs <= (outs | (p0_load ? pick_oh : 24'd0)) & ~(cap ? (24'd1 << ro_blk) : 24'd0);
        end
        for (k10 = 0; k10 < 2; k10 = k10 + 1) begin
            if (nx_load && ltc[3] == k10[0]) begin
                kiss[k10] <= 24'd0;
                kdn[k10] <= 24'd0;
                klpd[k10] <= 1'b0;
                kcpd[k10] <= 1'b0;
            end else begin
                if (p0_load && pk == k10[0]) kiss[k10] <= kiss[k10] | pick_oh;
                if (cap && kv[k10] && cap_own == kseq[k10][1:0]) kdn[k10] <= kdn[k10] | (24'd1 << ro_blk);
                if (lp_go && lp_k == k10[0]) klpd[k10] <= 1'b1;
                if (cp_go && cp_k == k10[0]) kcpd[k10] <= 1'b1;
            end
        end
        if (nx_load) begin
            kseq[ltc[0]] <= lseq;
            kx[ltc[0]] <= nx_x; ky[ltc[0]] <= nx_y; ki16[ltc[0]] <= nx_i16; kmodes[ltc[1]] <= nx_modes;
            ki16m[ltc[0]] <= nx_i16m; kcm[ltc[0]] <= nx_cm; kqp[ltc[0]] <= nx_qp;
            kinter[ltc[0]] <= nx_inter; kpslot[ltc[0]] <= nx_pslot;
            ktl[ltc[2]] <= nx_tl;
            kst[ltc[2]] <= nx_st; kt15[ltc[2]] <= px(nx_top, 15);
            kct7[{ltc[2], 1'b0}] <= px(nx_ctop, 7); kct7[{ltc[2], 1'b1}] <= px(nx_ctop, 15);
            for (k11 = 0; k11 < 4; k11 = k11 + 1) kcs[{ltc[2], k11[1:0]}] <= nx_cs[k11];
            tab_x[lseq[1:0]] <= nx_x;
            tab_y[lseq[1:0]] <= nx_y;
        end
        if (rst)
            tab_busy <= 4'd0;
        else
            tab_busy <= (tab_busy & ~(mb_done ? 4'd1 << done_gen : 4'd0))
                        | (nx_load ? 4'd1 << lseq[1:0] : 4'd0);
        if (p0_load)
            own[pick] <= kseq[pk][1:0];
    end

    always @(posedge clk) begin
        if (rst) begin
            p0_v <= 1'b0;
            p0_row <= 2'd0;
        end else if (p0_free) begin
            p0_v <= pick_any;
            p0_row <= 2'd0;
        end else if (p0_v && adv)
            p0_row <= p0_row + 1'b1;
        if (p0_load) begin
            p0_blk <= pick; p0_seq <= kseq[pk]; p0_qp <= kqp[pk]; p0_i16 <= ki16[pk] && pick < 5'd16;
            p0_inter <= kinter[pk]; p0_pslot <= kpslot[pk];
            p0_last <= (kiss[pk] | pick_oh) == 24'hffffff;
            p0_mode <= m_mode; p0_vtop_r <= m_vtop; p0_vk <= m_vk; p0_vleft <= m_vleft;
            p0_tav <= m_tav; p0_lav <= m_lav; p0_dcv <= m_dcv;
            p0_rowb <= m_rb; p0_c <= m_c;
        end else if (p0_v && adv)
            p0_rowb <= p0_rowb + p0_c;
    end

    // source slot release (reader side): after the last row of an MB's last block
    always @(posedge clk) begin
        if (rst) sr_mb <= 3'd0;
        else if (p0_v && adv && p0_row == 2'd3 && p0_last) sr_mb <= sr_mb + 1'b1;
        pb_free <= !rst && p0_v && adv && p0_row == 2'd3 && p0_last && p0_inter;
    end

    // prediction-buffer read address: the P0 state after this edge
    wire [4:0]  pn_blk = p0_load ? pick : p0_blk;
    wire [1:0]  pn_row = p0_load ? 2'd0 : (p0_v && adv) ? p0_row + 1'b1 : p0_row;
    assign pb_rd = 1'b1;
    assign pb_slot = p0_load ? kpslot[pk] : p0_pslot;
    assign pb_row = pn_blk < 5'd16 ? {by_of(pn_blk[3:0]), pn_row} : {2'b10, pn_blk[1], pn_row};

    // ---------------------------------------------------------------- out: prediction row
    reg  [6:0]  sbeat;
    reg  [9:0]  d_st, d_sl;
    reg  [7:0]  d_dc;
    reg  [31:0] pr;
    reg  signed [16:0] pv;
    integer k12;
    always @* begin
        if (p0_blk < 5'd16)
            sbeat = {by_of(p0_blk[3:0]), p0_row, bx_of(p0_blk[3:0])};          // (4y + row) * 4 + x
        else
            sbeat = (p0_blk >= 5'd20 ? 7'd80 : 7'd64) + {p0_blk[1], p0_row, p0_blk[0]};
        d_st = p0_vk ? kq[105:96] : px(p0_vtop_r, 0) + px(p0_vtop_r, 1) + px(p0_vtop_r, 2) + px(p0_vtop_r, 3);
        d_sl = px(p0_vleft, 0) + px(p0_vleft, 1) + px(p0_vleft, 2) + px(p0_vleft, 3);
        d_dc = dc4(d_st, d_sl, p0_tav, p0_lav);
        for (k12 = 0; k12 < 4; k12 = k12 + 1) begin
            pv = p0_rowb + $signed(kq[16*k12 +: 16]);
            if (p0_inter)               // prediction buffer row (block x, or chroma {Cr, Cb} half)
                pr[8*k12 +: 8] = p0_blk < 5'd16 ? pb_data[32*bx_of(p0_blk[3:0]) + 8*k12 +: 8]
                                                : pb_data[64*(p0_blk >= 5'd20) + 32*p0_blk[0] + 8*k12 +: 8];
            else
            case (p0_mode)
                3'd0: pr[8*k12 +: 8] = px(p0_vtop, k12);
                3'd1: pr[8*k12 +: 8] = px(p0_vleft, p0_row);
                3'd2: pr[8*k12 +: 8] = d_dc;
                3'd3: pr[8*k12 +: 8] = p0_dcv;
                default: pr[8*k12 +: 8] = pv[16] ? 8'd0 : |pv[15:13] ? 8'd255 : pv[12:5];
            endcase
        end
    end
    always @(posedge clk) begin
        if (rst) begin
            out_valid <= 1'b0;
            out_blk <= 5'd0;            // s2_xform's in_ready looks at in_blk
            out_inter <= 1'b0;
        end else if (adv)
            out_valid <= p0_v;
        if (adv && p0_v) begin
            out_src <= sbuf[{p0_seq[1:0], sbeat}];
            out_pred <= pr;
            out_blk <= p0_blk;
            out_qp <= p0_qp;
            out_i16 <= p0_i16;
            out_inter <= p0_inter;
        end
    end

    // ================================================================ simulation checkers
`ifdef SIM
    wire [31:0] e_mb, e_sp, e_out, e_rec, e_live;
    reg  [31:0] e_int;
    vr_check #(.W(59), .NAME("ipred.mb")) u_chk_mb (
        .clk(clk), .rst(rst), .valid(mb_valid), .ready(mb_ready),
        .data({mb_x, mb_y, mb_i16, mb_i4modes, mb_i16mode, mb_cmode, mb_qp, mb_inter, mb_pslot}),
        .error(), .n_err(e_mb), .n_xfer());
    vr_check #(.W(32), .NAME("ipred.sp")) u_chk_sp (
        .clk(clk), .rst(rst), .valid(sp_valid), .ready(sp_ready), .data(sp_data),
        .error(), .n_err(e_sp), .n_xfer());
    vr_check #(.W(77), .NAME("ipred.out")) u_chk_out (
        .clk(clk), .rst(rst), .valid(out_valid), .ready(out_ready),
        .data({out_src, out_pred, out_blk, out_qp, out_i16, out_inter}), .error(), .n_err(e_out), .n_xfer());
    vr_check #(.W(147), .NAME("ipred.rec")) u_chk_rec (
        .clk(clk), .rst(rst), .valid(rec_valid), .ready(rec_ready),
        .data({rec_data, rec_blk, rec_mbx, rec_mby}), .error(), .n_err(e_rec), .n_xfer());
    // no 400 cycles without progress while blocks are outstanding and nothing is back-pressured
    liveness_check #(.N(400), .NAME("ipred.progress")) u_chk_prog (
        .clk(clk), .rst(rst), .start(1'b0), .done(1'b0),
        .busy((outs != 24'd0 || (kv[0] && !(&kiss[0])) || (kv[1] && !(&kiss[1]))) && out_ready && rec_ready),
        .progress((out_valid && out_ready) || cap || nx_load),
        .error(), .n_err(e_live), .outstanding(), .n_done(), .max_lat());
    // internal invariants: a picked block's slot is free; a recon comes only for an
    // outstanding slot; MBs finish issuing in MB order (the source slots are released
    // in that order); the two contexts hold consecutive MBs
    always @(posedge clk)
        if (rst)
            e_int <= 0;
        else begin
            if (p0_load && outs[pick]) begin
                $display("%0t ps: ipred: ERROR: block %0d picked while outstanding", $time, pick);
                e_int <= e_int + 1;
            end
            if (cap && !outs[ro_blk]) begin
                $display("%0t ps: ipred: ERROR: recon of block %0d not outstanding", $time, ro_blk);
                e_int <= e_int + 1;
            end
            if (p0_load && (kiss[pk] | pick_oh) == 24'hffffff && pk != h) begin
                $display("%0t ps: ipred: ERROR: newer MB finished issuing before the older one", $time);
                e_int <= e_int + 1;
            end
            if (kv[0] && kv[1] && kseq[n] != hseq + 1'b1) begin
                $display("%0t ps: ipred: ERROR: issuing contexts out of order", $time);
                e_int <= e_int + 1;
            end
        end
    wire [31:0] sim_n_err = e_mb + e_sp + e_out + e_rec + e_live + e_int;
`endif
endmodule
