// p_mvpred: MV predictor and P_Skip MV for P_L0_16x16 (Phase 6b Track P,
// P2; docs/h264-pframes.md). INTERFACE STUB ONLY: no logic, not
// instantiated anywhere. Reference model: sim/h264/models/mvpred.py
// (mvp16, skip_mv, MvContext); rules 8.4.1.3 / 8.4.1.3.1 / 8.4.1.3.2 /
// 8.4.1.1 as listed there.
//
// MVs are quarter-pel, two's complement, MVW bits (range +-32 x +-16 integer
// pel needs 9 / 8 bits; 12 keeps the mvd width of h264_mbwriter).
// Per MB, raster order:
//   * mb_start (with mb_x, mb_y) starts the MB. The block reads the row-above
//     context entry mb_x + 1 (C) from its own 1-row store (mb_width entries
//     of {inter, mvx, mvy}); B and D come from a 3-entry shift register
//     (D <- B <- C), A from the result of the previous MB.
//   * pred_valid (pulse, fixed latency, a few cycles): mvp and skip MV ready;
//     held until the next mb_start.
//   * res_valid: S1's final decision of this MB (inter, mv); written to the
//     left register and to row-store entry mb_x. Must come before the next
//     mb_start.
// Availability is geometry only (one slice per picture): A iff mb_x > 0,
// B iff mb_y > 0, C iff mb_y > 0 && mb_x + 1 < mb_width, D iff both > 0.
`timescale 1ns / 1ps
module p_mvpred #(
    parameter MVW = 12
) (
    input                   clk,
    input                   rst,
    input      [6:0]        mb_width,
    input                   mb_start,
    input      [6:0]        mb_x,
    input      [6:0]        mb_y,
    output                  pred_valid,
    output     [MVW-1:0]    mvp_x,
    output     [MVW-1:0]    mvp_y,
    output     [MVW-1:0]    skip_x,
    output     [MVW-1:0]    skip_y,
    // neighbour MVs for the ME candidate list (A, B, C; valid = refIdx 0)
    output     [2:0]        nb_inter,
    output     [3*MVW-1:0]  nb_mvx,
    output     [3*MVW-1:0]  nb_mvy,
    // final decision of the current MB
    input                   res_valid,
    input                   res_inter,
    input      [MVW-1:0]    res_mvx,
    input      [MVW-1:0]    res_mvy
);
endmodule
