// p_coarse: the two coarse-search MVs of p_me (COARSE = 1; study and
// numbers in docs/todo-q1-coarse-me.md). Bit-exact with
// sim/h264/models/me.py CoarseState under MeParams(**me.COARSE_RTL)
// (vote_sat = 63, probe_step1; probe_all with ALL = 1). Integer pel.
//
// gmv: the dominant non-zero MV of the last finished P picture, by a
//   Boyer-Moore majority vote over its inter MBs in coding order (mv_valid
//   with the final MV, quarter-pel): an MV equal to the held one counts up
//   (the count stops at 63); another one counts down, or replaces it when
//   the count is 0. At frm_start after a P picture the vote becomes gmv
//   (invalid if the picture had no non-zero MV); I pictures leave gmv
//   alone. The MV is kept as 7 + 6 bit (+-32 x +-16). No memory.
// prb: the rotating probe. Two counters hold the MV itself: x from -32 to
//   32, y from -16 to 16, both stepping by 2 (ALL: by 1) per P MB (adv)
//   and wrapping after their last value. 33 and 17 (ALL: 65 and 33) values
//   are coprime, so 561 (2,145) MBs in a row probe every MV once. The
//   counters run on over pictures (reset only by rst). adv comes when the
//   MB's ME is done, so prb holds while p_me uses it.
// BUG (bench self-test): 1: the vote replaces at count 1; 2: the y counter
// wraps one step early; 3: gmv is never valid; 4: the x counter wraps to
// -32 + step (one MV column never probed).
`timescale 1ps / 1ps
module p_coarse #(
    parameter MVW = 12,
    parameter ALL = 0,              // 1: the probe visits every integer MV (not only the even ones)
    parameter BUG = 0
) (
    input              clk,
    input              rst,
    input              frm_start,
    input              frm_p,           // with frm_start: the picture that starts is a P picture
    input              mv_valid,        // an inter MB's final MV (P pictures only)
    input      [MVW-1:0] mvx,           // quarter-pel
    input      [MVW-1:0] mvy,
    input              adv,             // a P MB's ME is done: next probe
    output reg         gmv_valid,
    output signed [7:0] gmv_x,
    output signed [7:0] gmv_y,
    output signed [7:0] prb_x,
    output signed [7:0] prb_y,
    output reg         prb_alt          // toggles per P MB: p_me swaps the two ring slots it gives up
);
    reg         was_p;                  // the picture in progress (or the last one) is a P picture
    reg         v_valid;
    reg  signed [6:0] vx, gx, qx;       // vote, gmv, probe
    reg  signed [5:0] vy, gy, qy;
    reg  [5:0]  vn;
    wire [6:0]  ix = mvx[8:2];
    wire [5:0]  iy = mvy[7:2];
    wire        nz = |{ix, iy};
    wire        same = ix == vx && iy == vy;
    wire        take = (BUG == 1) ? vn <= 6'd1 : vn == 6'd0;
    localparam signed [6:0] STX = ALL ? 7'sd1 : 7'sd2;
    localparam signed [5:0] STY = ALL ? 6'sd1 : 6'sd2;
    localparam signed [5:0] YLAST = (BUG == 2) ? 6'sd16 - STY : 6'sd16;
    assign gmv_x = gx;
    assign gmv_y = gy;
    assign prb_x = qx;
    assign prb_y = qy;
    always @(posedge clk) begin
        if (rst) begin
            was_p <= 1'b0;
            gmv_valid <= 1'b0;
            v_valid <= 1'b0;
            vn <= 6'd0;
            qx <= -7'sd32;
            qy <= -6'sd16;
            prb_alt <= 1'b0;
        end else begin
            if (frm_start) begin
                was_p <= frm_p;
                if (was_p) begin
                    gmv_valid <= v_valid && BUG != 3;
                    gx <= vx; gy <= vy;
                end
                v_valid <= 1'b0;
                vn <= 6'd0;
            end else if (mv_valid && nz) begin
                if (take) begin
                    v_valid <= 1'b1;
                    vx <= ix; vy <= iy;
                    vn <= 6'd1;
                end else if (!same)
                    vn <= vn - 6'd1;
                else if (vn != 6'd63)
                    vn <= vn + 6'd1;
            end
            if (adv) begin
                prb_alt <= !prb_alt;
                qx <= (qx == 7'sd32) ? ((BUG == 4) ? -7'sd32 + STX : -7'sd32) : qx + STX;
                qy <= (qy == YLAST) ? -6'sd16 : qy + STY;
            end
        end
    end
endmodule
