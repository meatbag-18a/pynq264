// p_pdec: P-MB mode decision (Phase 6b Track P, P4; docs/h264-pframes.md
// P4), bit-exact with sim/h264/models/me.py decide_p_mb (after the search):
//   1. forced skip: skip_ok (skip MV integer, even, in the search area; it
//      was then evaluated first) and SAD(skip MV) <= SKIP_SAD_THR[QP]
//      (Qstep/6)
//      -> P16 with the skip MV;
//   2. else intra if intra_cost_P < cost_P, strictly: s1_intra's chosen
//      cost (I16 iff cost16 < cost4) plus the P-slice mb_type bits
//      (intra_cost_p: I_NxN +4 bits, I_16x16 ue(6+m) - ue(1+m) = 2, 4, 2, 2
//      for m = 0..3) times lambda;
//   3. else P16 with the best ME MV.
// Out: inter, mv (qpel), mvd = mv - mvp, is_skip_mv (mv == skip MV, the
// record's rec_skip), forced. One cycle from `in_valid` to `out_valid`
// (registered; the comparators are 23 bit).
`timescale 1ps / 1ps
module p_pdec #(
    parameter MVW = 12,
    parameter BUG = 0               // 1: P-slice mb_type bits omitted, 2: no forced skip
) (
    input              clk,
    input              rst,
    input              in_valid,
    input      [5:0]   qp,
    input      [10:0]  lam,         // LAMBDA16[qp]
    // ME
    input      [MVW-1:0] best_mvx,
    input      [MVW-1:0] best_mvy,
    input      [21:0]  best_cost,
    input      [15:0]  skip_sad,
    input              skip_ok,
    input      [MVW-1:0] mvp_x,
    input      [MVW-1:0] mvp_y,
    input      [MVW-1:0] skip_x,
    input      [MVW-1:0] skip_y,
    // s1_intra's costs
    input      [21:0]  cost4,
    input      [21:0]  cost16,
    input      [1:0]   i16mode,
    // decision
    output reg         out_valid,
    output reg         inter,
    output reg         forced,
    output reg [MVW-1:0] mvx,
    output reg [MVW-1:0] mvy,
    output reg [MVW-1:0] mvdx,
    output reg [MVW-1:0] mvdy,
    output reg         is_skip_mv
);
    function [13:0] skip_thr;       // int(256 * 0.625 * 2^(QP/6) / 6), me.SKIP_SAD_THR (Qstep/6, tuned 2026-12-11)
        input [5:0] q;
        case (q)
            0: skip_thr = 26;      1: skip_thr = 29;      2: skip_thr = 33;      3: skip_thr = 37;
            4: skip_thr = 42;      5: skip_thr = 47;      6: skip_thr = 53;      7: skip_thr = 59;
            8: skip_thr = 67;      9: skip_thr = 75;      10: skip_thr = 84;     11: skip_thr = 95;
            12: skip_thr = 106;    13: skip_thr = 119;    14: skip_thr = 134;    15: skip_thr = 150;
            16: skip_thr = 169;    17: skip_thr = 190;    18: skip_thr = 213;    19: skip_thr = 239;
            20: skip_thr = 268;    21: skip_thr = 301;    22: skip_thr = 338;    23: skip_thr = 380;
            24: skip_thr = 426;    25: skip_thr = 478;    26: skip_thr = 537;    27: skip_thr = 603;
            28: skip_thr = 677;    29: skip_thr = 760;    30: skip_thr = 853;    31: skip_thr = 957;
            32: skip_thr = 1075;   33: skip_thr = 1206;   34: skip_thr = 1354;   35: skip_thr = 1520;
            36: skip_thr = 1706;   37: skip_thr = 1915;   38: skip_thr = 2150;   39: skip_thr = 2413;
            40: skip_thr = 2709;   41: skip_thr = 3040;   42: skip_thr = 3413;   43: skip_thr = 3831;
            44: skip_thr = 4300;   45: skip_thr = 4827;   46: skip_thr = 5418;   47: skip_thr = 6081;
            48: skip_thr = 6826;   49: skip_thr = 7662;   50: skip_thr = 8601; default: skip_thr = 9654;
        endcase
    endfunction

    wire        i16 = cost16 < cost4;
    wire [2:0]  dbits = !i16 ? 3'd4 : (i16mode == 2'd1) ? 3'd4 : 3'd2;
    wire [22:0] icost = (i16 ? {1'b0, cost16} : {1'b0, cost4}) + ((BUG == 1) ? 23'd0 : lam * dbits);
    wire        fs = skip_ok && skip_sad <= skip_thr(qp) && BUG != 2;
    wire        intra = !fs && icost < {1'b0, best_cost};
    wire [MVW-1:0] mx = fs ? skip_x : best_mvx;
    wire [MVW-1:0] my = fs ? skip_y : best_mvy;

    always @(posedge clk) begin
        out_valid <= !rst && in_valid;
        inter <= !intra;
        forced <= fs;
        mvx <= intra ? {MVW{1'b0}} : mx;
        mvy <= intra ? {MVW{1'b0}} : my;
        mvdx <= mx - mvp_x;
        mvdy <= my - mvp_y;
        is_skip_mv <= !intra && mx == skip_x && my == skip_y;
    end
endmodule
