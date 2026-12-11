// p_pdec: P-MB mode decision (Phase 6b Track P, P4; docs/h264-pframes.md
// P4), bit-exact with sim/h264/models/me.py decide_p_mb (after the search):
//   1. forced skip: skip_ok (skip MV integer, even, in the search area; it
//      was then evaluated first) and SAD(skip MV) <= SKIP_SAD_THR[QP]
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
    function [12:0] skip_thr;       // int(256 * 0.625 * 2^(QP/6) / 8), me.SKIP_SAD_THR
        input [5:0] q;
        case (q)
            0: skip_thr = 20;    1: skip_thr = 22;    2: skip_thr = 25;    3: skip_thr = 28;
            4: skip_thr = 31;    5: skip_thr = 35;    6: skip_thr = 40;    7: skip_thr = 44;
            8: skip_thr = 50;    9: skip_thr = 56;    10: skip_thr = 63;   11: skip_thr = 71;
            12: skip_thr = 80;   13: skip_thr = 89;   14: skip_thr = 100;  15: skip_thr = 113;
            16: skip_thr = 126;  17: skip_thr = 142;  18: skip_thr = 160;  19: skip_thr = 179;
            20: skip_thr = 201;  21: skip_thr = 226;  22: skip_thr = 253;  23: skip_thr = 285;
            24: skip_thr = 320;  25: skip_thr = 359;  26: skip_thr = 403;  27: skip_thr = 452;
            28: skip_thr = 507;  29: skip_thr = 570;  30: skip_thr = 640;  31: skip_thr = 718;
            32: skip_thr = 806;  33: skip_thr = 905;  34: skip_thr = 1015; 35: skip_thr = 1140;
            36: skip_thr = 1280; 37: skip_thr = 1436; 38: skip_thr = 1612; 39: skip_thr = 1810;
            40: skip_thr = 2031; 41: skip_thr = 2280; 42: skip_thr = 2560; 43: skip_thr = 2873;
            44: skip_thr = 3225; 45: skip_thr = 3620; 46: skip_thr = 4063; 47: skip_thr = 4561;
            48: skip_thr = 5120; 49: skip_thr = 5747; 50: skip_thr = 6450; default: skip_thr = 7240;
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
