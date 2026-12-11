// p_mvpred: MV predictor, P_Skip MV and co-located MV store for P_L0_16x16
// (Phase 6b Track P, P2; docs/h264-pframes.md P2, P3 step 5). Reference
// model: sim/h264/models/mvpred.py (mvp16, skip_mv, MvContext, ColMvStore);
// rules 8.4.1.3 / 8.4.1.3.1 / 8.4.1.3.2 / 8.4.1.1 as listed there. Bench:
// sim/h264/test_p_mvpred.py (run.py p_mvpred).
//
// MVs are quarter-pel, two's complement, MVW bits. One reference, so the
// per-MB context is {inter, mvx, mvy} (refIdx 0 = inter, -1 = intra);
// availability is geometry only (one slice per picture):
//   A iff mb_x > 0, B iff mb_y > 0, C iff mb_y > 0 && mb_x + 1 < mb_width,
//   D iff mb_y > 0 && mb_x > 0.
//
// Per MB, raster order, every picture (I pictures report intra for every
// MB, so the row and co-located stores stay consistent):
//   * mb_start (pulse, with mb_x, mb_y) starts the MB. The 1-row store
//     (entry per MB column, registered read) gives C = entry mb_x + 1; B
//     and D come from a 3-entry shift register (D <- B <- C); at a row start
//     B = entry 0 and C = entry 1 are read in two cycles and D is
//     unavailable. A is the result of the previous MB (register). The
//     co-located entry (MB address, counted here: 0 at (0, 0)) is read too.
//   * pred_valid: a one-cycle pulse LAT = 4 cycles after mb_start; mvp,
//     skip MV, the raw A/B/C neighbours (ME candidates) and the co-located
//     entry are valid from then until the next mb_start.
//   * res_valid (pulse): the final S1 decision of this MB (inter, mv), at or
//     after pred_valid and before the next mb_start. Written to the A
//     register, row-store entry mb_x and co-located entry n. Entry mb_x is
//     never read again in this row, so D lives in the shift register.
// The 8.4.1.3.1 "B = C = A" rule is implemented although it is provably a
// no-op with one reference and one 16x16 partition (docs/h264-pframes.md
// P5); it costs one mux.
//
// Co-located store: NCOL entries x 18 bit {inter, mvx[8:0], mvy[7:0]}
// (quarter-pel; +-64 x +-32 pel), 4 BRAM36 as 2K x 18 at 1080p (8,160 MBs).
// Larger MVs would be truncated (asserted in simulation).
//
// BUG (broken variants for the bench self-test, 0 = correct):
//   1 median tie a == b broken toward C, 2 skip MV not zeroed for A = (0, 0),
//   3 no C -> D substitution, 4 D re-read from the row store (gives MB n-1's
//   result), 5 single-refIdx rule dropped (always the median).
`timescale 1ps / 1ps
module p_mvpred #(
    parameter MVW  = 12,
    parameter NCOL = 8192,
    parameter BUG  = 0
) (
    input                   clk,
    input                   rst,
    input      [6:0]        mb_width,
    input                   mb_start,
    input      [6:0]        mb_x,
    input      [6:0]        mb_y,
    output reg              pred_valid,
    output reg [MVW-1:0]    mvp_x,
    output reg [MVW-1:0]    mvp_y,
    output reg [MVW-1:0]    skip_x,
    output reg [MVW-1:0]    skip_y,
    // raw neighbours A, B, C (no C -> D) for the ME candidate list;
    // nb_inter[k] = available && inter (refIdx 0); mv 0 otherwise
    output reg [2:0]        nb_inter,
    output reg [3*MVW-1:0]  nb_mvx,
    output reg [3*MVW-1:0]  nb_mvy,
    // co-located MB of the previous picture (same MB address)
    output reg              col_inter,
    output reg [MVW-1:0]    col_mvx,
    output reg [MVW-1:0]    col_mvy,
    // final decision of the current MB
    input                   res_valid,
    input                   res_inter,
    input      [MVW-1:0]    res_mvx,
    input      [MVW-1:0]    res_mvy
);
    localparam EW = 2 * MVW + 1;    // context entry {inter, mvx, mvy}

    function signed [MVW-1:0] med3;
        input signed [MVW-1:0] a, b, c;
        reg   signed [MVW-1:0] lo, hi;
        begin
            lo = (a < b) ? a : b;
            hi = (a < b) ? b : a;
            med3 = (c < lo) ? lo : (c > hi) ? hi : c;    // max(lo, min(hi, c))
            if (BUG == 1 && a == b) med3 = c;
        end
    endfunction

    // ---------------------------------------------------------------- stores
    reg  [EW-1:0] row [0:127];
    reg  [EW-1:0] rd_q;
    reg  [17:0]   col [0:NCOL-1];
    reg  [17:0]   col_q;
    integer i;
    initial begin
        for (i = 0; i < 128; i = i + 1) row[i] = {EW{1'b0}};
        for (i = 0; i < NCOL; i = i + 1) col[i] = 18'd0;     // intra: no candidate after power-up
    end

    reg  [2:0]  st;                 // 0 idle, 1..3 pipeline
    reg  [6:0]  cx, cy;
    reg         rs;                 // row start
    reg  [13:0] n_cur, n_next;      // MB address (co-located entry)
    reg  [EW-1:0] regA, regB, regC, regD;

    wire [6:0]  rd_a = (st == 3'd0) ? ((mb_x == 7'd0) ? 7'd0 : mb_x + 7'd1) : 7'd1;
    wire        rd_en = (st == 3'd0 && mb_start) || (st == 3'd1 && rs);
    wire [13:0] n_in = (mb_x == 7'd0 && mb_y == 7'd0) ? 14'd0 : n_next;

    always @(posedge clk) begin
        if (rd_en) rd_q <= row[rd_a];
        if (mb_start && st == 3'd0) col_q <= col[n_in];
        if (res_valid) begin
            row[cx] <= {res_inter, res_inter ? res_mvx : {MVW{1'b0}}, res_inter ? res_mvy : {MVW{1'b0}}};
            col[n_cur] <= {res_inter, res_inter ? res_mvx[8:0] : 9'd0, res_inter ? res_mvy[7:0] : 8'd0};
        end
    end

    // ---------------------------------------------------------------- neighbours
    wire        avA = cx != 7'd0;
    wire        avB = cy != 7'd0;
    wire        avC = cy != 7'd0 && (cx + 7'd1) < mb_width;
    wire        avD = cy != 7'd0 && cx != 7'd0;
    wire [EW-1:0] eD = (BUG == 4) ? regA : regD;
    // refIdx 0 (inter) and mv (0 unless inter) per neighbour
    wire        rA = avA && regA[EW-1], rB = avB && regB[EW-1], rC = avC && regC[EW-1], rD = avD && eD[EW-1];
    wire signed [MVW-1:0] xA = rA ? regA[2*MVW-1:MVW] : 0, yA = rA ? regA[MVW-1:0] : 0;
    wire signed [MVW-1:0] xB = rB ? regB[2*MVW-1:MVW] : 0, yB = rB ? regB[MVW-1:0] : 0;
    wire signed [MVW-1:0] xC = rC ? regC[2*MVW-1:MVW] : 0, yC = rC ? regC[MVW-1:0] : 0;
    wire signed [MVW-1:0] xD = rD ? eD[2*MVW-1:MVW] : 0, yD = rD ? eD[MVW-1:0] : 0;
    // 8.4.1.3.2: C -> D
    wire        subD = !avC && BUG != 3;
    wire        avC1 = subD ? avD : avC;
    wire        rC1 = subD ? rD : rC;
    wire signed [MVW-1:0] xC1 = subD ? xD : xC, yC1 = subD ? yD : yC;
    // 8.4.1.3.1: B, C unavailable, A available -> B = C = A
    wire        bca = !avB && !avC1 && avA;
    wire        rB2 = bca ? rA : rB, rC2 = bca ? rA : rC1;
    wire signed [MVW-1:0] xB2 = bca ? xA : xB, yB2 = bca ? yA : yB;
    wire signed [MVW-1:0] xC2 = bca ? xA : xC1, yC2 = bca ? yA : yC1;
    wire [1:0]  nmatch = rA + rB2 + rC2;
    wire        single = nmatch == 2'd1 && BUG != 5;
    wire signed [MVW-1:0] px = single ? (rA ? xA : rB2 ? xB2 : xC2) : med3(xA, xB2, xC2);
    wire signed [MVW-1:0] py = single ? (rA ? yA : rB2 ? yB2 : yC2) : med3(yA, yB2, yC2);
    // 8.4.1.1: P_Skip MV zero
    wire        skz = !avA || !avB || (rA && xA == 0 && yA == 0 && BUG != 2) || (rB && xB == 0 && yB == 0);
    reg         skz_r;

    always @(posedge clk) begin
        pred_valid <= 1'b0;
        if (rst) begin
            st <= 3'd0;
            n_next <= 14'd0;
        end else begin
            case (st)
            3'd0: if (mb_start) begin
                cx <= mb_x; cy <= mb_y;
                rs <= mb_x == 7'd0;
                n_cur <= n_in;
                n_next <= n_in + 14'd1;
                st <= 3'd1;
            end
            3'd1: begin                 // rd_q = entry mb_x + 1 (or entry 0 at a row start)
                if (rs) begin
                    regB <= rd_q;       // entry 1 read now
                    regD <= {EW{1'b0}};
                end else begin
                    regD <= regB;
                    regB <= regC;
                    regC <= rd_q;
                end
                st <= 3'd2;
            end
            3'd2: begin                 // neighbours final -> prediction
                if (rs) regC <= rd_q;
                st <= 3'd3;
            end
            3'd3: begin
                mvp_x <= px; mvp_y <= py;
                skz_r <= skz;
                nb_inter <= {rC, rB, rA};
                nb_mvx <= {xC, xB, xA};
                nb_mvy <= {yC, yB, yA};
                col_inter <= col_q[17];
                col_mvx <= {{(MVW-9){col_q[16]}}, col_q[16:8]};
                col_mvy <= {{(MVW-8){col_q[7]}}, col_q[7:0]};
                st <= 3'd4;
            end
            default: begin
                skip_x <= skz_r ? {MVW{1'b0}} : mvp_x;
                skip_y <= skz_r ? {MVW{1'b0}} : mvp_y;
                pred_valid <= 1'b1;
                st <= 3'd0;
            end
            endcase
            if (res_valid) regA <= {res_inter, res_inter ? res_mvx : {MVW{1'b0}}, res_inter ? res_mvy : {MVW{1'b0}}};
        end
    end

`ifdef SIM
    reg pend;                       // pred given, result not yet
    integer n_err = 0;              // protocol errors (read by benches)
    always @(posedge clk) begin
        if (rst) pend <= 1'b0;
        else begin
            if (mb_start && (st != 3'd0 || pend)) begin
                $display("%0t ps: p_mvpred: ERROR: mb_start before the previous MB's result", $time);
                n_err = n_err + 1;
            end
            if (res_valid && !pend && !pred_valid) begin
                $display("%0t ps: p_mvpred: ERROR: res_valid before pred_valid", $time);
                n_err = n_err + 1;
            end
            if (res_valid && res_inter && ($signed(res_mvx) > 255 || $signed(res_mvx) < -256
                                           || $signed(res_mvy) > 127 || $signed(res_mvy) < -128)) begin
                $display("%0t ps: p_mvpred: ERROR: MV outside the co-located store range", $time);
                n_err = n_err + 1;
            end
            if (pred_valid) pend <= 1'b1;
            if (res_valid) pend <= 1'b0;
        end
    end
`endif
endmodule
