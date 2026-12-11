// s1_intra: S1 intra analysis and mode decision of the mode A core
// (Phase 6b R3; docs/h264-core.md sections 1, 2, 3; D3, D4, D9).
//
// Per MB, on SOURCE pixels (D4): the top neighbours of the MB (top row,
// top-left) are the reconstructed row above (context store, exact), every
// other neighbour is the source (inside the MB, and the left MB's last
// column, kept from the previous MB's array). Costs are SAD (D3) from the
// shared 64-PE SAD unit (s1_sad64) plus lambda * mode-signalling bits,
// lambda = LAMBDA16[QP] / 16. Bit-exact with sim/h264/models/intra.py
// decide_mb() (see its docstring for the costs and the tie-breaking).
//
//   LOAD   24 source beats (16 luma rows, 8 chroma rows {Cr, Cb}) into the
//          current-MB array; meanwhile the top row is read from the
//          context store once S2 has reconstructed the MB above
//          (s2_mbdone count)
//   PAR    I16 / chroma DC and plane terms (3 cycles)
//   SAD    36 SAD-unit passes of 4 rows x 16 samples: I4x4 V/H/DC x 4
//          block rows (12), I16 V/H/DC/plane x 4 (16), chroma DC/H/V/plane
//          x 2 (8); results come back tagged
//   DEC    I4x4 per block in luma4x4BlkIdx order (predicted mode from the
//          modes chosen so far, the left MB's and the top MB's), one block
//          per cycle; I16 and chroma minima; I16 iff cost16 < cost4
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
    output reg [5:0]  mb_qp
);
    function [1:0] bx_of; input [3:0] b; bx_of = {b[2], b[0]}; endfunction
    function [1:0] by_of; input [3:0] b; by_of = {b[3], b[1]}; endfunction
    function [3:0] blk_of; input [1:0] x, y; blk_of = {y[1], x[1], y[0], x[0]}; endfunction
    function [7:0] px; input [127:0] v; input integer k; px = v[8*k +: 8]; endfunction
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
    function [7:0] dc4;
        input [9:0] st, sl;
        input       t, l;
        begin
            if (t && l)      dc4 = ({1'b0, st} + sl + 11'd4) >> 3;
            else if (t)      dc4 = (st + 10'd2) >> 2;
            else if (l)      dc4 = (sl + 10'd2) >> 2;
            else             dc4 = 8'd128;
        end
    endfunction
    function [7:0] clip5;           // Clip1(v >> 5)
        input signed [16:0] v;
        clip5 = v < 0 ? 8'd0 : v > 17'sd8191 ? 8'd255 : v[12:5];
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

    localparam M_LOAD = 3'd0, M_PAR = 3'd1, M_SAD = 3'd2, M_DEC = 3'd3, M_FIN = 3'd4, M_OUT = 3'd5;
    reg  [2:0]  ms;
    reg  [4:0]  lbeat;
    reg  [127:0] Y [0:15];
    reg  [127:0] C [0:7];
    reg  [7:0]  ls_y [0:15];        // left MB's source column
    reg  [7:0]  ls_cb [0:7], ls_cr [0:7];
    assign sp_ready = f_act && ms == M_LOAD && lbeat != 5'd24;
    wire        sp_acc = sp_valid && sp_ready;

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
    wire        mb_start;           // new MB: LOAD begins

    always @(posedge clk) begin
        if (rst) begin
            xs <= X_DONE;
            rp_v <= {CX_LAT{1'b0}};
        end else begin
            rp_v <= {rp_v[CX_LAT-2:0], cxr_en};
            if (mb_start) begin
                rk <= 2'd0;
                rgot <= 3'd0;
                xs <= X_WAIT;
            end else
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

    // ---------------------------------------------------------------- source load
    always @(posedge clk) begin
        if (sp_acc) begin
            if (lbeat < 5'd16) begin
                Y[lbeat[3:0]] <= sp_data;
                ls_y[lbeat[3:0]] <= Y[lbeat[3:0]][127:120];
            end else begin
                C[lbeat[2:0]] <= sp_data;
                ls_cb[lbeat[2:0]] <= C[lbeat[2:0]][63:56];
                ls_cr[lbeat[2:0]] <= C[lbeat[2:0]][127:120];
            end
        end
    end

    // ---------------------------------------------------------------- MB parameters (I16, chroma)
    reg  [127:0] lcol;              // ls_y packed, sample y at [8y]
    reg  [63:0]  lcb, lcr;
    integer k1;
    always @* begin
        for (k1 = 0; k1 < 16; k1 = k1 + 1) lcol[8*k1 +: 8] = ls_y[k1];
        for (k1 = 0; k1 < 8; k1 = k1 + 1) begin lcb[8*k1 +: 8] = ls_cb[k1]; lcr[8*k1 +: 8] = ls_cr[k1]; end
    end
    reg  [11:0] s_t, s_l;
    reg  signed [15:0] h_acc, v_acc;
    reg  [63:0] ct, cl;
    reg  [7:0]  ctl;
    reg  [9:0]  cs [0:7];
    reg  signed [15:0] ch [0:1], cv [0:1];
    reg  [8:0]  ca0 [0:1];
    integer c2, k2;
    always @* begin
        s_t = 0; s_l = 0; h_acc = 0; v_acc = 0;
        for (k2 = 0; k2 < 16; k2 = k2 + 1) begin
            s_t = s_t + px(top, k2);
            s_l = s_l + px(lcol, k2);
        end
        for (k2 = 0; k2 < 8; k2 = k2 + 1) begin
            h_acc = h_acc + cmul($signed({8'd0, px(top, 8 + k2)})
                    - $signed({8'd0, (k2 == 7) ? tl[7:0] : px(top, 6 - k2)}), k2 + 1);
            v_acc = v_acc + cmul($signed({8'd0, px(lcol, 8 + k2)})
                    - $signed({8'd0, (k2 == 7) ? tl[7:0] : px(lcol, 6 - k2)}), k2 + 1);
        end
        for (c2 = 0; c2 < 2; c2 = c2 + 1) begin
            ct = c2 ? ctop[127:64] : ctop[63:0];
            cl = c2 ? lcr : lcb;
            ctl = c2 ? tl[23:16] : tl[15:8];
            cs[4*c2+0] = px(ct, 0) + px(ct, 1) + px(ct, 2) + px(ct, 3);
            cs[4*c2+1] = px(ct, 4) + px(ct, 5) + px(ct, 6) + px(ct, 7);
            cs[4*c2+2] = px(cl, 0) + px(cl, 1) + px(cl, 2) + px(cl, 3);
            cs[4*c2+3] = px(cl, 4) + px(cl, 5) + px(cl, 6) + px(cl, 7);
            ch[c2] = 0; cv[c2] = 0;
            for (k2 = 0; k2 < 4; k2 = k2 + 1) begin
                ch[c2] = ch[c2] + cmul($signed({8'd0, px(ct, 4 + k2)})
                        - $signed({8'd0, (k2 == 3) ? ctl : px(ct, 2 - k2)}), k2 + 1);
                cv[c2] = cv[c2] + cmul($signed({8'd0, px(cl, 4 + k2)})
                        - $signed({8'd0, (k2 == 3) ? ctl : px(cl, 2 - k2)}), k2 + 1);
            end
            ca0[c2] = px(ct, 7) + px(cl, 7);
        end
    end
    reg  [1:0]  pst;                // PAR step
    reg  [11:0] l_st, l_sl;
    reg  signed [15:0] l_H, l_V, l_b, l_c, l_a;
    reg  [8:0]  l_a0;
    reg  [7:0]  l_dc;
    reg  signed [15:0] l_rb [0:15], l_cb [0:15];
    reg  [9:0]  c_s [0:7];
    reg  signed [15:0] c_H [0:1], c_V [0:1], c_b [0:1], c_c [0:1], c_a [0:1];
    reg  [8:0]  c_a0 [0:1];
    reg  [7:0]  c_dc [0:7];
    reg  signed [15:0] c_rb [0:15], c_cb [0:15];
    reg  signed [19:0] t5h, t5v;
    reg  signed [21:0] t34h, t34v;
    integer c3, k3;
    always @(posedge clk) begin
        if (ms == M_PAR && pst == 2'd0) begin
            l_st <= s_t; l_sl <= s_l; l_H <= h_acc; l_V <= v_acc;
            l_a0 <= px(top, 15) + px(lcol, 15);
            for (c3 = 0; c3 < 2; c3 = c3 + 1) begin
                for (k3 = 0; k3 < 4; k3 = k3 + 1) c_s[4*c3+k3] <= cs[4*c3+k3];
                c_H[c3] <= ch[c3]; c_V[c3] <= cv[c3]; c_a0[c3] <= ca0[c3];
            end
        end
        if (ms == M_PAR && pst == 2'd1) begin
            if (top_av && left_av) l_dc <= ({1'b0, l_st} + l_sl + 13'd16) >> 5;
            else if (top_av)       l_dc <= (l_st + 12'd8) >> 4;
            else if (left_av)      l_dc <= (l_sl + 12'd8) >> 4;
            else                   l_dc <= 8'd128;
            t5h = (l_H <<< 2) + l_H + 32; t5v = (l_V <<< 2) + l_V + 32;
            l_b <= t5h >>> 6; l_c <= t5v >>> 6;
            l_a <= $signed({3'd0, l_a0, 4'd0}) + 16'sd16;
            for (c3 = 0; c3 < 2; c3 = c3 + 1) begin
                c_dc[4*c3+0] <= dc4(c_s[4*c3+0], c_s[4*c3+2], top_av, left_av);
                c_dc[4*c3+1] <= top_av ? dc4(c_s[4*c3+1], 10'd0, 1'b1, 1'b0) : dc4(10'd0, c_s[4*c3+2], 1'b0, left_av);
                c_dc[4*c3+2] <= left_av ? dc4(10'd0, c_s[4*c3+3], 1'b0, 1'b1) : dc4(c_s[4*c3+0], 10'd0, top_av, 1'b0);
                c_dc[4*c3+3] <= dc4(c_s[4*c3+1], c_s[4*c3+3], top_av, left_av);
                t34h = (c_H[c3] <<< 5) + (c_H[c3] <<< 1) + 32; t34v = (c_V[c3] <<< 5) + (c_V[c3] <<< 1) + 32;
                c_b[c3] <= t34h >>> 6; c_c[c3] <= t34v >>> 6;
                c_a[c3] <= $signed({3'd0, c_a0[c3], 4'd0}) + 16'sd16;
            end
        end
        if (ms == M_PAR && pst == 2'd2) begin
            for (k3 = 0; k3 < 16; k3 = k3 + 1) begin
                l_rb[k3] <= l_a + cmul(l_c, k3 - 7);
                l_cb[k3] <= cmul(l_b, k3 - 7);
            end
            for (c3 = 0; c3 < 2; c3 = c3 + 1)
                for (k3 = 0; k3 < 8; k3 = k3 + 1) begin
                    c_rb[8*c3+k3] <= c_a[c3] + cmul(c_c[c3], k3 - 3);
                    c_cb[8*c3+k3] <= cmul(c_b[c3], k3 - 3);
                end
        end
    end

    // ---------------------------------------------------------------- SAD passes
    // op 0..11 I4x4 (mode op/4: V, H, DC; block row op%4), 12..27 I16
    // (mode (op-12)/4, rows 4g..), 28..35 chroma (mode (op-28)/2: DC, H, V,
    // plane; rows 4g.., Cb in columns 0..7, Cr in 8..15)
    reg  [5:0]  op;
    reg  [511:0] ga, gb;            // generated source / prediction (comb)
    reg  [1:0]  g, gm;
    reg  [3:0]  rowi;
    reg  [31:0] t4;
    reg  [7:0]  lft, dcv;
    reg  [9:0]  sumt, suml;
    reg         tav, lav;
    reg  [3:0]  col;
    reg         cmp;
    reg  [2:0]  cc;
    integer i4, k4, r4;
    always @* begin
        ga = 512'd0; gb = 512'd0;
        if (op < 6'd12) begin
            gm = op[3:2]; g = op[1:0];
            for (k4 = 0; k4 < 4; k4 = k4 + 1) begin             // block column bx = k4
                t4 = g == 2'd0 ? top[32*k4 +: 32] : Y[{g, 2'b00} - 1][32*k4 +: 32];
                sumt = px(t4, 0) + px(t4, 1) + px(t4, 2) + px(t4, 3);
                suml = 0;
                for (r4 = 0; r4 < 4; r4 = r4 + 1)
                    suml = suml + (k4 == 0 ? ls_y[{g, 2'b00} + r4] : px(Y[{g, 2'b00} + r4], 4 * k4 - 1));
                tav = g != 2'd0 || top_av;
                lav = k4 != 0 || left_av;
                dcv = dc4(sumt, suml, tav, lav);
                for (r4 = 0; r4 < 4; r4 = r4 + 1) begin
                    lft = k4 == 0 ? ls_y[{g, 2'b00} + r4] : px(Y[{g, 2'b00} + r4], 4 * k4 - 1);
                    for (i4 = 0; i4 < 4; i4 = i4 + 1) begin
                        ga[8*(16*r4 + 4*k4 + i4) +: 8] = px(Y[{g, 2'b00} + r4], 4 * k4 + i4);
                        gb[8*(16*r4 + 4*k4 + i4) +: 8] = gm == 2'd0 ? px(t4, i4) : gm == 2'd1 ? lft : dcv;
                    end
                end
            end
        end else if (op < 6'd28) begin
            gm = (op - 6'd12) >> 2; g = op[1:0];
            for (r4 = 0; r4 < 4; r4 = r4 + 1) begin
                rowi = {g, 2'b00} + r4;
                for (i4 = 0; i4 < 16; i4 = i4 + 1) begin
                    ga[8*(16*r4 + i4) +: 8] = px(Y[rowi], i4);
                    case (gm)
                        2'd0: gb[8*(16*r4 + i4) +: 8] = px(top, i4);
                        2'd1: gb[8*(16*r4 + i4) +: 8] = ls_y[rowi];
                        2'd2: gb[8*(16*r4 + i4) +: 8] = l_dc;
                        default: gb[8*(16*r4 + i4) +: 8] = clip5(l_rb[rowi] + l_cb[i4]);
                    endcase
                end
            end
        end else begin
            gm = (op - 6'd28) >> 1; g = {1'b0, op[0]};
            for (r4 = 0; r4 < 4; r4 = r4 + 1) begin
                rowi = {g, 2'b00} + r4;
                for (i4 = 0; i4 < 16; i4 = i4 + 1) begin
                    cmp = i4 >= 8; cc = i4 & 7;
                    ga[8*(16*r4 + i4) +: 8] = px(C[rowi[2:0]], i4);
                    case (gm)
                        2'd0: gb[8*(16*r4 + i4) +: 8] = c_dc[{cmp, g[0], cc[2]}];
                        2'd1: gb[8*(16*r4 + i4) +: 8] = cmp ? ls_cr[rowi[2:0]] : ls_cb[rowi[2:0]];
                        2'd2: gb[8*(16*r4 + i4) +: 8] = px(ctop, i4);
                        default: gb[8*(16*r4 + i4) +: 8] = clip5(c_rb[{cmp, rowi[2:0]}] + c_cb[{cmp, cc}]);
                    endcase
                end
            end
        end
    end
    reg         g_v;
    reg  [511:0] g_a, g_b;
    reg  [5:0]  g_tag;
    wire        s_v;
    wire [47:0] s_grp;
    wire [13:0] s_tot;
    wire [5:0]  s_tag;
    always @(posedge clk) begin
        g_v <= !rst && ms == M_SAD && op != 6'd36;
        g_a <= ga; g_b <= gb; g_tag <= op;
    end
    s1_sad64 #(.TW(6)) u_sad (
        .clk(clk), .rst(rst), .in_valid(g_v), .in_a(g_a), .in_b(g_b), .in_tag(g_tag),
        .out_valid(s_v), .out_grp(s_grp), .out_total(s_tot), .out_tag(s_tag));

    reg  [11:0] i4sad [0:47];       // [mode * 16 + blk]
    reg  [15:0] i16sad [0:3];
    reg  [14:0] csad [0:3];
    reg  [5:0]  nres;
    integer k5;
    always @(posedge clk) begin
        if (mb_start) begin
            nres <= 6'd0;
            for (k5 = 0; k5 < 4; k5 = k5 + 1) begin i16sad[k5] <= 16'd0; csad[k5] <= 15'd0; end
        end else if (s_v) begin
            nres <= nres + 1'b1;
            if (s_tag < 6'd12)
                for (k5 = 0; k5 < 4; k5 = k5 + 1)
                    i4sad[{s_tag[3:2], blk_of(k5, s_tag[1:0])}] <= s_grp[12*k5 +: 12];
            else if (s_tag < 6'd28)
                i16sad[(s_tag - 6'd12) >> 2] <= i16sad[(s_tag - 6'd12) >> 2] + s_tot;
            else
                csad[(s_tag - 6'd28) >> 1] <= csad[(s_tag - 6'd28) >> 1] + s_tot;
        end
    end

    // ---------------------------------------------------------------- decision
    reg  [8:0]  mctx [0:127];       // per MB column: {I4x4, modes of blocks 10, 11, 14, 15}
    reg  [8:0]  lctx;               // left MB: {I4x4, modes of blocks 5, 7, 13, 15}
    reg  [8:0]  tctx;
    reg  [4:0]  db;                 // block in DEC
    reg  [31:0] chm;                // chosen I4x4 modes
    reg  [21:0] cost4, cost16, costc;
    reg  [1:0]  m16, mc;
    // current block (comb)
    reg  [1:0]  dx, dy, ml, mt, pm, bm;
    reg         nl, nt;
    reg  [21:0] cv0, cv1, cv2, bc;
    reg         ok0, ok1;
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
        ok0 = dy != 2'd0 || top_av;
        ok1 = dx != 2'd0 || left_av;
        cv0 = {6'd0, i4sad[{2'd0, db[3:0]}], 4'd0} + (pm == 2'd0 ? lam1 : lam4);
        cv1 = {6'd0, i4sad[{2'd1, db[3:0]}], 4'd0} + (pm == 2'd1 ? lam1 : lam4);
        cv2 = {6'd0, i4sad[{2'd2, db[3:0]}], 4'd0} + (pm == 2'd2 ? lam1 : lam4);
        bm = 2'd2; bc = cv2;
        if (ok1 && cv1 <= bc) begin bm = 2'd1; bc = cv1; end
        if (ok0 && cv0 <= bc) begin bm = 2'd0; bc = cv0; end
    end
    // I16 and chroma minima (lowest mode number on ties)
    reg  [21:0] k16 [0:3], kc [0:3];
    reg  [21:0] b16, bcc;
    reg  [1:0]  bm16, bmc;
    reg         a16 [0:3], ac [0:3];
    integer k6;
    always @* begin
        k16[0] = {2'd0, i16sad[0], 4'd0} + lam3; k16[1] = {2'd0, i16sad[1], 4'd0} + lam3;
        k16[2] = {2'd0, i16sad[2], 4'd0} + lam5; k16[3] = {2'd0, i16sad[3], 4'd0} + lam5;
        kc[0] = {3'd0, csad[0], 4'd0} + lam1; kc[1] = {3'd0, csad[1], 4'd0} + lam3;
        kc[2] = {3'd0, csad[2], 4'd0} + lam3; kc[3] = {3'd0, csad[3], 4'd0} + lam5;
        a16[0] = top_av; a16[1] = left_av; a16[2] = 1'b1; a16[3] = top_av && left_av;
        ac[0] = 1'b1; ac[1] = left_av; ac[2] = top_av; ac[3] = top_av && left_av;
        b16 = k16[2]; bm16 = 2'd2; bcc = kc[0]; bmc = 2'd0;
        for (k6 = 3; k6 >= 0; k6 = k6 - 1) begin
            if (a16[k6] && k16[k6] <= b16) begin b16 = k16[k6]; bm16 = k6; end
            if (ac[k6] && kc[k6] <= bcc) begin bcc = kc[k6]; bmc = k6; end
        end
    end

    // ---------------------------------------------------------------- MB FSM
    assign mb_start = (f_act && ms == M_OUT && mb_valid && mb_ready && !(cx == f_w - 1'b1 && cy == f_h - 1'b1))
                      || (frm_valid && frm_ready);
    always @(posedge clk) begin
        if (rst) begin
            f_act <= 1'b0;
            ms <= M_LOAD;
            mb_valid <= 1'b0;
            n_g <= 16'd0;
            done_cnt <= 16'd0;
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
                        if (lbeat == 5'd24 && xs == X_DONE) begin
                            ms <= M_PAR;
                            pst <= 2'd0;
                            tctx <= mctx[cx];
                        end
                    end
                    M_PAR: begin
                        pst <= pst + 1'b1;
                        if (pst == 2'd2) begin
                            ms <= M_SAD;
                            op <= 6'd0;
                        end
                    end
                    M_SAD: begin
                        if (op != 6'd36) op <= op + 1'b1;
                        if (nres == 6'd36) begin
                            ms <= M_DEC;
                            db <= 5'd0;
                            cost4 <= lam1;
                            cost16 <= b16; m16 <= bm16;
                            costc <= bcc; mc <= bmc;
                        end
                    end
                    M_DEC: begin
                        chm[2*db[3:0] +: 2] <= bm;
                        cost4 <= cost4 + bc;
                        db <= db + 1'b1;
                        if (db == 5'd15) ms <= M_FIN;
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
                            mctx[cx] <= {!mb_i16, mb_i4modes[31:30], mb_i4modes[29:28], mb_i4modes[23:22], mb_i4modes[21:20]};
                            lctx <= {!mb_i16, mb_i4modes[31:30], mb_i4modes[27:26], mb_i4modes[15:14], mb_i4modes[11:10]};
                            if (cx == f_w - 1'b1) begin
                                cx <= 7'd0;
                                cy <= cy + 1'b1;
                                if (cy == f_h - 1'b1) f_act <= 1'b0;
                            end else
                                cx <= cx + 1'b1;
                        end
                    default: ms <= M_LOAD;
                endcase
            if (mb_start) begin
                ms <= M_LOAD;
                lbeat <= 5'd0;
                pst <= 2'd0;
            end
        end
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
