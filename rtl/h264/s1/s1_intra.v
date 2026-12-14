// s1_intra: S1 intra analysis and mode decision of the mode A core
// (Phase 6b R3, area pass R3b: ~90 cycles/MB; docs/h264-core.md sections 1,
// 2, 3; D3, D4, D9).
//
// Per MB, on SOURCE pixels (D4): the top neighbours of the MB (top row,
// top-left) are the reconstructed row above (context store, exact), every
// other neighbour is the source (inside the MB, and the left MB's last
// column, kept from the previous MB). Costs are SAD (D3) from the shared
// 64-PE SAD unit (s1_sad64) plus lambda * mode-signalling bits,
// lambda = LAMBDA16[QP] / 16. Bit-exact with sim/h264/models/intra.py
// decide_mb() (see its docstring for the costs and the tie-breaking).
//
//   LOAD   24 source beats (16 luma rows, 8 chroma rows {Cr, Cb}) into a
//          BRAM (6 row groups x 4 rows, one row read per cycle, the next
//          window's group prefetched while a window runs); meanwhile
//          the top row is read from the context store once S2 has
//          reconstructed the MB above (s2_mbdone count), and then PAR runs
//          (16 cycles, serial): I16 DC, plane b, c, a and the luma plane
//          lanes set to row 0
//   SAD    6 windows, one source row group (4 rows x 16 samples) each, one
//          SAD-unit pass per cycle: luma groups 0..3 x 7 passes (I4x4 V, H,
//          DC, I16 V, H, DC, plane), chroma groups 0..1 (Cb columns 0..7,
//          Cr 8..15) x 4 (V, H, DC, plane); 36 passes + 5 cycles (chroma
//          plane set-up). One shared prediction generator, three sources:
//          row (V), per-row / per-block register (H, DC: four dc4 units,
//          I4x4 and chroma), plane (16 accumulator lanes, one row per cycle
//          into a 4-row buffer). Results come back tagged
//   DEC    I4x4 per block in luma4x4BlkIdx order (predicted mode from the
//          modes chosen so far, the left MB's and the top MB's), one block
//          per cycle (17 cycles: the cost sum lags one); the I16 and chroma
//          minima, one mode per cycle (the first 4 cycles); I16 iff
//          cost16 < cost4
//   OUT    MB record (valid/ready) to S2; the S1 mode context (bottom-row
//          modes per MB column, right-column modes of the left MB) updated
//
// Frame command (frm_*): MB columns/rows and QP; S1 then takes
// mb_w * mb_h MBs in raster order and accepts the next command.
`timescale 1ps / 1ps
module s1_intra #(
    parameter CX_LAT = 2
) (
    input             clk,
    input             rst,
    input             frm_valid,
    output            frm_ready,
    input  [6:0]      frm_mbw,
    input  [6:0]      frm_mbh,
    input  [5:0]      frm_qp,
    input             sp_valid,
    output            sp_ready,
    input  [127:0]    sp_data,      // luma row: sample x at [8x]; chroma row: Cb at [63:0], Cr at [127:64]
    output            cxr_en,
    output [8:0]      cxr_addr,
    input  [63:0]     cxr_data,
    input             s2_mbdone,    // pulse: S2 finished an MB (its bottom row is in the context store)
    output reg        mb_valid,
    input             mb_ready,
    output reg [6:0]  mb_x,
    output reg [6:0]  mb_y,
    output reg        mb_i16,
    output reg [31:0] mb_i4modes,
    output reg [1:0]  mb_i16mode,
    output reg [1:0]  mb_cmode,
    output reg [5:0]  mb_qp,
    // Track P (phase 2): the decision costs (valid with mb_valid; the P-MB
    // decision compares them, docs/h264-pframes.md P4), and whether the
    // record finally goes out as an inter MB (sampled with the transfer: a
    // P MB is "not I4x4" in the mode context, 8.3.1.1 -> DC)
    output     [21:0] mb_cost4,
    output     [21:0] mb_cost16,
    input             mb_inter
);
    function [1:0] bx_of; input [3:0] b; bx_of = {b[2], b[0]}; endfunction
    function [1:0] by_of; input [3:0] b; by_of = {b[3], b[1]}; endfunction
    function [3:0] blk_of; input [1:0] x, y; blk_of = {y[1], x[1], y[0], x[0]}; endfunction
    function [7:0] px; input [127:0] v; input integer k; px = v[8*k +: 8]; endfunction
    function [10:0] lam16;          // round(16 sqrt(0.85 * 2^((QP - 12) / 3)))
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
    // DC of 4 + 4 / 4 / no samples as one adder: (A + B + 4) >> 3 with A, B
    // the top / left sums (both available), the same sum twice (one), 128
    function [7:0] dc4;
        input [9:0] st, sl;
        input       t, l;
        reg   [10:0] s;
        begin
            s = (t ? st : sl) + (l ? sl : st) + 11'd4;
            dc4 = (t || l) ? s[10:3] : 8'd128;
        end
    endfunction
    function [7:0] clip5;           // Clip1(v >> 5)
        input signed [16:0] v;
        clip5 = v[16] ? 8'd0 : |v[15:13] ? 8'd255 : v[12:5];
    endfunction

    // ================================================================ frame / MB position
    reg         f_act;
    reg  [6:0]  f_w, f_h;
    reg  [5:0]  f_qp;
    reg  [6:0]  cx, cy;             // current MB
    reg  [15:0] n_g;                // MBs handed to S2 since reset (index of the current MB)
    reg  [15:0] done_cnt;           // s2_mbdone pulses since reset
    reg  [21:0] lam1, lam3, lam4, lam5;
    assign frm_ready = !f_act;
    wire        top_av = cy != 7'd0, left_av = cx != 7'd0;

    localparam M_LOAD = 3'd0, M_SAD = 3'd2, M_DEC = 3'd3, M_FIN = 3'd4, M_OUT = 3'd5;
    reg  [2:0]  ms;
    reg  [4:0]  lbeat;
    assign sp_ready = f_act && ms == M_LOAD && lbeat != 5'd24;
    wire        sp_acc = sp_valid && sp_ready;
    wire        mb_start;           // new MB: LOAD begins

    // ---------------------------------------------------------------- context read
    localparam X_WAIT = 2'd0, X_RD = 2'd1, X_COL = 2'd2, X_DONE = 2'd3;
    reg  [1:0]  xs;
    reg  [1:0]  rk;
    reg  [CX_LAT-1:0] rp_v;
    reg  [2*CX_LAT-1:0] rp_k;
    reg  [2:0]  rgot;
    reg  [127:0] top;               // luma top row (reconstructed)
    reg  [127:0] ctop;              // {Cr, Cb}
    reg  [23:0] tl, tl_save;        // {Cr, Cb, Y}
    wire [15:0] need = n_g - {9'd0, f_w} + 16'd1;
    wire [15:0] dd = done_cnt - need;
    wire        above_done = !dd[15];
    assign cxr_en = xs == X_RD;
    assign cxr_addr = {cx, rk};
    wire        rret = rp_v[CX_LAT-1];
    wire [1:0]  rret_k = rp_k[2*CX_LAT-1 -: 2];

    always @(posedge clk) begin
        if (rst) begin
            xs <= X_DONE;
            rp_v <= {CX_LAT{1'b0}};
        end else begin
            rp_v <= {rp_v[CX_LAT-2:0], cxr_en};
            // an MB starts only with xs == X_DONE (the context read ended in
            // LOAD), so the read FSM needs no mb_start gating: top / ctop /
            // tl load without it (timing, closure step 3: mb_start comes
            // from the S2 / S3 ready signals)
            case (xs)
                    X_WAIT:
                        if (!top_av) begin
                            top <= 128'd0; ctop <= 128'd0; tl <= 24'd0;
                            xs <= X_DONE;
                        end else if (above_done)
                            xs <= X_RD;
                    X_RD: begin
                        rk <= rk + 1'b1;
                        if (rk == 2'd3) xs <= X_COL;
                    end
                    X_COL:
                        if (rgot == 3'd4) begin
                            tl <= tl_save;
                            tl_save <= {ctop[127:120], ctop[63:56], top[127:120]};
                            xs <= X_DONE;
                        end
                    default: ;
                endcase
            if (rret) rgot <= rgot + 1'b1;
            if (mb_start) begin
                rk <= 2'd0;
                rgot <= 3'd0;
                xs <= X_WAIT;
            end
        end
        rp_k <= {rp_k[2*CX_LAT-3:0], rk};
        if (rret)
            case (rret_k)
                2'd0: top[63:0]    <= cxr_data;
                2'd1: top[127:64]  <= cxr_data;
                2'd2: ctop[63:0]   <= cxr_data;
                2'd3: ctop[127:64] <= cxr_data;
            endcase
    end

    // ---------------------------------------------------------------- source store
    // BRAM, 32 x 128 bit, row r of group g (row 4g + r of the MB) at {g, r}:
    // luma groups 0..3, chroma 4..5 (chroma rows 4(g - 4) + r). sg (row r at
    // [128r +: 128]) holds the row group of the current window; it is the
    // SAD unit's source operand and changes one cycle after the window's
    // first pass (s_rd), so it lines up with the registered prediction of
    // every pass of the window. It is loaded from sgn, the next group,
    // prefetched one row per cycle from the BRAM: group 0 during LOAD (row
    // r read back as row 4 + r is written; LOAD lasts >= 24 cycles), group
    // g + 1 during window g, row r read in cycle w_last - 5 + r of the
    // window and kept the cycle
    // after (windows are >= 4 cycles long, so the reads of two groups never
    // overlap; group 5's first two rows are read in window 3's last two
    // cycles, as window 4 is 4 cycles long).
    (* ram_style = "block" *) reg [127:0] sm [0:31];
    wire [2:0]  s_wa = lbeat[4] ? {2'b10, lbeat[2]} : {1'b0, lbeat[3:2]};
    always @(posedge clk)
        if (sp_acc) sm[{s_wa, lbeat[1:0]}] <= sp_data;
    reg  [511:0] sg, sgn;
    reg  [127:0] smq;               // BRAM read data (1 cycle)
    reg         pf_rd, pf_v;        // prefetch read issued (comb) / data in smq
    reg  [2:0]  pf_g;
    reg  [1:0]  pf_r, pf_rq;
    reg  [2:0]  win;                // SAD window (row group)
    reg  [3:0]  loc;                // pass within it (window 3: 7..11 no pass, chroma plane set-up)
    reg         s_act;              // SAD phase
    wire        s_iss = s_act && loc < 4'd7;    // a pass is issued
    wire        s_rd;               // read the next window's row group
    wire        luma = !win[2];
    // win[2] per block column k, for the left-sample select hl_d and the
    // DC / H prediction registers hd of that column (closure plan A4: win[2]
    // alone had 244 sinks, the SAD unit's in_tag[5] in the CP14 router
    // overuse list). Each copy toggles on its own value where win counts
    // 3 -> 4, so yosys does not merge the copies back into win[2]; they are
    // written wherever win is and always equal it.
    reg  [3:0]  win2_k;
    wire        w_last = luma ? loc == (win == 3'd3 ? 4'd11 : 4'd6) : loc == 4'd3;
    // plane lane steps (see the plane lanes below): reset, + base, + b << j
    // for lanes with x[j] set, row (write the row, + c)
    reg  [1:0]  prow;               // pl row
    reg         ps_r, ps_b, ps_j, ps_c, ps_ch;
    reg  [1:0]  ps_jn;
    // prefetch schedule (see the source store): window 0..2 loc 1..4 group
    // win + 1; window 3 loc 6..9 group 4, loc 10..11 group 5 rows 0..1;
    // window 4 loc 0..1 group 5 rows 2..3
    always @* begin
        pf_rd = 1'b0; pf_g = win + 1'b1; pf_r = loc[1:0] - 2'd1;
        if (ms == M_LOAD) begin
            // group 0: row r read back while row 4 + r is written
            pf_rd = sp_acc && lbeat[4:2] == 3'd1;
            pf_g = 3'd0;
            pf_r = lbeat[1:0];
        end else if (s_act)
            case (win)
                3'd0, 3'd1, 3'd2: pf_rd = loc >= 4'd1 && loc <= 4'd4;
                3'd3: begin
                    pf_rd = loc >= 4'd6;
                    pf_g = loc >= 4'd10 ? 3'd5 : 3'd4;
                    pf_r = loc[1:0] - 2'd2;
                end
                3'd4: begin
                    pf_rd = loc <= 4'd1;
                    pf_r = loc[1:0] + 2'd2;
                end
                default: ;
            endcase
    end
    always @(posedge clk) begin
        pf_v <= pf_rd;
        pf_rq <= pf_r;
        if (pf_rd) smq <= sm[{pf_g, pf_r}];
        if (pf_v && pf_rq == 2'd0) sgn[127:0] <= smq;
        if (pf_v && pf_rq == 2'd1) sgn[255:128] <= smq;
        if (pf_v && pf_rq == 2'd2) sgn[383:256] <= smq;
        if (pf_v && pf_rq == 2'd3) sgn[511:384] <= smq;
        if (s_rd) sg <= sgn;
    end

    // left neighbour columns (source): luma lc (sample y at lc[y]), chroma
    // lcb / lcr. They rotate by one row group per window (current group's
    // rows at [0..3]) and take the current MB's last column in, so after the
    // SAD phase they hold the next MB's left column.
    reg  [7:0]  lc [0:15];
    reg  [7:0]  lcb [0:7], lcr [0:7];

    // ================================================================ PAR (serial, 16 cycles)
    // Steps 0..7 (x = 7 - step): luma sums and H / V = sum (x + 1) d(x) as
    // running suffix sums (sh += d; H += sh), chroma H / V the same at steps
    // 4..7 (x = 3..0); step 8: the last H += sh; step 9: DC, b, c, a + 16;
    // step 10: plane bases a + 16 - 7b - 7c (chroma - 3b_c - 3c_c); steps
    // 10..15: luma plane lanes set to row 0.
    reg  [4:0]  pp;
    reg         par_done;
    wire        par_go = xs == X_DONE && !par_done;
    wire [2:0]  ppx = 3'd7 - pp[2:0];   // x of steps 0..7
    wire [1:0]  ppc = ppx[1:0];         // chroma x (steps 4..7)
    reg  [7:0]  tA, tB, tS, lA, lB, lS;
    reg  [7:0]  bA [0:1], bB [0:1], cA [0:1], cB [0:1];     // chroma top / left taps, [comp]
    reg  [63:0] ctc, clc;
    reg  [7:0]  ctlc;
    integer c0, i0;
    always @* begin
        tA = px(top, 8 + ppx);
        tB = ppx == 3'd7 ? tl[7:0] : px(top, 6 - ppx);
        tS = ppx == 3'd7 ? px(top, 7) : px(top, 6 - ppx);
        lA = lc[8 + ppx];
        lB = ppx == 3'd7 ? tl[7:0] : lc[6 - ppx];
        lS = ppx == 3'd7 ? lc[7] : lc[6 - ppx];
        for (c0 = 0; c0 < 2; c0 = c0 + 1) begin
            ctc = c0 ? ctop[127:64] : ctop[63:0];
            for (i0 = 0; i0 < 8; i0 = i0 + 1) clc[8*i0 +: 8] = c0 ? lcr[i0] : lcb[i0];
            ctlc = c0 ? tl[23:16] : tl[15:8];
            bA[c0] = px(ctc, 4 + ppc);
            bB[c0] = ppc == 2'd3 ? ctlc : px(ctc, 2 - ppc);
            cA[c0] = px(clc, 4 + ppc);
            cB[c0] = ppc == 2'd3 ? ctlc : px(clc, 2 - ppc);
        end
    end
    reg  [11:0] sm_t, sm_l;
    reg  signed [11:0] sh, sv;
    reg  signed [15:0] hH, hV;
    reg  signed [10:0] csh [0:1], csv [0:1];
    reg  signed [13:0] cH [0:1], cV [0:1];
    reg  [7:0]  l_dc;
    reg  signed [15:0] l_b, l_c;
    reg  signed [15:0] c_b [0:1], c_c [0:1];
    reg  signed [15:0] l_a, c_a [0:1];      // a + 16
    reg  signed [15:0] pb_l, pb_c [0:1];    // plane value at (0, 0)
    reg  signed [19:0] t5h, t5v;
    reg  signed [21:0] t34h, t34v;
    reg  [12:0] dcs16;
    integer c1, k1;
    always @(posedge clk) begin
        if (rst || mb_start) begin
            pp <= 5'd0;
            par_done <= 1'b0;
            sm_t <= 12'd0; sm_l <= 12'd0; sh <= 12'sd0; sv <= 12'sd0; hH <= 16'sd0; hV <= 16'sd0;
            for (c1 = 0; c1 < 2; c1 = c1 + 1) begin
                csh[c1] <= 11'sd0; csv[c1] <= 11'sd0; cH[c1] <= 14'sd0; cV[c1] <= 14'sd0;
            end
        end else if (par_go) begin
            pp <= pp + 1'b1;
            if (pp == 5'd15) par_done <= 1'b1;
            if (pp < 5'd8) begin
                sm_t <= sm_t + tA + tS;
                sm_l <= sm_l + lA + lS;
                sh <= sh + $signed({4'd0, tA}) - $signed({4'd0, tB});
                sv <= sv + $signed({4'd0, lA}) - $signed({4'd0, lB});
            end
            if (pp < 5'd9) begin
                hH <= hH + sh;
                hV <= hV + sv;
            end
            if (pp >= 5'd4 && pp < 5'd8)
                for (c1 = 0; c1 < 2; c1 = c1 + 1) begin
                    csh[c1] <= csh[c1] + $signed({3'd0, bA[c1]}) - $signed({3'd0, bB[c1]});
                    csv[c1] <= csv[c1] + $signed({3'd0, cA[c1]}) - $signed({3'd0, cB[c1]});
                end
            if (pp >= 5'd4 && pp < 5'd9)
                for (c1 = 0; c1 < 2; c1 = c1 + 1) begin
                    cH[c1] <= cH[c1] + csh[c1];
                    cV[c1] <= cV[c1] + csv[c1];
                end
            if (pp == 5'd9) begin
                // I16 DC: (A + B + 16) >> 5 as in dc4
                dcs16 = (top_av ? {1'b0, sm_t} : {1'b0, sm_l}) + (left_av ? {1'b0, sm_l} : {1'b0, sm_t}) + 13'd16;
                l_dc <= (top_av || left_av) ? dcs16[12:5] : 8'd128;
                t5h = (hH <<< 2) + hH + 32; t5v = (hV <<< 2) + hV + 32;
                l_b <= t5h >>> 6; l_c <= t5v >>> 6;
                l_a <= $signed({3'd0, {1'b0, px(top, 15)} + {1'b0, lc[15]}, 4'd0}) + 16'sd16;
                for (c1 = 0; c1 < 2; c1 = c1 + 1) begin
                    t34h = (cH[c1] <<< 5) + (cH[c1] <<< 1) + 32; t34v = (cV[c1] <<< 5) + (cV[c1] <<< 1) + 32;
                    c_b[c1] <= t34h >>> 6; c_c[c1] <= t34v >>> 6;
                end
                c_a[0] <= $signed({3'd0, {1'b0, px(ctop, 7)} + {1'b0, lcb[7]}, 4'd0}) + 16'sd16;
                c_a[1] <= $signed({3'd0, {1'b0, px(ctop, 15)} + {1'b0, lcr[7]}, 4'd0}) + 16'sd16;
            end
            if (pp == 5'd10) begin
                pb_l <= l_a - (l_b <<< 3) + l_b - (l_c <<< 3) + l_c;
                for (c1 = 0; c1 < 2; c1 = c1 + 1)
                    pb_c[c1] <= c_a[c1] - (c_b[c1] <<< 1) - c_b[c1] - (c_c[c1] <<< 1) - c_c[c1];
            end
        end
    end

    // ================================================================ SAD passes
    // Window win 0..3: luma group win, passes loc 0 I4x4 V, 1 H, 2 DC, 3 I16
    // V, 4 H, 5 DC, 6 plane (window 3: then 5 cycles without a pass, the
    // chroma plane set-up). Window 4..5: chroma group win - 4, loc 0 V, 1 H,
    // 2 DC, 3 plane. Tag {win, loc}. The prediction goes to the SAD unit
    // unregistered, a 3-way select (row abv, per-block / per-row hd, plane
    // pl, all registers) that folds into the PE subtractors' LUTs; the
    // window's row group sg is read in the cycle before its first pass.
    assign s_rd = (ms == M_LOAD && lbeat == 5'd24 && par_done) || (s_act && w_last && win != 3'd5);
    wire        c_v = loc == 4'd0 || (luma && loc == 4'd3);
    wire        c_p = luma ? loc == 4'd6 : loc == 4'd3;

    // V row: the row above the current group (I4x4: top row for group 0,
    // else the last source row of the previous group), the top row (I16,
    // loaded after the I4x4 DC unit has used the I4x4 row) or the chroma
    // top row
    reg  [127:0] abv;
    // H: left sample of row r for 4-column block k (I4x4: the left MB's
    // column or source column 4k - 1; I16: the left column; chroma: Cb for
    // k < 2, Cr for k >= 2)
    reg  [7:0]  hl [0:15];          // [4r + k]
    // hl_d: hl as in the passes other than I16 H (loc != 3), the left
    // samples of the DC units. Their result is used only before an I4x4
    // DC pass (loc 1), so the DC sums need no loc (timing, closure step 3:
    // loc -> hl select -> sum -> dc4 -> hd was the worst S1 path of run 4)
    reg  [7:0]  hl_d [0:15];
    integer r2, k2;
    always @*
        for (r2 = 0; r2 < 4; r2 = r2 + 1)
            for (k2 = 0; k2 < 4; k2 = k2 + 1) begin
                if (win2_k[k2])
                    hl_d[4*r2 + k2] = k2 < 2 ? lcb[r2] : lcr[r2];
                else if (k2 == 0)
                    hl_d[4*r2 + k2] = lc[r2];
                else
                    hl_d[4*r2 + k2] = sg[128*r2 + 32*k2 - 8 +: 8];
                hl[4*r2 + k2] = !win2_k[k2] && loc == 4'd3 ? lc[r2] : hl_d[4*r2 + k2];
            end
    // DC: four dc4 units, block column k (I4x4: top from abv, left from hl;
    // chroma: component k[1], block {group, k[0]}, the 8.3.4.1-3 rules).
    // hd: the H / DC prediction of the next pass, row r, block column k:
    // the DC units' output in the pass before a DC pass (loc 1), the I16 DC
    // before I16 DC (loc 4), else hl
    reg  [7:0]  hd [0:15];          // [4r + k]
    reg  [9:0]  d_st, d_sl;
    reg         d_t, d_l;
    reg  [1:0]  d_b;
    integer k3, r3;
    always @(posedge clk)
        for (k3 = 0; k3 < 4; k3 = k3 + 1) begin
            d_st = px(abv, 4*k3) + px(abv, 4*k3 + 1) + px(abv, 4*k3 + 2) + px(abv, 4*k3 + 3);
            d_sl = hl_d[k3] + hl_d[4 + k3] + hl_d[8 + k3] + hl_d[12 + k3];
            d_b = {win[0], k3[0]};
            if (!win2_k[k3]) begin
                d_t = win != 3'd0 || top_av;
                d_l = k3 != 0 || left_av;
            end else if (d_b == 2'd1) begin
                d_t = top_av; d_l = !top_av && left_av;
            end else if (d_b == 2'd2) begin
                d_t = !left_av && top_av; d_l = left_av;
            end else begin
                d_t = top_av; d_l = left_av;
            end
            for (r3 = 0; r3 < 4; r3 = r3 + 1)
                hd[4*r3 + k3] <= loc == 4'd1 ? dc4(d_st, d_sl, d_t, d_l) : !win2_k[k3] && loc == 4'd4 ? l_dc : hl[4*r3 + k3];
        end

    // plane rows: 16 lanes, each an accumulator of the plane value
    // a + 16 + b(x - 7) + c(y - 7) of its column x (chroma: Cb lanes 0..7, Cr
    // 8..15, x = lane mod 8): set to row 0 by reset, + (value at x = 0),
    // + b << j for x[j] (j = 0..3, chroma 0..2); then per row: Clip1(>> 5)
    // into pl (row r at [128r]), + c. Luma during PAR and rows 0..15 in the 4
    // cycles before each window's plane pass; chroma set up after the last
    // luma row (window 3, no passes), rows 0..7 likewise.
    reg  [511:0] pl;
    reg  signed [15:0] pacc [0:15];
    reg  signed [15:0] pop [0:1];   // operand of the step, lanes 0..7 / 8..15
    reg  [127:0] prw;               // the row being written
    integer k4;
    always @* begin
        for (k4 = 0; k4 < 2; k4 = k4 + 1)
            if (ps_b)
                pop[k4] = ps_ch ? pb_c[k4] : pb_l;
            else if (ps_j)
                pop[k4] = (ps_ch ? c_b[k4] : l_b) <<< ps_jn;
            else
                pop[k4] = ps_ch ? c_c[k4] : l_c;
        for (k4 = 0; k4 < 16; k4 = k4 + 1)
            prw[8*k4 +: 8] = clip5({pacc[k4][15], pacc[k4]});
    end
`ifdef PACC_DSP
    // `PACC_DSP` (define; default off = the fabric accumulators below): the
    // 16 lanes in 8 DSP48E1 (TWO24 accumulate, P = pacc), s1_pacc below
    wire [255:0] pacc_q;
    s1_pacc u_pacc (
        .clk(clk), .ps_r(ps_r), .ps_b(ps_b), .ps_j(ps_j), .ps_c(ps_c), .ps_jn(ps_jn),
        .pop0(pop[0]), .pop1(pop[1]), .pacc_q(pacc_q));
    always @*
        for (k4 = 0; k4 < 16; k4 = k4 + 1)
            pacc[k4] = pacc_q[16*k4 +: 16];
    always @(posedge clk) begin
`else
    always @(posedge clk) begin
        for (k4 = 0; k4 < 16; k4 = k4 + 1)
            if (ps_r)
                pacc[k4] <= 16'sd0;
            else if (ps_b || ps_c || (ps_j && k4[ps_jn]))
                pacc[k4] <= pacc[k4] + pop[k4 / 8];
`endif
        if (ps_c)
            case (prow)
                2'd0: pl[127:0] <= prw;
                2'd1: pl[255:128] <= prw;
                2'd2: pl[383:256] <= prw;
                default: pl[511:384] <= prw;
            endcase
    end

    // prediction of the pass (the SAD unit's b operand, registered)
    reg  [511:0] gb;
    integer r5, x5;
    always @*
        for (r5 = 0; r5 < 4; r5 = r5 + 1)
            for (x5 = 0; x5 < 16; x5 = x5 + 1)
                gb[128*r5 + 8*x5 +: 8] = c_p ? pl[128*r5 + 8*x5 +: 8] : c_v ? abv[8*x5 +: 8] : hd[4*r5 + x5/4];
    // plane lane steps
    always @* begin
        ps_r = 1'b0; ps_b = 1'b0; ps_j = 1'b0; ps_c = 1'b0; ps_ch = 1'b0; ps_jn = 2'd0;
        if (par_go) begin
            ps_r = pp == 5'd10;
            ps_b = pp == 5'd11;
            ps_j = pp >= 5'd12;
            ps_jn = pp[1:0];
        end else if (s_act) begin
            ps_ch = win[2] || (win == 3'd3 && loc >= 4'd6);
            ps_r = win == 3'd3 && loc == 4'd6;
            ps_b = win == 3'd3 && loc == 4'd7;
            ps_j = win == 3'd3 && loc >= 4'd8 && loc <= 4'd10;
            ps_jn = loc[1:0];
            ps_c = luma ? (loc >= 4'd2 && loc <= 4'd5) || loc == 4'd11 : loc <= 4'd2 || (win == 3'd4 && loc == 4'd3);
        end
    end
    wire        s_v;
    wire [47:0] s_grp;
    wire [13:0] s_tot;
    wire [5:0]  s_tag;
    s1_sad64 #(.TW(6)) u_sad (
        .clk(clk), .rst(rst), .in_valid(s_iss), .in_a(sg), .in_b(gb), .in_tag({win, loc[2:0]}),
        .out_valid(s_v), .out_grp(s_grp), .out_total(s_tot), .out_tag(s_tag));

    // results
    reg  [11:0] i4sad [0:47];       // [mode * 16 + blk]
    reg  [15:0] acc [0:7];          // I16 V/H/DC/plane, chroma DC/H/V/plane SAD
    reg  [5:0]  nres;
    wire [2:0]  t_win = s_tag[5:3], t_loc = s_tag[2:0];
    reg  [2:0]  t_ai;
    always @*
        if (!t_win[2])
            t_ai = {1'b0, t_loc[1:0] + 2'd1};       // loc 3..6 -> I16 mode 0..3
        else
            case (t_loc[1:0])
                2'd0:    t_ai = 3'd6;               // V
                2'd1:    t_ai = 3'd5;               // H
                2'd2:    t_ai = 3'd4;               // DC
                default: t_ai = 3'd7;               // plane
            endcase
    integer k5;
    always @(posedge clk) begin
        if (mb_start) begin
            nres <= 6'd0;
            for (k5 = 0; k5 < 8; k5 = k5 + 1) acc[k5] <= 16'd0;
        end else if (s_v) begin
            nres <= nres + 1'b1;
            if (!t_win[2] && t_loc < 3'd3)
                // index = {t_loc, blk_of(k5, t_win)}, written out: Verilator
                // 5.032 fails (V3Delayed internal error) on a function call
                // in the index of a non-blocking write inside a loop
                for (k5 = 0; k5 < 4; k5 = k5 + 1)
                    i4sad[{t_loc[1:0], t_win[1], k5[1], t_win[0], k5[0]}] <= s_grp[12*k5 +: 12];
            else
                acc[t_ai] <= acc[t_ai] + s_tot;
        end
    end

    // ---------------------------------------------------------------- decision
    reg  [8:0]  mctx [0:127];       // per MB column: {I4x4, modes of blocks 10, 11, 14, 15}
    reg  [8:0]  lctx;               // left MB: {I4x4, modes of blocks 5, 7, 13, 15}
    reg  [8:0]  tctx;
    reg  [4:0]  db;                 // block in DEC
    reg  [31:0] chm;                // chosen I4x4 modes
    reg  [21:0] cost4, cost16, costc;
    assign mb_cost4 = cost4;
    assign mb_cost16 = cost16;
    reg  [1:0]  m16, mc;
    // The I4x4 decision of a block depends on the decisions before it only
    // through the predicted mode pm (0..2). So the block's choice for each
    // possible pm (costs SAD + lambda bits, availability, the <= ties) is
    // computed one cycle ahead into dbm / dbc, and the block-to-block
    // recurrence is only chm -> neighbour modes -> pm -> select -> chm
    // (timing, D9: no adder or compare in the loop; no cycle added).
    reg  [4:0]  nb;                 // block whose choices are computed (DEC next / first):
                                    // db + 1 in DEC, else 0; a register (set with db below)
    reg  [1:0]  nbx, nby;
    reg         nok0, nok1;
    reg  [16:0] nc1 [0:2], nc4 [0:2];       // SAD_k + lambda1 / + lambda4 (16 SAD + lambda bits <= 65280 + 5340)
    reg  [16:0] nv [0:2];
    reg  [1:0]  nbm [0:2];
    reg  [16:0] nbc [0:2];
    reg  [1:0]  dbm [0:2];
    reg  [16:0] dbc [0:2];
    integer kp, kq;
    always @* begin
        nbx = bx_of(nb[3:0]); nby = by_of(nb[3:0]);
        nok0 = nby != 2'd0 || top_av;
        nok1 = nbx != 2'd0 || left_av;
        for (kq = 0; kq < 3; kq = kq + 1) begin
            nc1[kq] = {1'd0, i4sad[{kq[1:0], nb[3:0]}], 4'd0} + lam1[16:0];
            nc4[kq] = {1'd0, i4sad[{kq[1:0], nb[3:0]}], 4'd0} + lam4[16:0];
        end
        for (kp = 0; kp < 3; kp = kp + 1) begin
            for (kq = 0; kq < 3; kq = kq + 1) nv[kq] = kp == kq ? nc1[kq] : nc4[kq];
            nbm[kp] = 2'd2; nbc[kp] = nv[2];
            if (nok1 && nv[1] <= nbc[kp]) begin nbm[kp] = 2'd1; nbc[kp] = nv[1]; end
            if (nok0 && nv[0] <= nbc[kp]) begin nbm[kp] = 2'd0; nbc[kp] = nv[0]; end
        end
    end
    always @(posedge clk)
        if ((ms == M_SAD && nres == 6'd36) || ms == M_DEC)
            for (kp = 0; kp < 3; kp = kp + 1) begin
                dbm[kp] <= nbm[kp];
                dbc[kp] <= nbc[kp];
            end
    // current block (comb)
    reg  [1:0]  dx, dy, ml, mt, pm, bm;
    reg         nl, nt;
    reg  [16:0] bc, bc_r;
    always @* begin
        dx = bx_of(db[3:0]); dy = by_of(db[3:0]);
        nl = 1'b0; nt = 1'b0;
        if (dx != 2'd0) ml = chm[2*blk_of(dx - 1'b1, dy) +: 2];
        else if (!left_av) begin ml = 2'd2; nl = 1'b1; end
        else ml = lctx[8] ? lctx[2*dy +: 2] : 2'd2;
        if (dy != 2'd0) mt = chm[2*blk_of(dx, dy - 1'b1) +: 2];
        else if (!top_av) begin mt = 2'd2; nt = 1'b1; end
`ifdef S1_BROKEN_PM
        else mt = 2'd2;             // deliberately broken: ignores the top MB's I4x4 modes
`else
        else mt = tctx[8] ? tctx[2*dx +: 2] : 2'd2;
`endif
        pm = (nl || nt) ? 2'd2 : (ml < mt ? ml : mt);
        bm = pm == 2'd0 ? dbm[0] : pm == 2'd1 ? dbm[1] : dbm[2];
        bc = pm == 2'd0 ? dbc[0] : pm == 2'd1 ? dbc[1] : dbc[2];
    end
    // I16 and chroma minima, one mode per cycle (DEC cycles 0..3, mode
    // 3 - db): an available mode replaces the best so far on <=, so the
    // lowest mode number wins ties
    wire [1:0]  mk = 2'd3 - db[1:0];
    wire [21:0] k16 = {2'd0, acc[{1'b0, mk}], 4'd0} + (mk[1] ? lam5 : lam3);
    wire [21:0] kc = {2'd0, acc[{1'b1, mk}], 4'd0} + (mk == 2'd0 ? lam1 : mk == 2'd3 ? lam5 : lam3);
    wire        a16 = mk == 2'd0 ? top_av : mk == 2'd1 ? left_av : mk == 2'd2 ? 1'b1 : top_av && left_av;
    wire        ac = mk == 2'd0 ? 1'b1 : mk == 2'd1 ? left_av : mk == 2'd2 ? top_av : top_av && left_av;

    // ---------------------------------------------------------------- MB FSM
    // cx / cy at the last column / row, registered: they change at the frame
    // command and at a record transfer, >= 40 cycles before M_OUT uses them
    reg         x_last, y_last;
    always @(posedge clk) begin
        x_last <= cx == f_w - 1'b1;
        y_last <= cy == f_h - 1'b1;
    end
    assign mb_start = (f_act && ms == M_OUT && mb_valid && mb_ready && !(x_last && y_last))
                      || (frm_valid && frm_ready);
    integer r6;
    always @(posedge clk) begin
        if (rst) begin
            f_act <= 1'b0;
            ms <= M_LOAD;
            mb_valid <= 1'b0;
            n_g <= 16'd0;
            done_cnt <= 16'd0;
            s_act <= 1'b0;
            nb <= 5'd0;
        end else begin
            if (s2_mbdone) done_cnt <= done_cnt + 1'b1;
            if (frm_valid && frm_ready) begin
                f_act <= 1'b1;
                f_w <= frm_mbw; f_h <= frm_mbh; f_qp <= frm_qp;
                lam1 <= lam16(frm_qp);
                lam3 <= {11'd0, lam16(frm_qp)} + {10'd0, lam16(frm_qp), 1'b0};
                lam4 <= {9'd0, lam16(frm_qp), 2'b00};
                lam5 <= {11'd0, lam16(frm_qp)} + {9'd0, lam16(frm_qp), 2'b00};
                cx <= 7'd0; cy <= 7'd0;
            end
            if (f_act)
                case (ms)
                    M_LOAD: begin
                        if (sp_acc) lbeat <= lbeat + 1'b1;
                        if (lbeat == 5'd24 && par_done) begin
                            ms <= M_SAD;
                            s_act <= 1'b1;
                            win <= 3'd0; loc <= 4'd0;
                            win2_k <= 4'd0;
                            prow <= 2'd0;
                            abv <= top;
                            tctx <= mctx[cx];
                        end
                    end
                    M_SAD: begin
                        if (s_act) begin
                            loc <= w_last ? 4'd0 : loc + 1'b1;
                            if (w_last) begin
                                win <= win + 1'b1;
`ifdef S1_BROKEN_WIN2
                                // bench self-test (sim/h264/ipred_broken.py): copy k never set
                                win2_k <= win2_k ^ ({4{win[1:0] == 2'd3}} & ~(4'd1 << `S1_BROKEN_WIN2));
`else
                                win2_k <= win2_k ^ {4{win[1:0] == 2'd3}};
`endif
                                if (win == 3'd5) s_act <= 1'b0;
                            end
                        end
                        if (nres == 6'd36) begin
                            ms <= M_DEC;
                            db <= 5'd0;
                            nb <= 5'd1;
                            cost4 <= lam1;
                            cost16 <= {22{1'b1}};
                            costc <= {22{1'b1}};
                        end
                    end
                    M_DEC: begin
                        // I4x4 cost: the block's best cost added one cycle later (off the mode recurrence)
                        if (!db[4]) begin
                            chm[2*db[3:0] +: 2] <= bm;
                            bc_r <= bc;
                        end
                        if (db != 5'd0) cost4 <= cost4 + {5'd0, bc_r};
                        if (db < 5'd4) begin
                            if (a16 && k16 <= cost16) begin cost16 <= k16; m16 <= mk; end
                            if (ac && kc <= costc) begin costc <= kc; mc <= mk; end
                        end
                        db <= db + 1'b1;
                        nb <= db + 5'd2;
                        if (db == 5'd16) begin
                            ms <= M_FIN;
                            nb <= 5'd0;
                        end
                    end
                    M_FIN: begin
                        mb_valid <= 1'b1;
                        mb_x <= cx; mb_y <= cy; mb_qp <= f_qp;
                        mb_i16 <= cost16 < cost4;
                        mb_i4modes <= cost16 < cost4 ? 32'haaaaaaaa : chm;
                        mb_i16mode <= m16;
                        mb_cmode <= mc;
                        ms <= M_OUT;
                    end
                    M_OUT:
                        if (mb_valid && mb_ready) begin
                            mb_valid <= 1'b0;
                            n_g <= n_g + 1'b1;
                            mctx[cx] <= {!mb_i16 && !mb_inter, mb_i4modes[31:30], mb_i4modes[29:28], mb_i4modes[23:22], mb_i4modes[21:20]};
                            lctx <= {!mb_i16 && !mb_inter, mb_i4modes[31:30], mb_i4modes[27:26], mb_i4modes[15:14], mb_i4modes[11:10]};
                            if (x_last) begin
                                cx <= 7'd0;
                                cy <= cy + 1'b1;
                                if (y_last) f_act <= 1'b0;
                            end else
                                cx <= cx + 1'b1;
                        end
                    default: ms <= M_LOAD;
                endcase
            if (mb_start) begin
                ms <= M_LOAD;
                lbeat <= 5'd0;
            end
        end
        // window ends and the I16 V row: abv, left-column rotation
        if (s_act && luma && loc == 3'd1)
            abv <= top;
        if (s_act && w_last) begin
            abv <= win < 3'd3 ? sg[511:384] : ctop;
            if (luma) begin
                for (r6 = 0; r6 < 12; r6 = r6 + 1) lc[r6] <= lc[r6 + 4];
                for (r6 = 0; r6 < 4; r6 = r6 + 1) lc[12 + r6] <= sg[128*r6 + 120 +: 8];
            end else begin
                for (r6 = 0; r6 < 4; r6 = r6 + 1) begin
                    lcb[r6] <= lcb[r6 + 4]; lcr[r6] <= lcr[r6 + 4];
                    lcb[4 + r6] <= sg[128*r6 + 56 +: 8];
                    lcr[4 + r6] <= sg[128*r6 + 120 +: 8];
                end
            end
        end
        if (ps_c) prow <= prow + 1'b1;
    end

`ifdef SIM
    wire [31:0] e_frm, e_sp, e_mb;
    vr_check #(.W(20), .NAME("s1.frm")) u_chk_frm (
        .clk(clk), .rst(rst), .valid(frm_valid), .ready(frm_ready), .data({frm_mbw, frm_mbh, frm_qp}),
        .error(), .n_err(e_frm), .n_xfer());
    vr_check #(.W(128), .NAME("s1.sp")) u_chk_sp (
        .clk(clk), .rst(rst), .valid(sp_valid), .ready(sp_ready), .data(sp_data),
        .error(), .n_err(e_sp), .n_xfer());
    vr_check #(.W(57), .NAME("s1.mb")) u_chk_mb (
        .clk(clk), .rst(rst), .valid(mb_valid), .ready(mb_ready),
        .data({mb_x, mb_y, mb_i16, mb_i4modes, mb_i16mode, mb_cmode, mb_qp}), .error(), .n_err(e_mb), .n_xfer());
    wire [31:0] sim_n_err = e_frm + e_sp + e_mb;
`endif
endmodule

// s1_pacc: s1_intra's 16 plane-lane accumulators in DSP48E1 (`PACC_DSP`), cycle for
// cycle the fabric version in s1_intra:
//   ps_r:                          pacc <= 0           (RSTP: priority over CEP and the add)
//   ps_b || ps_c || ps_j && k[jn]: pacc <= pacc + pop  (lanes 0..7: pop0, 8..15: pop1)
//   else                           pacc <= pacc
// DSP d (TWO24, 24-bit lanes, the 16-bit operand sign-extended) holds lane d (low,
// pop0) and lane d + 8 (high, pop1). Their enables differ only in a j step with
// jn = 3 (bit 3 of the lane index), where lane d + 8 adds and lane d must not: the
// DSP's CEP is the OR of the two, and lane d adds 0 in that step (one shared gate on
// pop0, not one per lane). A lane's low 16 bits are pacc modulo 2^16.
// Bench self-test: `S1_BROKEN_PACC` drops the zero gate on pop0 (lanes 0..7 add in
// a jn = 3 step).
module s1_pacc (
    input              clk,
    input              ps_r, ps_b, ps_j, ps_c,
    input       [1:0]  ps_jn,
    input       [15:0] pop0, pop1,
    output     [255:0] pacc_q
);
    wire        j3 = ps_j && ps_jn == 2'd3 && !ps_b && !ps_c;     // lanes 0..7 hold, 8..15 add
`ifdef S1_BROKEN_PACC
    wire [15:0] op0 = pop0;
`else
    wire [15:0] op0 = j3 ? 16'd0 : pop0;
`endif
    genvar d;
    generate
        for (d = 0; d < 8; d = d + 1) begin : g_dsp
            localparam [3:0] K = d;     // K[3] = 0
            wire        cep = ps_b || ps_c || (ps_j && (ps_jn == 2'd3 || K[ps_jn]));
            wire [47:0] p;
            s1_pacc_dsp u_dsp (
                .clk(clk), .rstp(ps_r), .cep(cep),
                .ab({{8{pop1[15]}}, pop1, {8{op0[15]}}, op0}), .p(p));
            assign pacc_q[16*d +: 16] = p[15:0];
            assign pacc_q[16*(d + 8) +: 16] = p[39:24];
        end
    endgenerate
endmodule

// s1_pacc_dsp: thin wrapper of one DSP48E1 as two independent 24-bit accumulators
// (USE_SIMD TWO24, no multiplier): P <= RSTP ? 0 : CEP ? P + A:B : P, lane k at
// [24k +: 24], no carry between lanes. OPMODE Z = P, Y = 0, X = A:B; ALUMODE 0000.
// Only P is registered (PREG = 1), A/B combinational; RSTP the synchronous clear
// (DSP48E1: RSTP has priority over CEP).
module s1_pacc_dsp (
    input         clk,
    input         rstp,
    input         cep,
    input  [47:0] ab,
    output [47:0] p
);
    DSP48E1 #(
        .USE_SIMD("TWO24"), .USE_MULT("NONE"), .USE_DPORT("FALSE"),
        .AREG(0), .ACASCREG(0), .BREG(0), .BCASCREG(0), .CREG(0), .PREG(1),
        .MREG(0), .ADREG(0), .DREG(0),
        .OPMODEREG(0), .ALUMODEREG(0), .INMODEREG(0), .CARRYINREG(0), .CARRYINSELREG(0),
        .A_INPUT("DIRECT"), .B_INPUT("DIRECT"), .USE_PATTERN_DETECT("NO_PATDET")
    ) u_dsp (
        .CLK(clk),
        .A(ab[47:18]), .B(ab[17:0]), .C(48'd0), .D(25'd0),
        .OPMODE(7'b0100011),                    // Z = P, Y = 0, X = A:B
        .ALUMODE(4'b0000),
        .INMODE(5'b00000), .CARRYIN(1'b0), .CARRYINSEL(3'b000),
        .CEA1(1'b0), .CEA2(1'b0), .CEB1(1'b0), .CEB2(1'b0), .CEC(1'b0), .CEP(cep),
        .CEM(1'b0), .CEAD(1'b0), .CED(1'b0), .CEALUMODE(1'b0), .CECTRL(1'b0),
        .CECARRYIN(1'b0), .CEINMODE(1'b0),
        .RSTA(1'b0), .RSTB(1'b0), .RSTC(1'b0), .RSTM(1'b0), .RSTP(rstp), .RSTD(1'b0),
        .RSTCTRL(1'b0), .RSTALLCARRYIN(1'b0), .RSTALUMODE(1'b0), .RSTINMODE(1'b0),
        .ACIN(30'd0), .BCIN(18'd0), .PCIN(48'd0), .CARRYCASCIN(1'b0), .MULTSIGNIN(1'b0),
        .P(p), .PCOUT(), .ACOUT(), .BCOUT(), .CARRYOUT(), .CARRYCASCOUT(), .MULTSIGNOUT(),
        .OVERFLOW(), .UNDERFLOW(), .PATTERNDETECT(), .PATTERNBDETECT()
    );
endmodule
