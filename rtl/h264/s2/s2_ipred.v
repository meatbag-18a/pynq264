// s2_ipred: S2 intra prediction and wavefront issue scheduler of the mode A
// core (Phase 6b R3; docs/h264-core.md sections 1, 2, 3.2, 5; D1, D4, D9).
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
//         16 Cb (8 x 2), 16 Cr; held in a 4-MB LUT-RAM source buffer.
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
// Scheduling (D1): per-block ready flags and a priority picker (wavefront
// rank: anti-diagonal x + y, then y; then chroma). I4x4 block (x, y) is
// ready when (x-1, y) and (x, y-1) are reconstructed (x = 0: the left MB's
// (3, y), tracked by MB generation tags); I16 luma and chroma blocks when
// their MB-level parameters (DC, plane) are computed, which waits for the
// left MB's right column. A block is never issued while its s2_xform slot
// is still owned by the previous MB's block of the same index, and the
// next MB issues only after every block of the current one has been issued
// (this keeps s2_xform's I16 / chroma DC-set input contract).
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
    output            out_inter,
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
    output reg        mb_done
);
    assign out_inter = 1'b0;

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
    localparam [3:0] X3_0 = 4'd5, X3_1 = 4'd7, X3_2 = 4'd13, X3_3 = 4'd15;   // blocks with x = 3, y = 0..3

    // ================================================================ source buffer (4 MBs, LUT-RAM)
    reg  [31:0] sbuf [0:511];       // {slot, beat}, beat 0..95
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
    localparam S_IDLE = 3'd0, S_HZ = 3'd1, S_RD = 3'd2, S_WT = 3'd3, S_FULL = 3'd4;
    reg  [2:0]  st;
    reg  [6:0]  nx_x, nx_y;
    reg         nx_i16, nx_hz;
    reg  [31:0] nx_modes;
    reg  [1:0]  nx_i16m, nx_cm;
    reg  [5:0]  nx_qp;
    reg  [127:0] nx_top;            // luma top row
    reg  [127:0] nx_ctop;           // {Cr 8, Cb 8}
    reg  [23:0] nx_tl;              // {Cr, Cb, Y} top-left
    reg  [23:0] tl_save;            // last samples of the previous MB's top rows
    reg  [1:0]  rd_k;
    reg  [CX_LAT-1:0] rd_pipe_v;
    reg  [2*CX_LAT-1:0] rd_pipe_k;
    reg  [2:0]  rd_got;

    wire        cur_free;
    wire        hz_clear;
    assign mb_ready = st == S_IDLE;
    wire        mb_acc = mb_valid && mb_ready;
    assign cxr_en   = st == S_RD;
    assign cxr_addr = {nx_x, rd_k};
    wire        rd_ret = rd_pipe_v[CX_LAT-1];
    wire [1:0]  rd_ret_k = rd_pipe_k[2*CX_LAT-1 -: 2];
    wire        nx_to_cur;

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
                        rd_k <= 2'd0;
                        rd_got <= 3'd0;
                        if (mb_y == 7'd0) begin         // no row above: defined (unused) values
                            nx_top <= 128'd0;
                            nx_ctop <= 128'd0;
                            nx_tl <= 24'd0;
                        end
                        // the MB above may still be in flight (narrow pictures): S_HZ waits for its bottom row
                        st <= mb_y == 7'd0 ? S_FULL : S_HZ;
                    end
                S_HZ:
                    if (hz_clear) st <= S_RD;
                S_RD: begin
                    rd_k <= rd_k + 1'b1;
                    if (rd_k == 2'd3) st <= S_WT;
                end
                S_WT:
                    if (rd_got == 3'd4) begin
                        st <= S_FULL;
                        nx_tl <= tl_save;
                        tl_save <= {nx_ctop[127:120], nx_ctop[63:56], nx_top[127:120]};
                    end
                S_FULL:
                    if (nx_to_cur) st <= S_IDLE;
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
    wire nx_full = st == S_FULL;
    assign nx_to_cur = nx_full && cur_free;

    // ================================================================ current MB
    reg         cur_v;
    reg  [6:0]  cur_x, cur_y;
    reg         cur_i16;
    reg  [31:0] cur_modes;
    reg  [1:0]  cur_i16m, cur_cm;
    reg  [5:0]  cur_qp;
    reg  [127:0] cur_top;
    reg  [127:0] cur_ctop;
    reg  [23:0] cur_tl;
    reg  [2:0]  cur_seq;            // MB count (mod 8): source slot, generation tags
    reg  [23:0] iss;                // block issued (current MB)
    reg  [23:0] dn;                 // block reconstructed (current MB)
    reg  [23:0] outs;               // s2_xform slot outstanding (any MB)
    reg  [1:0]  own [0:23];         // generation of the MB that issued the slot
    reg  [6:0]  tab_x [0:3], tab_y [0:3];
    wire        top_av = cur_y != 7'd0, left_av = cur_x != 7'd0;
    wire [1:0]  seq2 = cur_seq[1:0];
    wire [1:0]  seqm1 = seq2 - 1'b1;
    assign cur_free = !cur_v || &iss;
    wire [2:0]  src_d = sw_mb - cur_seq;
    wire        src_ok = src_d != 3'd0 && src_d != 3'd7;

    // edge registers: right column (R) and bottom row (B) of each reconstructed block
    reg  [31:0] R [0:23];
    reg  [31:0] B [0:15];
    reg  [1:0]  lgen [0:3];         // generation of the MB whose (3, y) block wrote R
    reg  [1:0]  cgen [0:3];         // {Cr, Cb} x {y0, y1}: chroma x = 1 blocks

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

    // MBs in flight (taken as current, not yet completely reconstructed), by
    // generation: the setup of an MB reads its context-store column only when
    // no MB in flight in the same column has bottom-row writes pending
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

    // ---------------------------------------------------------------- MB parameters (I16 luma, chroma)
    // Luma (I16 only): DC, plane row bases a + c(y-7) + 16 and column terms
    // b(x-7). Chroma (both components): DC per 4x4 block, plane terms. Each
    // starts when the left MB's right column is in R (generation tags).
    // v * m for a constant m in -8..8, as shifts and adds (no DSP48 for
    // constant multiplies, D9: these are small and off the critical loop)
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
    function [7:0] px;              // sample i of a packed row
        input [127:0] v;
        input integer k;
        px = v[8*k +: 8];
    endfunction
    wire [127:0] lcol = {R[X3_3], R[X3_2], R[X3_1], R[X3_0]};     // left column, sample y at [8y]
    wire [63:0]  lcol_cb = {R[19], R[17]}, lcol_cr = {R[23], R[21]};
    wire lgen_ok = lgen[0] == seqm1 && lgen[1] == seqm1 && lgen[2] == seqm1 && lgen[3] == seqm1;
    wire cgen_ok = cgen[0] == seqm1 && cgen[1] == seqm1 && cgen[2] == seqm1 && cgen[3] == seqm1;
`ifdef IP_BROKEN_STALE
    // deliberately broken: MB-level parameters do not wait for the left MB's recon
    wire lp_go_ok = 1'b1, cp_go_ok = 1'b1;
`else
    wire lp_go_ok = !left_av || lgen_ok, cp_go_ok = !left_av || cgen_ok;
`endif

    reg  [1:0]  lp_st, cp_st;       // 0 idle, 1..2 computing, 3 done
    wire        lp_ok = lp_st == 2'd3, cp_ok = cp_st == 2'd3;
    wire        lp_go = cur_v && cur_i16 && lp_st == 2'd0 && lp_go_ok;
    wire        cp_go = cur_v && cp_st == 2'd0 && cp_go_ok;

    // luma stage 1
    reg  [11:0] l_st, l_sl;
    reg  signed [15:0] l_H, l_V;
    reg  [8:0]  l_a0;
    reg  [7:0]  l_dc;
    reg  signed [15:0] l_b, l_c, l_a;
    reg  signed [15:0] l_rb [0:15];
    reg  signed [15:0] l_cb [0:15];
    reg  [11:0] s_t, s_l;
    reg  signed [15:0] h_acc, v_acc;
    integer k3;
    always @* begin
        s_t = 0; s_l = 0; h_acc = 0; v_acc = 0;
        for (k3 = 0; k3 < 16; k3 = k3 + 1) begin
            s_t = s_t + px(cur_top, k3);
            s_l = s_l + px(lcol, k3);
        end
        for (k3 = 0; k3 < 8; k3 = k3 + 1) begin
            h_acc = h_acc + cmul($signed({8'd0, px(cur_top, 8 + k3)})
                    - $signed({8'd0, (k3 == 7) ? cur_tl[7:0] : px(cur_top, 6 - k3)}), k3 + 1);
            v_acc = v_acc + cmul($signed({8'd0, px(lcol, 8 + k3)})
                    - $signed({8'd0, (k3 == 7) ? cur_tl[7:0] : px(lcol, 6 - k3)}), k3 + 1);
        end
    end
    reg signed [19:0] t5h, t5v;
    integer k4;
    always @(posedge clk) begin
        if (rst || nx_to_cur)
            lp_st <= 2'd0;
        else if (lp_go || (lp_st != 2'd0 && lp_st != 2'd3))
            lp_st <= lp_st + 1'b1;
        if (lp_go) begin                                    // stage 1: sums
            l_st <= s_t; l_sl <= s_l; l_H <= h_acc; l_V <= v_acc;
            l_a0 <= px(cur_top, 15) + px(lcol, 15);
        end
        if (lp_st == 2'd1) begin                            // stage 2: DC, a, b, c
            if (top_av && left_av) l_dc <= ({1'b0, l_st} + l_sl + 13'd16) >> 5;
            else if (top_av)       l_dc <= (l_st + 12'd8) >> 4;
            else if (left_av)      l_dc <= (l_sl + 12'd8) >> 4;
            else                   l_dc <= 8'd128;
            t5h = (l_H <<< 2) + l_H + 32; t5v = (l_V <<< 2) + l_V + 32;
            l_b <= t5h >>> 6;
            l_c <= t5v >>> 6;
            l_a <= $signed({3'd0, l_a0, 4'd0}) + 16'sd16;
        end
        if (lp_st == 2'd2)                                  // stage 3: plane terms
            for (k4 = 0; k4 < 16; k4 = k4 + 1) begin
                l_rb[k4] <= l_a + cmul(l_c, k4 - 7);
                l_cb[k4] <= cmul(l_b, k4 - 7);
            end
    end

    // chroma: both components in parallel
    reg  [7:0]  c_dc [0:7];         // [comp*4 + blk]
    reg  signed [15:0] c_rb [0:15]; // [comp*8 + y]
    reg  signed [15:0] c_cb [0:15]; // [comp*8 + x]
    reg  [9:0]  c_s [0:7];          // [comp*4 + {t0, t1, l0, l1}]
    reg  signed [15:0] c_H [0:1], c_V [0:1], c_b [0:1], c_c [0:1], c_a [0:1];
    reg  [8:0]  c_a0 [0:1];
    reg  [63:0] ct, cl;
    reg  [7:0]  ctl;
    reg  [9:0]  cs [0:7];
    reg  signed [15:0] ch [0:1], cv [0:1];
    reg  [8:0]  ca0 [0:1];
    integer c5, k5;
    always @* begin
        for (c5 = 0; c5 < 2; c5 = c5 + 1) begin
            ct = c5 ? cur_ctop[127:64] : cur_ctop[63:0];
            cl = c5 ? lcol_cr : lcol_cb;
            ctl = c5 ? cur_tl[23:16] : cur_tl[15:8];
            cs[4*c5+0] = px(ct, 0) + px(ct, 1) + px(ct, 2) + px(ct, 3);
            cs[4*c5+1] = px(ct, 4) + px(ct, 5) + px(ct, 6) + px(ct, 7);
            cs[4*c5+2] = px(cl, 0) + px(cl, 1) + px(cl, 2) + px(cl, 3);
            cs[4*c5+3] = px(cl, 4) + px(cl, 5) + px(cl, 6) + px(cl, 7);
            ch[c5] = 0; cv[c5] = 0;
            for (k5 = 0; k5 < 4; k5 = k5 + 1) begin
                ch[c5] = ch[c5] + cmul($signed({8'd0, px(ct, 4 + k5)})
                        - $signed({8'd0, (k5 == 3) ? ctl : px(ct, 2 - k5)}), k5 + 1);
                cv[c5] = cv[c5] + cmul($signed({8'd0, px(cl, 4 + k5)})
                        - $signed({8'd0, (k5 == 3) ? ctl : px(cl, 2 - k5)}), k5 + 1);
            end
            ca0[c5] = px(ct, 7) + px(cl, 7);
        end
    end
    function [7:0] dc4;             // DC of 4 + 4 / 4 / none samples
        input [9:0] st, sl;
        input       t, l;
        begin
            if (t && l)  dc4 = ({1'b0, st} + sl + 11'd4) >> 3;
`ifdef IP_BROKEN_DC
            // deliberately broken: "left only" treated as "both" (wrong availability rule)
            else if (l)  dc4 = ({1'b0, st} + sl + 11'd4) >> 3;
            else if (t)  dc4 = (st + 10'd2) >> 2;
`else
            else if (t)  dc4 = (st + 10'd2) >> 2;
            else if (l)  dc4 = (sl + 10'd2) >> 2;
`endif
            else         dc4 = 8'd128;
        end
    endfunction
    reg signed [21:0] t34h, t34v;
    integer c6, k6;
    always @(posedge clk) begin
        if (rst || nx_to_cur)
            cp_st <= 2'd0;
        else if (cp_go || (cp_st != 2'd0 && cp_st != 2'd3))
            cp_st <= cp_st + 1'b1;
        if (cp_go)
            for (c6 = 0; c6 < 2; c6 = c6 + 1) begin
                for (k6 = 0; k6 < 4; k6 = k6 + 1) c_s[4*c6+k6] <= cs[4*c6+k6];
                c_H[c6] <= ch[c6]; c_V[c6] <= cv[c6]; c_a0[c6] <= ca0[c6];
            end
        if (cp_st == 2'd1)
            for (c6 = 0; c6 < 2; c6 = c6 + 1) begin
                // 8.3.4.1-3: blocks 0 and 3 top + left, 1 top first, 2 left first
                c_dc[4*c6+0] <= dc4(c_s[4*c6+0], c_s[4*c6+2], top_av, left_av);
                c_dc[4*c6+1] <= top_av ? dc4(c_s[4*c6+1], 10'd0, 1'b1, 1'b0) : dc4(10'd0, c_s[4*c6+2], 1'b0, left_av);
                c_dc[4*c6+2] <= left_av ? dc4(10'd0, c_s[4*c6+3], 1'b0, 1'b1) : dc4(c_s[4*c6+0], 10'd0, top_av, 1'b0);
                c_dc[4*c6+3] <= dc4(c_s[4*c6+1], c_s[4*c6+3], top_av, left_av);
                t34h = (c_H[c6] <<< 5) + (c_H[c6] <<< 1) + 32; t34v = (c_V[c6] <<< 5) + (c_V[c6] <<< 1) + 32;
                c_b[c6] <= t34h >>> 6;
                c_c[c6] <= t34v >>> 6;
                c_a[c6] <= $signed({3'd0, c_a0[c6], 4'd0}) + 16'sd16;
            end
        if (cp_st == 2'd2)
            for (c6 = 0; c6 < 2; c6 = c6 + 1)
                for (k6 = 0; k6 < 8; k6 = k6 + 1) begin
                    c_rb[8*c6+k6] <= c_a[c6] + cmul(c_c[c6], k6 - 3);
                    c_cb[8*c6+k6] <= cmul(c_b[c6], k6 - 3);
                end
    end

    // ---------------------------------------------------------------- ready flags + picker
    reg  [23:0] rdy;
    reg  [3:0]  bl, bt;
    reg  [1:0]  xx, yy;
    integer k7;
    always @* begin
        for (k7 = 0; k7 < 16; k7 = k7 + 1) begin
            xx = bx_of(k7); yy = by_of(k7);
            bl = blk_of(xx - 1'b1, yy);
            bt = blk_of(xx, yy - 1'b1);
            if (cur_i16)
                rdy[k7] = lp_ok;
            else
                rdy[k7] =
`ifdef IP_BROKEN_DEP
                    // deliberately broken: ignores the left neighbour inside the MB
                         (xx == 2'd0 ? (!left_av || lgen[yy] == seqm1) : 1'b1) &&
`elsif IP_BROKEN_STALE
                         (xx == 2'd0 ? 1'b1 : dn[bl]) &&
`else
                         (xx == 2'd0 ? (!left_av || lgen[yy] == seqm1) : dn[bl]) &&
`endif
                         (yy == 2'd0 ? 1'b1 : dn[bt]);
        end
        for (k7 = 16; k7 < 24; k7 = k7 + 1)
            rdy[k7] = cp_ok;
        rdy = rdy & ~iss & ~outs & {24{cur_v && src_ok}};
    end
    reg  [4:0]  pick;
    reg         pick_any;
    integer k8;
    always @* begin
        pick = 5'd0; pick_any = 1'b0;
        for (k8 = 23; k8 >= 0; k8 = k8 - 1)
            if (rdy[rank_blk(k8)]) begin
                pick = rank_blk(k8);
                pick_any = 1'b1;
            end
    end

    // ---------------------------------------------------------------- P0: picked block, rows 0..3
    reg         p0_v;
    reg  [1:0]  p0_row;
    reg  [4:0]  p0_blk;
    reg  [2:0]  p0_seq;
    reg         p0_last;            // last block of its MB (releases the source slot)
    reg  [5:0]  p0_qp;
    reg         p0_i16;
    reg  [2:0]  p0_mode;            // 0 V, 1 H, 2 DC from vtop/vleft, 3 constant, 4 plane
    reg  [31:0] p0_vtop, p0_vleft;
    reg         p0_tav, p0_lav;
    reg  [7:0]  p0_dcv;
    reg  signed [15:0] p0_rb [0:3];
    reg  signed [15:0] p0_cb [0:3];

    wire        adv = !out_valid || out_ready;
    wire        p0_free = !p0_v || (p0_row == 2'd3 && adv);
    wire        p0_load = p0_free && pick_any;

    // neighbour data of the picked block
    reg  [2:0]  m_mode;
    reg  [31:0] m_vtop, m_vleft;
    reg         m_tav, m_lav;
    reg  [7:0]  m_dcv;
    reg  signed [15:0] m_rb [0:3];
    reg  signed [15:0] m_cb [0:3];
    reg  [1:0]  px_, py_, cm_;
    reg         ccr;
    reg  [1:0]  ci;
    integer k9;
    always @* begin
        px_ = bx_of(pick[3:0]); py_ = by_of(pick[3:0]);
        ci = pick[1:0]; ccr = pick >= 5'd20;
        m_tav = 1'b0; m_lav = 1'b0; m_dcv = 8'd0; m_mode = 3'd0;
        m_vtop = 32'd0; m_vleft = 32'd0;
        for (k9 = 0; k9 < 4; k9 = k9 + 1) begin m_rb[k9] = 16'sd0; m_cb[k9] = 16'sd0; end
        if (pick < 5'd16) begin
            if (cur_i16) begin
                m_vtop = cur_top[32*px_ +: 32];
                m_vleft = R[blk_of(2'd3, py_)];
                m_dcv = l_dc;
                for (k9 = 0; k9 < 4; k9 = k9 + 1) begin
                    m_rb[k9] = l_rb[4*py_ + k9];
                    m_cb[k9] = l_cb[4*px_ + k9];
                end
                m_mode = cur_i16m == 2'd0 ? 3'd0 : cur_i16m == 2'd1 ? 3'd1 : cur_i16m == 2'd2 ? 3'd3 : 3'd4;
            end else begin
                m_vtop = py_ == 2'd0 ? cur_top[32*px_ +: 32] : B[blk_of(px_, py_ - 1'b1)];
                m_vleft = R[blk_of(px_ - 1'b1, py_)];
                m_tav = py_ != 2'd0 || top_av;
                m_lav = px_ != 2'd0 || left_av;
                m_mode = {1'b0, cur_modes[2*pick +: 2]};
            end
        end else begin
            m_vtop = ccr ? cur_ctop[64 + 32*ci[0] +: 32] : cur_ctop[32*ci[0] +: 32];
            m_vleft = R[{2'b10, ccr, ci[1], 1'b1}];
            m_dcv = c_dc[{ccr, ci}];
            for (k9 = 0; k9 < 4; k9 = k9 + 1) begin
                m_rb[k9] = c_rb[{ccr, ci[1], 2'b00} + k9];
                m_cb[k9] = c_cb[{ccr, ci[0], 2'b00} + k9];
            end
`ifdef IP_BROKEN_HV
            // deliberately broken: chroma H and V swapped
            m_mode = cur_cm == 2'd0 ? 3'd3 : cur_cm == 2'd1 ? 3'd0 : cur_cm == 2'd2 ? 3'd1 : 3'd4;
`else
            m_mode = cur_cm == 2'd0 ? 3'd3 : cur_cm == 2'd1 ? 3'd1 : cur_cm == 2'd2 ? 3'd0 : 3'd4;
`endif
        end
    end

    // issue bookkeeping
    wire [23:0] pick_oh = 24'd1 << pick;
    always @(posedge clk) begin
        if (rst) begin
            cur_v <= 1'b0;
            cur_seq <= 3'd0;
            outs <= 24'd0;
            iss <= 24'd0;
            dn <= 24'd0;
        end else begin
            if (nx_to_cur) begin
                cur_v <= 1'b1;
                if (cur_v) cur_seq <= cur_seq + 1'b1;
                iss <= 24'd0;
                dn <= 24'd0;
            end else begin
                if (p0_load) iss <= iss | pick_oh;
                if (cap && cap_own == seq2 && cur_v) dn <= dn | (24'd1 << ro_blk);
            end
            outs <= (outs | (p0_load ? pick_oh : 24'd0)) & ~(cap ? (24'd1 << ro_blk) : 24'd0);
        end
        if (nx_to_cur) begin
            cur_x <= nx_x; cur_y <= nx_y; cur_i16 <= nx_i16; cur_modes <= nx_modes;
            cur_i16m <= nx_i16m; cur_cm <= nx_cm; cur_qp <= nx_qp;
            cur_top <= nx_top; cur_ctop <= nx_ctop; cur_tl <= nx_tl;
            tab_x[cur_v ? cur_seq[1:0] + 1'b1 : cur_seq[1:0]] <= nx_x;
            tab_y[cur_v ? cur_seq[1:0] + 1'b1 : cur_seq[1:0]] <= nx_y;
        end
        if (rst)
            tab_busy <= 4'd0;
        else
            tab_busy <= (tab_busy & ~(mb_done ? 4'd1 << done_gen : 4'd0))
                        | (nx_to_cur ? 4'd1 << (cur_v ? cur_seq[1:0] + 1'b1 : cur_seq[1:0]) : 4'd0);
        if (p0_load)
            own[pick] <= seq2;
    end

    integer k10;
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
            p0_blk <= pick; p0_seq <= cur_seq; p0_qp <= cur_qp; p0_i16 <= cur_i16 && pick < 5'd16;
            p0_last <= (iss | pick_oh) == 24'hffffff;
            p0_mode <= m_mode; p0_vtop <= m_vtop; p0_vleft <= m_vleft;
            p0_tav <= m_tav; p0_lav <= m_lav; p0_dcv <= m_dcv;
            for (k10 = 0; k10 < 4; k10 = k10 + 1) begin
                p0_rb[k10] <= m_rb[k10];
                p0_cb[k10] <= m_cb[k10];
            end
        end
    end

    // source slot release (reader side): after the last row of an MB's last block
    always @(posedge clk)
        if (rst) sr_mb <= 3'd0;
        else if (p0_v && adv && p0_row == 2'd3 && p0_last) sr_mb <= sr_mb + 1'b1;

    // ---------------------------------------------------------------- out: prediction row
    reg  [6:0]  sbeat;
    reg  [9:0]  d_st, d_sl;
    reg  [7:0]  d_dc;
    reg  [31:0] pr;
    reg  signed [16:0] pv;
    integer k11;
    always @* begin
        if (p0_blk < 5'd16)
            sbeat = {by_of(p0_blk[3:0]), p0_row, bx_of(p0_blk[3:0])};          // (4y + row) * 4 + x
        else
            sbeat = (p0_blk >= 5'd20 ? 7'd80 : 7'd64) + {p0_blk[1], p0_row, p0_blk[0]};
        d_st = px(p0_vtop, 0) + px(p0_vtop, 1) + px(p0_vtop, 2) + px(p0_vtop, 3);
        d_sl = px(p0_vleft, 0) + px(p0_vleft, 1) + px(p0_vleft, 2) + px(p0_vleft, 3);
        d_dc = dc4(d_st, d_sl, p0_tav, p0_lav);
        for (k11 = 0; k11 < 4; k11 = k11 + 1) begin
            pv = p0_rb[p0_row] + p0_cb[k11];
            case (p0_mode)
                3'd0: pr[8*k11 +: 8] = px(p0_vtop, k11);
                3'd1: pr[8*k11 +: 8] = px(p0_vleft, p0_row);
                3'd2: pr[8*k11 +: 8] = d_dc;
                3'd3: pr[8*k11 +: 8] = p0_dcv;
                default: pr[8*k11 +: 8] = pv < 0 ? 8'd0 : pv > 17'sd8191 ? 8'd255 : pv[12:5];
            endcase
        end
    end
    always @(posedge clk) begin
        if (rst) begin
            out_valid <= 1'b0;
            out_blk <= 5'd0;            // s2_xform's in_ready looks at in_blk
        end else if (adv)
            out_valid <= p0_v;
        if (adv && p0_v) begin
            out_src <= sbuf[{p0_seq[1:0], sbeat}];
            out_pred <= pr;
            out_blk <= p0_blk;
            out_qp <= p0_qp;
            out_i16 <= p0_i16;
        end
    end

    // ================================================================ simulation checkers
`ifdef SIM
    wire [31:0] e_mb, e_sp, e_out, e_rec, e_live;
    reg  [31:0] e_int;
    vr_check #(.W(57), .NAME("ipred.mb")) u_chk_mb (
        .clk(clk), .rst(rst), .valid(mb_valid), .ready(mb_ready),
        .data({mb_x, mb_y, mb_i16, mb_i4modes, mb_i16mode, mb_cmode, mb_qp}),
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
        .busy((outs != 24'd0 || (cur_v && !(&iss))) && out_ready && rec_ready),
        .progress((out_valid && out_ready) || cap || nx_to_cur),
        .error(), .n_err(e_live), .outstanding(), .n_done(), .max_lat());
    // internal invariants: a picked block's slot is free; a recon comes only for an outstanding slot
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
        end
    wire [31:0] sim_n_err = e_mb + e_sp + e_out + e_rec + e_live + e_int;
`endif
endmodule
