// p_coarse: the two coarse-search MVs of p_me (COARSE = 1; study and
// numbers in docs/todo-q1-coarse-me.md). Bit-exact with
// sim/h264/models/me.py CoarseState (MeParams(gmv = "vote", probe = 1,
// late = True)). Integer pel, even.
//
// gmv: the dominant non-zero MV of the last finished P picture, by the
//   Boyer-Moore majority vote over its inter MBs in coding order (mv_valid
//   with the final MV, quarter-pel): an MV equal to the held one counts up;
//   another one counts down, or replaces it when the count is 0. At
//   frm_start after a P picture the vote becomes gmv (invalid if the
//   picture had no non-zero MV); I pictures leave gmv alone. No memory.
// prb: the rotating probe, (2 px - 32, 2 py - 16) with px mod 33 and
//   py mod 17 advancing by 10 and 5 per P MB (adv): 33 and 17 are coprime,
//   so 561 MBs in a row probe every even MV of +-32 x +-16 once. The
//   counters run on over pictures (reset only by rst).
// BUG (bench self-test): 1: the vote replaces at count 1; 2: py advances by 4;
// 3: gmv is never valid.
`timescale 1ps / 1ps
module p_coarse #(
    parameter MVW = 12,
    parameter BUG = 0
) (
    input              clk,
    input              rst,
    input              frm_start,
    input              frm_p,           // with frm_start: the picture that starts is a P picture
    input              mv_valid,        // an inter MB's final MV (P pictures only)
    input      [MVW-1:0] mvx,           // quarter-pel
    input      [MVW-1:0] mvy,
    input              adv,             // a P MB took the probe
    output reg         gmv_valid,
    output reg signed [7:0] gmv_x,
    output reg signed [7:0] gmv_y,
    output signed [7:0] prb_x,
    output signed [7:0] prb_y
);
    reg         was_p;                  // the picture in progress (or the last one) is a P picture
    reg         v_valid;
    reg  [7:0]  vx, vy;
    reg  [12:0] vn;                     // <= 8160 MBs
    wire [7:0]  ix = mvx[9:2], iy = mvy[9:2];
    wire        nz = |{ix, iy};
    wire        same = ix == vx && iy == vy;
    wire        take = (BUG == 1) ? vn <= 13'd1 : vn == 13'd0;
    reg  [5:0]  px;
    reg  [4:0]  py;
    assign prb_x = {1'b0, px, 1'b0} - 8'sd32;
    assign prb_y = {2'b0, py, 1'b0} - 8'sd16;
    wire [4:0]  dy = (BUG == 2) ? 5'd4 : 5'd5;
    always @(posedge clk) begin
        if (rst) begin
            was_p <= 1'b0;
            gmv_valid <= 1'b0;
            v_valid <= 1'b0;
            vn <= 13'd0;
            px <= 6'd0;
            py <= 5'd0;
        end else begin
            if (frm_start) begin
                was_p <= frm_p;
                if (was_p) begin
                    gmv_valid <= v_valid && BUG != 3;
                    gmv_x <= vx; gmv_y <= vy;
                end
                v_valid <= 1'b0;
                vn <= 13'd0;
            end else if (mv_valid && nz) begin
                if (take) begin
                    v_valid <= 1'b1;
                    vx <= ix; vy <= iy;
                    vn <= 13'd1;
                end else
                    vn <= same ? vn + 13'd1 : vn - 13'd1;
            end
            if (adv) begin
                px <= (px >= 6'd23) ? px - 6'd23 : px + 6'd10;
                py <= (py + dy >= 5'd17) ? py + dy - 5'd17 : py + dy;
            end
        end
    end
endmodule
