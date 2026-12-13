// p_me: predictive integer motion estimation of one 16x16 MB (Phase 6b
// Track P, P3; docs/h264-pframes.md P3). Bit-exact with
// sim/h264/models/me.py decide_p_mb's search (candidates, refine_passes with
// refine_pts = 8, mv_bits, cost); bench sim/h264/test_p_me.py (run.py
// p_me, harness tb/me_tb.v).
//
// Even integer MVs only (MeParams(even_only=True, refine_pts=8), the
// Phase 6b exit mode); MV range +-RX x +-RY integer pel, intersected with
// "reference block inside the picture" (no edge clamping in v1).
//
// Per MB (go, with the p_mvpred outputs; the current MB's 16 luma rows are
// loaded on cur_* before go):
//   CAND  candidates skip MV, mvp, zero, A, B, C, co-located (absent if
//         intra / unavailable), qpel -> integer (floor), rounded toward
//         zero to even, clipped into the search area, de-duplicated (first
//         occurrence kept): 3 cycles.
//   EVAL  per candidate 4 window reads (rows 4q..4q+3, q = 0..3) to the
//         window cache (p_refwin luma port, tag {eval, q}); each returned
//         block goes with the matching source rows to the SAD unit
//         (s1_sad64, outside this module so that S1 can share it); the 4
//         totals of an eval are summed, cost = 16 SAD + lambda * bits(mv)
//         (bits = 1 if 4 mv == skip MV, else 1 + se(mvd x) + se(mvd y),
//         se(v) = 2 bitlen(|v|) + 1), compared in issue order (strictly
//         lower wins: the first evaluated wins ties).
//   RING  once every candidate result is in: the 8 points (dx, dy) in
//         {-2, 0, 2}^2 \ (0, 0) around the best, raster order, points
//         outside the area dropped; evaluated as above.
//   DONE  best MV (qpel), best cost, the skip MV's SAD (eval 0, which is
//         the skip MV whenever skip_ok) and skip_ok (skip MV integer, even,
//         in the area), one-cycle `done`.
// lambda = LAMBDA16[QP] (intra.py; same table as s1_intra).
//
// ODD = 1 (task Q2, docs/todo-q2-odd-mv.md): any integer MV
// (MeParams(even_only=False, pattern=...)): candidates are not rounded,
// skip_ok does not need an even skip MV, and the refinement is one pass of
// NR points given by RING: 1 "r1" (the step-1 ring, 8), 2 "c1c2" (the
// step-1 and step-2 crosses, 8), 3 "r1c2" (step-1 ring and step-2 cross,
// 12).
// The window (p_refwin) returns its rows in row-bank order, and the
// current-MB store is read with the matching row order: memory j (16 rows
// each) at {q, (j - y) mod 4} (ly_rot_rep), so no data is rotated on
// either side (ODD or not).
//
// COARSE = 1 (coarse search, docs/todo-q1-coarse-me.md; me.MeParams(
// **me.COARSE_RTL)): two MVs from p_coarse (integer pel; even unless ODD)
// share existing slots, so an MB has no more evaluations than without:
//   gmv_*  the dominant MV of the previous P picture, sampled at go: it
//          takes the co-located candidate's slot when the MB has no
//          co-located MV (rounded, clipped and de-duplicated there). If it
//          is evaluated, one ring point is not (slot GS).
//   prb_*  the rotating full-range probe (held by p_coarse until done):
//          it takes the place of one ring point (slot PS), so it can win
//          but the ring is never centred on it; outside the area it is
//          dropped. prb_alt (every second P MB) swaps PS and GS, so no
//          ring point is missing in every MB.
// COARSE = 0 (default): the ports are unused and the logic is as before.
//
// Monitor outputs ev_* (one pulse per evaluated MV, in evaluation order)
// for benches; unused in hardware.
`timescale 1ps / 1ps
module p_me #(
    parameter MVW = 12,
    parameter RX  = 32,
    parameter RY  = 16,
    parameter ODD = 0,              // 1: odd integer MVs (see above)
    parameter RING = 0,             // ODD: refinement pattern 1 r1, 2 c1c2, 3 r1c2 (0: the step-2 ring)
    parameter COARSE = 0,           // 1: the gmv candidate and the late probe (see above)
    parameter BUG = 0               // 1: ties to the later eval, 2: no dedup, 3: refine points clipped not dropped, 5, 6: see the current MB,
                                    // 7 (COARSE): the first ring point is evaluated although gmv was
) (
    input              clk,
    input              rst,
    input      [6:0]   mb_width,
    input      [6:0]   mb_height,
    input      [5:0]   qp,
    // current MB luma, row r (sample x at [8x +: 8])
    input              cur_we,
    input      [3:0]   cur_row,
    input      [7:0]   cur_row_rep,     // 4 copies of cur_row[3:2]: copy b at [2b +: 2] (bank b's write address)
    input      [7:0]   cur_row_lo_rep,  // 4 copies of cur_row[1:0]
    input      [127:0] cur_data,
    // MB start
    input              go,
    output             busy,
    input      [6:0]   mb_x,
    input      [6:0]   mb_y,
    input      [MVW-1:0] mvp_x,
    input      [MVW-1:0] mvp_y,
    input      [MVW-1:0] skip_x,
    input      [MVW-1:0] skip_y,
    input      [2:0]   nb_inter,
    input      [3*MVW-1:0] nb_mvx,
    input      [3*MVW-1:0] nb_mvy,
    input              col_inter,
    input      [MVW-1:0] col_mvx,
    input      [MVW-1:0] col_mvy,
    // coarse search (COARSE = 1; p_coarse): integer pel
    input              gmv_valid,
    input signed [7:0] gmv_x,
    input signed [7:0] gmv_y,
    input signed [7:0] prb_x,
    input signed [7:0] prb_y,
    input              prb_alt,
    // window cache luma read port
    output reg         ly_req,
    output reg [10:0]  ly_x,
    output reg [10:0]  ly_y,
    output reg [7:0]   ly_tag,
    input              ly_valid,
    input      [511:0] ly_data,
    input      [7:0]   ly_tag_out,
    input      [7:0]   ly_tag_rep,      // 4 copies of ly_tag_out[1:0]: copy b at [2b +: 2] (bank b's read address)
    input      [7:0]   ly_rot_rep,      // (j - y) mod 4 of the returned read, for memory j at [2j +: 2]
    // SAD unit
    output reg         sad_valid,
    output reg [511:0] sad_a,
    output reg [511:0] sad_b,
    output reg [7:0]   sad_tag,
    input              sad_out_valid,
    input      [13:0]  sad_total,
    input      [7:0]   sad_out_tag,
    // result
    output reg         done,
    output reg [MVW-1:0] best_mvx,  // qpel
    output reg [MVW-1:0] best_mvy,
    output reg [21:0]  best_cost,
    output reg [15:0]  skip_sad,
    output reg         skip_ok,
    output reg [4:0]   n_evals,
    output     [10:0]  lambda,      // LAMBDA16[qp] of the current MB (for p_pdec)
    // monitor
    output reg         ev_valid,
    output reg signed [7:0] ev_mvx,
    output reg signed [7:0] ev_mvy,
    output reg [15:0]  ev_sad,
    output reg [21:0]  ev_cost
);
    function [10:0] lam16;          // round(16 sqrt(0.85 * 2^((QP - 12) / 3))), as s1_intra
        input [5:0] q;
        case (q)
            0: lam16 = 4;    1: lam16 = 4;    2: lam16 = 5;    3: lam16 = 5;    4: lam16 = 6;
            5: lam16 = 7;    6: lam16 = 7;    7: lam16 = 8;    8: lam16 = 9;    9: lam16 = 10;
            10: lam16 = 12;  11: lam16 = 13;  12: lam16 = 15;  13: lam16 = 17;  14: lam16 = 19;
            15: lam16 = 21;  16: lam16 = 23;  17: lam16 = 26;  18: lam16 = 30;  19: lam16 = 33;
            20: lam16 = 37;  21: lam16 = 42;  22: lam16 = 47;  23: lam16 = 53;  24: lam16 = 59;
            25: lam16 = 66;  26: lam16 = 74;  27: lam16 = 83;  28: lam16 = 94;  29: lam16 = 105;
            30: lam16 = 118; 31: lam16 = 132; 32: lam16 = 149; 33: lam16 = 167; 34: lam16 = 187;
            35: lam16 = 210; 36: lam16 = 236; 37: lam16 = 265; 38: lam16 = 297; 39: lam16 = 334;
            40: lam16 = 375; 41: lam16 = 421; 42: lam16 = 472; 43: lam16 = 530; 44: lam16 = 595;
            45: lam16 = 668; 46: lam16 = 749; 47: lam16 = 841; 48: lam16 = 944; 49: lam16 = 1060;
            50: lam16 = 1189; default: lam16 = 1335;
        endcase
    endfunction
    function [3:0] bitlen;          // bit length of a 13-bit magnitude
        input [12:0] v;
        integer b;
        begin
            bitlen = 4'd0;
            for (b = 0; b < 13; b = b + 1) if (v[b]) bitlen = b + 1;
        end
    endfunction
    // qpel -> integer pel (floor), rounded toward zero to even
    function signed [9:0] to_even;
        input signed [MVW-1:0] q;
        reg   signed [9:0] v;
        begin
            v = q >>> 2;
            to_even = (ODD || !v[0]) ? v : v[9] ? v + 10'sd1 : v - 10'sd1;
        end
    endfunction
    function signed [7:0] clip;
        input signed [9:0] v;
        input signed [7:0] lo, hi;
        clip = (v < lo) ? lo : (v > hi) ? hi : v[7:0];
    endfunction
    // The same clip when lo = -16 kl and hi = 16 kh (RX, RY multiples of 16):
    // v < lo and v > hi become small tests on v[9:4] for each possible kl / kh
    // (LUTs) instead of two 10-bit compare chains (Phase 7, carry positions).
    localparam KMAX = (RX > RY ? RX : RY) / 16;
    localparam CLIP16 = (RX % 16 == 0) && (RY % 16 == 0) && (KMAX < 8);
    function signed [7:0] clip16;
        input signed [9:0] v;
        input signed [7:0] lo, hi;
        input [2:0] kl, kh;
        reg signed [5:0] v6;
        reg lt, gt;
        integer k;
        begin
            v6 = v[9:4];
            lt = 1'b0;
            gt = 1'b0;
            for (k = 0; k <= KMAX; k = k + 1) begin
                if (kl == k && v6 < -k) lt = 1'b1;
                if (kh == k && (v6 > k || (v6 == k && v[3:0] != 4'd0))) gt = 1'b1;
            end
            clip16 = lt ? lo : gt ? hi : v[7:0];
        end
    endfunction

    // ---------------------------------------------------------------- current MB
    // Four memories of 16 rows x 128 bit (LUT-RAM), one per window row bank
    // (below); a window read takes rows 4g + .. with g = ly_tag_out[1:0].
    // Each memory has its own copy of both addresses (closure plan A4: as one 16-word memory with
    // four read ports, cur_row and ly_tag_out[1:0] went to all 88 RAM32M).
    // BUG 5 (bench self-test): bank 2 is read with the wrong address copy.
    wire [127:0] cur_q [0:3];
    genvar gb;
    generate
        for (gb = 0; gb < 4; gb = gb + 1) begin : cb
            wire [1:0] ra = ly_tag_rep[2 * gb +: 2] ^ ((BUG == 5 && gb == 2) ? 2'd1 : 2'd0);
            // memory gb pairs with the window's row bank gb (p_refwin returns
            // its rows in row-bank order): all 16 rows, read at
            // {q, (gb - y) mod 4} (the same 22 RAM32M as a 4-word memory)
            reg  [127:0] m [0:15];
            wire [1:0] rr = ly_rot_rep[2 * gb +: 2] ^ ((BUG == 6 && gb == 1) ? 2'd2 : 2'd0);
            always @(posedge clk)
                if (cur_we) m[{cur_row_rep[2 * gb +: 2], cur_row_lo_rep[2 * gb +: 2]}] <= cur_data;
            assign cur_q[gb] = m[{ra, rr}];
        end
    endgenerate

    // ---------------------------------------------------------------- MB registers
    localparam P_IDLE = 3'd0, P_C1 = 3'd1, P_C2 = 3'd2, P_C3 = 3'd3, P_CAND = 3'd4, P_RW = 3'd5,
               P_RING = 3'd6, P_FIN = 3'd7;
    reg  [2:0]  ph;
    reg  [6:0]  mx, my;
    reg  [10:0] lam;
    reg  signed [MVW-1:0] pvx, pvy, skx, sky;
    reg  signed [7:0] xmin, xmax, ymin, ymax;
    reg  [2:0]  kxl, kxh, kyl, kyh;     // xmin = -16 kxl, xmax = 16 kxh, ... (CLIP16)
    reg  signed [MVW-1:0] rawx [0:6], rawy [0:6];
    localparam NC = 7;              // candidates
    localparam NRING = (ODD && RING == 3) ? 12 : 8; // refinement points
    // COARSE: the ring slot the probe takes and the one dropped when gmv is evaluated (me.ZC_SLOTS):
    // the last and the first point; with the crosses a +-1 point each, (0, 1) and (0, -1) or
    // (1, 1) and (-1, -1), so that the +-2 points (the reach) stay
    localparam PS = (ODD && RING == 2) ? 6 : (ODD && RING == 3) ? 10 : NRING - 1;
    localparam GS = (ODD && (RING == 2 || RING == 3)) ? 1 : 0;
    localparam NR = NRING;                          // ring slots (COARSE: the last = the probe)
    localparam MAXE = 6 + NRING;                    // evals per MB at most (<= 6 distinct candidates)
    localparam IW = (MAXE > 16) ? 5 : 4;            // eval index
    localparam EW = (MAXE >= 16) ? 5 : 4;           // eval counters (count up to MAXE)
    localparam NE = 1 << IW;
    reg  [NC-1:0] present;
    reg         gfl, gsv;           // COARSE: slot 6 holds gmv; ... and it survived the de-duplication
    reg         prb_in;             // the probe is inside the area (combinational)
    always @(*) prb_in = prb_x >= xmin && prb_x <= xmax && prb_y >= ymin && prb_y <= ymax;
    reg         c3d;                // the cycle after P_C3: todo is the de-duplicated set
    reg  signed [9:0] ex [0:NC-1], ey [0:NC-1];
    reg  signed [7:0] cx [0:NC-1], cy [0:NC-1];
    reg  [NC-1:0] todo;             // candidates still to issue (CAND) / ring points (RING)
    reg  signed [7:0] rx [0:NR-1], ry [0:NR-1];
    reg  signed [7:0] bmx, bmy;     // best so far (integer)
    reg  [21:0] bcost;
    reg         bvalid;
    reg  [EW-1:0] e_iss;            // evals issued
    reg  [EW-1:0] e_res;            // evals completed
    reg  [1:0]  q;
    reg  [NR-1:0] todo_r;
    assign busy = ph != P_IDLE;
    assign lambda = lam;
    integer i, ip;                  // ip: the combinational picker only

    wire [6:0]  rem_x = mb_width - 7'd1 - mb_x, rem_y = mb_height - 7'd1 - mb_y;

    // next candidate / ring point (lowest set bit)
    localparam PW = (NR > 8) ? 4 : 3;
    reg  [PW-1:0] pick;
    reg         any;
    always @(*) begin
        pick = 0;
        any = 1'b0;
        for (ip = NR - 1; ip >= 0; ip = ip - 1)
            if ((ph == P_RING) ? todo_r[ip] : (ip < NC && todo[ip])) begin pick = ip; any = 1'b1; end
    end
    wire signed [7:0] px = (ph == P_RING) ? rx[pick] : cx[pick[2:0]];
    wire signed [7:0] py = (ph == P_RING) ? ry[pick] : cy[pick[2:0]];

    // issue: per eval 4 reads; the eval's MV goes to the bits pipeline at q = 0
    reg         iss;
    reg  signed [7:0] imx, imy;
    always @(posedge clk) begin
        ly_req <= 1'b0;
        done <= 1'b0;
        iss <= 1'b0;
        if (COARSE) begin
            c3d <= ph == P_C3;
            if (c3d) gsv <= gfl && todo[6];     // gmv will be evaluated
        end
        if (rst) begin
            ph <= P_IDLE;
        end else case (ph)
        P_IDLE: if (go) begin
            mx <= mb_x; my <= mb_y;
            lam <= lam16(qp);
            pvx <= mvp_x; pvy <= mvp_y; skx <= skip_x; sky <= skip_y;
            xmin <= (16 * mb_x >= RX) ? -RX : -$signed({1'b0, mb_x, 4'd0});
            xmax <= (16 * rem_x >= RX) ? RX : $signed({1'b0, rem_x, 4'd0});
            ymin <= (16 * mb_y >= RY) ? -RY : -$signed({1'b0, mb_y, 4'd0});
            ymax <= (16 * rem_y >= RY) ? RY : $signed({1'b0, rem_y, 4'd0});
            kxl <= (16 * mb_x >= RX) ? RX / 16 : mb_x[2:0];
            kxh <= (16 * rem_x >= RX) ? RX / 16 : rem_x[2:0];
            kyl <= (16 * mb_y >= RY) ? RY / 16 : mb_y[2:0];
            kyh <= (16 * rem_y >= RY) ? RY / 16 : rem_y[2:0];
            rawx[0] <= skip_x; rawy[0] <= skip_y;
            rawx[1] <= mvp_x; rawy[1] <= mvp_y;
            rawx[2] <= 0; rawy[2] <= 0;
            for (i = 0; i < 3; i = i + 1) begin
                rawx[3 + i] <= nb_mvx[MVW * i +: MVW];
                rawy[3 + i] <= nb_mvy[MVW * i +: MVW];
            end
            rawx[6] <= col_mvx; rawy[6] <= col_mvy;
            present <= {col_inter, nb_inter, 3'b111};
            gfl <= 1'b0;
            if (COARSE && !col_inter) begin     // gmv in the co-located slot
                rawx[6] <= $signed({gmv_x, 2'b00}); rawy[6] <= $signed({gmv_y, 2'b00});
                present[6] <= gmv_valid;
                gfl <= gmv_valid;
            end
            ph <= P_C1;
        end
        P_C1: begin
            for (i = 0; i < 7; i = i + 1) begin
                ex[i] <= to_even(rawx[i]);
                ey[i] <= to_even(rawy[i]);
            end
            ph <= P_C2;
        end
        P_C2: begin
            for (i = 0; i < NC; i = i + 1) begin
                cx[i] <= CLIP16 ? clip16(ex[i], xmin, xmax, kxl, kxh) : clip(ex[i], xmin, xmax);
                cy[i] <= CLIP16 ? clip16(ey[i], ymin, ymax, kyl, kyh) : clip(ey[i], ymin, ymax);
            end
            ph <= P_C3;
        end
        P_C3: begin
            todo <= dedup(present);
            e_iss <= {EW{1'b0}};
            q <= 2'd0;
            ph <= P_CAND;
        end
        P_CAND, P_RING: begin
            if (any) begin
                ly_req <= 1'b1;
                ly_x <= {mx, 4'd0} + {{3{px[7]}}, px};
                ly_y <= {my, 4'd0} + {{3{py[7]}}, py} + {q, 2'd0};
                ly_tag <= {{(6-IW){1'b0}}, e_iss[IW-1:0], q};
                if (q == 2'd0) begin
                    iss <= 1'b1;
                    imx <= px; imy <= py;
                end
                q <= q + 2'd1;
                if (q == 2'd3) begin
                    e_iss <= e_iss + 1'b1;
                    if (ph == P_RING) todo_r[pick] <= 1'b0;
                    else todo[pick[2:0]] <= 1'b0;
                end
            end else if (e_res == e_iss) begin
                if (ph == P_CAND) ph <= P_RW;
                else ph <= P_FIN;
            end
        end
        P_RW: begin                 // ring around the best candidate, dropped outside the area
            for (i = 0; i < NRING; i = i + 1) begin
                rx[i] <= bmx + ring_dx(i);
                ry[i] <= bmy + ring_dy(i);
                todo_r[i] <= in_area(bmx + ring_dx(i), bmy + ring_dy(i));
                if (BUG == 3) begin
                    rx[i] <= clip(bmx + ring_dx(i), xmin, xmax);
                    ry[i] <= clip(bmy + ring_dy(i), ymin, ymax);
                    todo_r[i] <= 1'b1;
                end
            end
            if (COARSE) begin
                // the probe in one of two ring slots; the other is dropped if gmv was evaluated
                if (!prb_alt) begin
                    rx[PS] <= prb_x; ry[PS] <= prb_y;
                    todo_r[PS] <= prb_in;
                    if (gsv && BUG != 7) todo_r[GS] <= 1'b0;
                end else begin
                    rx[GS] <= prb_x; ry[GS] <= prb_y;
                    todo_r[GS] <= prb_in;
                    if (gsv && BUG != 7) todo_r[PS] <= 1'b0;
                end
            end
            ph <= P_RING;
        end
        default: begin              // P_FIN
            done <= 1'b1;
            best_mvx <= {{(MVW-10){bmx[7]}}, bmx, 2'b00};
            best_mvy <= {{(MVW-10){bmy[7]}}, bmy, 2'b00};
            best_cost <= bcost;
            n_evals <= e_iss;       // zero-extended
            ph <= P_IDLE;
        end
        endcase
    end

    function [NC-1:0] dedup;
        input [NC-1:0] pr;
        integer a, b;
        begin
            dedup = pr;
            if (BUG != 2)
                for (a = 1; a < 7; a = a + 1)
                    for (b = 0; b < a; b = b + 1)
                        if (pr[a] && pr[b] && cx[a] == cx[b] && cy[a] == cy[b]) dedup[a] = 1'b0;
        end
    endfunction
    // raster order: dy outer, dx inner, centre skipped (me.PATTERNS for ODD)
    function signed [7:0] ring_dx;
        input integer k;
        if (ODD && RING == 2)       // c1c2: (0,-2) (0,-1) (-2,0) (-1,0) (1,0) (2,0) (0,1) (0,2)
            ring_dx = (k == 2) ? -8'sd2 : (k == 3) ? -8'sd1 : (k == 4) ? 8'sd1 : (k == 5) ? 8'sd2 : 8'sd0;
        else if (ODD && RING == 3)  // r1c2: (0,-2) (-1,-1) (0,-1) (1,-1) (-2,0) (-1,0) (1,0) (2,0) (-1,1) (0,1) (1,1) (0,2)
            ring_dx = (k == 4) ? -8'sd2 : (k == 1 || k == 5 || k == 8) ? -8'sd1
                      : (k == 3 || k == 6 || k == 10) ? 8'sd1 : (k == 7) ? 8'sd2 : 8'sd0;
        else if (ODD)               // r1
            ring_dx = (k == 0 || k == 3 || k == 5) ? -8'sd1 : (k == 1 || k == 6) ? 8'sd0 : 8'sd1;
        else
            ring_dx = (k == 0 || k == 3 || k == 5) ? -8'sd2 : (k == 1 || k == 6) ? 8'sd0 : 8'sd2;
    endfunction
    function signed [7:0] ring_dy;
        input integer k;
        if (ODD && RING == 2)
            ring_dy = (k == 0) ? -8'sd2 : (k == 1) ? -8'sd1 : (k == 6) ? 8'sd1 : (k == 7) ? 8'sd2 : 8'sd0;
        else if (ODD && RING == 3)
            ring_dy = (k == 0) ? -8'sd2 : (k < 4) ? -8'sd1 : (k < 8) ? 8'sd0 : (k < 11) ? 8'sd1 : 8'sd2;
        else if (ODD)
            ring_dy = (k < 3) ? -8'sd1 : (k < 5) ? 8'sd0 : 8'sd1;
        else
            ring_dy = (k < 3) ? -8'sd2 : (k < 5) ? 8'sd0 : 8'sd2;
    endfunction
    function in_area;
        input signed [7:0] x, y;
        in_area = x >= xmin && x <= xmax && y >= ymin && y <= ymax;
    endfunction

    // ---------------------------------------------------------------- bits per eval (lambda * bits)
    reg  signed [12:0] b1x, b1y;
    reg         b1s, b2s, b1v, b2v;
    reg  [IW-1:0] b1e, b2e;
    reg  [5:0]  b2bits;
    reg  [16:0] lb [0:NE-1];
    reg  signed [7:0] evx [0:NE-1], evy [0:NE-1];
    reg  [IW-1:0] e_bits;           // eval index of the bits pipeline input
    always @(posedge clk) begin
        if (ph == P_C3) e_bits <= {IW{1'b0}};
        else if (iss) e_bits <= e_bits + 1'b1;
        // stage 1: mvd (qpel), skip test
        b1v <= iss;
        b1e <= e_bits;
        b1x <= $signed({imx, 2'b00}) - pvx;
        b1y <= $signed({imy, 2'b00}) - pvy;
        b1s <= $signed({imx, 2'b00}) == skx && $signed({imy, 2'b00}) == sky;
        if (iss) begin evx[e_bits] <= imx; evy[e_bits] <= imy; end
        // stage 2: bits
        b2v <= b1v;
        b2e <= b1e;
        b2bits <= b1s ? 6'd1 : 6'd3 + {bitlen(b1x[12] ? -b1x : b1x), 1'b0} + {bitlen(b1y[12] ? -b1y : b1y), 1'b0};
        // stage 3: lambda * bits
        if (b2v) lb[b2e] <= lam * b2bits;
    end

    // ---------------------------------------------------------------- window data -> SAD
    always @(posedge clk) begin
        sad_valid <= !rst && ly_valid;
        sad_b <= ly_data;
        sad_tag <= ly_tag_out;
        sad_a <= {cur_q[3], cur_q[2], cur_q[1], cur_q[0]};
    end

    // ---------------------------------------------------------------- results
    reg  [15:0] acc;
    reg         r1v;
    reg  [IW-1:0] r1e;
    reg  [15:0] r1sad;
    reg         r2v;
    reg  [IW-1:0] r2e;
    reg  [21:0] r2cost;
    reg  [15:0] r2sad;
    wire [15:0] sum4 = acc + sad_total;
    always @(posedge clk) begin
        if (sad_out_valid) acc <= (sad_out_tag[1:0] == 2'd0) ? {2'b0, sad_total} : sum4;
        r1v <= !rst && sad_out_valid && sad_out_tag[1:0] == 2'd3;
        r1e <= sad_out_tag[2 +: IW];
        r1sad <= sum4;
        r2v <= !rst && r1v;
        r2e <= r1e;
        r2sad <= r1sad;
        r2cost <= {r1sad, 4'd0} + lb[r1e];
        ev_valid <= !rst && r2v;
        ev_mvx <= evx[r2e];
        ev_mvy <= evy[r2e];
        ev_sad <= r2sad;
        ev_cost <= r2cost;
        if (ph == P_C3) begin
            e_res <= {EW{1'b0}};
            bvalid <= 1'b0;
            skip_ok <= skx[1:0] == 2'b00 && (ODD || skx[2] == 1'b0) && sky[1:0] == 2'b00 && (ODD || sky[2] == 1'b0)
                       && in_area(skx[9:2], sky[9:2]) && skx[MVW-1:9] == {(MVW-9){skx[8]}}
                       && sky[MVW-1:9] == {(MVW-9){sky[8]}};
        end else if (r2v) begin
            e_res <= e_res + 1'b1;
            if (!bvalid || r2cost < bcost || (BUG == 1 && r2cost == bcost)) begin
                bvalid <= 1'b1;
                bcost <= r2cost;
                bmx <= evx[r2e];
                bmy <= evy[r2e];
            end
            if (r2e == {IW{1'b0}}) skip_sad <= r2sad;
        end
    end
endmodule
