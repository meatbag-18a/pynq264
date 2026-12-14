// h264_cavlc: CAVLC residual_block encoder for the new mode A core (S3,
// Phase 6b R1, docs/h264-core.md §2/§3.4, D2/D11).
//
// One 4x4 (or 2x2 chroma DC) block in, a stream of code words out:
//   * input: one row of 4 levels per beat (64 bits, raster order, level
//     at column x in bits 16x+15:16x, signed 16 bit). Kinds:
//       0: 16 coefficients (Intra4x4/inter luma 4x4, Intra16x16DCLevel),
//          4 beats, rows y = 0..3; the engine applies the zig-zag scan;
//       1: 15 coefficients (Intra16x16ACLevel, chroma AC), 4 beats as
//          kind 0; the level at raster (0,0) (the DC) is ignored;
//       2: chroma DC, 1 beat: c0..c3 (raster 2x2 = scan order).
//     in_kind and in_nc (nC 0..16; ignored for chroma DC, nC = -1) are
//     sampled with the first beat of a block.
//   * output: one word per cycle, out_bits[out_len-1:0] (first bit of
//     the stream in bit out_len-1), out_len 1..32, out_last on the last
//     word of the block. One token per cycle, K = 2 levels per token
//     (D11); a block is max(1, ceil(levels/2)) tokens (R1b): the first
//     token also carries coeff_token + trailing-ones signs, the last one
//     total_zeros + all run_before (<= 30 bits, from the run walker).
//     A token's pieces go out greedily in words of <= 32 bits (usually
//     one word; up to 4 when long escapes do not fit). A block with no
//     levels (TotalCoeff 0 or trailing ones only) is the coeff_token
//     piece and its run piece.
//
// Pipeline (timing first, D9: every stage is a few LUT levels; all
// stage-to-stage moves are valid/ready, no fixed-latency assumptions):
//   L  load registers, 1 beat/cycle (sig/one/sign flags per level)
//   A  analysis registers: TotalCoeff, trailing ones, level mask, and the
//      run_before code of every position, all computed in parallel
//   C  coding registers: coeff_token word, total_zeros code, level
//      pair one-hots; issue stage P emits one token per cycle:
//      LV (two levels; the first with coeff_token, the last with the run
//      piece) or CT (a block without levels: coeff_token + run piece)
//   T -> W (|level|, levelCode, threshold flags) -> U (suffixLength chain
//      over the pair) -> V (level_prefix/suffix words; a two-entry skid
//      stage, so the ready seen by U and earlier is registered) -> S (the token's
//      coeff_token/level pieces grouped into <= 3 words, the run piece
//      appended to the last one or sent after it) -> output FIFO (4
//      words) -> out
//   run walker: concatenates total_zeros and the emitted run_before
//      codes, two per cycle, into a 4-entry FIFO read by S.
// in_ready and the pipeline's advance depend only on registered state
// (the output FIFO decouples out_ready). Each side of each FIFO owns its
// pointer (HH-8).
//
// Levels must be codable in Baseline (level_prefix <= 15): |level| <=
// 2063 at suffixLength 0. Simulation reports a level outside the range.
`timescale 1ns / 1ps
module h264_cavlc #(
    // bench self-test only: 1 = suffixLength escalation capped at 3,
    // 2 = a token carrying coeff_token is dropped when the output FIFO is full,
    // 3 = a token's next word is skipped when the output FIFO is full (a
    //     multi-word token loses a word under back-pressure),
    // 4 = the run piece is always appended to the token's last word (a
    //     merge past 32 bits),
    // 5 = the V skid entry is not kept: a token arriving while S stalls
    //     is dropped
    parameter BUG = 0
) (
    input             clk,
    input             rst,
    // block input
    input             in_valid,
    output            in_ready,
    input      [63:0] in_data,
    input      [1:0]  in_kind,
    input      [4:0]  in_nc,
    // code words
    output            out_valid,
    input             out_ready,
    output     [31:0] out_bits,
    output     [5:0]  out_len,
    output            out_last,
    // simulation: total errors of the in-module checkers (0 without SIM)
    output     [31:0] sim_n_err
);
`include "h264_cavlc_tables.vh"

    localparam [1:0] K16 = 2'd0, KAC = 2'd1, KCDC = 2'd2;
    localparam [1:0] TK_CT = 2'd0, TK_LV = 2'd1;
    localparam [1:0] P_IDLE = 2'd0, P_CT = 2'd1, P_LV = 2'd2;
    // zig-zag: scan index s -> raster index, 4 bits each, s = 0 in bits 3:0
    localparam [63:0] ZZ = {4'd15, 4'd14, 4'd11, 4'd7, 4'd10, 4'd13, 4'd12, 4'd9,
                            4'd6, 4'd3, 4'd2, 4'd5, 4'd8, 4'd4, 4'd1, 4'd0};

    function [15:0] hsb;            // highest set bit, one-hot
        input [15:0] x;
        integer j;
        reg f;
        begin
            f = 1'b0;
            for (j = 15; j >= 0; j = j - 1) begin
                hsb[j] = x[j] & ~f;
                f = f | x[j];
            end
        end
    endfunction

    function [3:0] enc16;           // one-hot -> index
        input [15:0] oh;
        integer j;
        begin
            enc16 = 4'd0;
            for (j = 0; j < 16; j = j + 1)
                if (oh[j]) enc16 = enc16 | j[3:0];
        end
    endfunction

    // Population count as a tree of gate-level ripple adders (XOR/AND/OR,
    // no '+'): yosys maps every '+' to a CARRY4 chain, and a 16-term sum
    // became 8 one-CARRY4 adders in series (Step 8, family 1). As plain
    // logic, abc maps the 16 -> 5 bit count into a few LUT levels.
    function [4:0] gadd4;           // a + b, 4 bit operands, gates only
        input [3:0] a, b;
        integer j;
        reg c;
        begin
            c = 1'b0;
            for (j = 0; j < 4; j = j + 1) begin
                gadd4[j] = a[j] ^ b[j] ^ c;
                c = (a[j] & b[j]) | (a[j] & c) | (b[j] & c);
            end
            gadd4[4] = c;
        end
    endfunction

    function [4:0] popc16;
        input [15:0] x;
        integer j;
        reg [3:0] p2 [0:7];
        reg [3:0] p4 [0:3];
        reg [3:0] p8 [0:1];
        reg [4:0] t;
        begin
            for (j = 0; j < 8; j = j + 1)
                p2[j] = {2'b00, x[2*j] & x[2*j+1], x[2*j] ^ x[2*j+1]};
            for (j = 0; j < 4; j = j + 1) begin
                t = gadd4(p2[2*j], p2[2*j+1]);
                p4[j] = t[3:0];
            end
            for (j = 0; j < 2; j = j + 1) begin
                t = gadd4(p4[2*j], p4[2*j+1]);
                p8[j] = t[3:0];
            end
            popc16 = gadd4(p8[0], p8[1]);
        end
    endfunction

    // =====================================================================
    // L: load registers
    // =====================================================================
    reg  [15:0] lcoef [0:15];       // scan order
    reg  [15:0] lsig, lone, lneg;   // lsig: nonzero and part of the block (kind applied)
    reg  [15:0] lzero;              // zero and part of the block
    reg  [1:0]  lkind;
    reg  [4:0]  lnc;
    reg  [1:0]  lcnt;
    reg         lfull;
    reg         a_full;
    wire        l2a = lfull && !a_full;         // L -> A move (registered terms only)
    assign in_ready = !lfull || !a_full;
    wire        in_fire = in_valid && in_ready;
    wire [1:0]  bkind = (lcnt == 2'd0) ? in_kind : lkind;
    wire        blast = (bkind == KCDC) || (lcnt == 2'd3);

    genvar gs;
    generate
        for (gs = 0; gs < 16; gs = gs + 1) begin : g_load
            localparam [3:0] R = ZZ[4 * gs +: 4];
            wire [15:0] v4 = in_data[16 * R[1:0] +: 16];
            wire [15:0] vc = in_data[16 * (gs % 4) +: 16];
            wire        wr4 = (bkind != KCDC) && (lcnt == R[3:2]);
            wire        wrc = (bkind == KCDC) && (gs < 4);
            wire [15:0] v = wrc ? vc : v4;
            // the block's kind is applied here, at load, so that analysis
            // stage 1 starts from registered flags (no lkind decode in
            // front of the counts): AC blocks drop scan position 0, chroma
            // DC clears positions 4..15
            wire        inblk = !((bkind == KAC) && (gs == 0));
            wire        cdcclr = (bkind == KCDC) && (gs >= 4);
            always @(posedge clk)
                if (in_fire && (wr4 || wrc)) begin
                    lcoef[gs] <= v;
                    lsig[gs]  <= (|v) && inblk;
                    lzero[gs] <= !(|v) && inblk;
                    lone[gs]  <= (v == 16'h0001) || (v == 16'hFFFF);
                    lneg[gs]  <= v[15];
                end else if (in_fire && cdcclr) begin
                    lsig[gs]  <= 1'b0;
                    lzero[gs] <= 1'b0;
                end
        end
    endgenerate

    always @(posedge clk) begin
        if (rst) begin
            lcnt  <= 2'd0;
            lfull <= 1'b0;
        end else begin
            if (in_fire) begin
                lcnt <= blast ? 2'd0 : lcnt + 2'd1;
                if (lcnt == 2'd0) begin
                    lkind <= in_kind;
                    lnc   <= in_nc;
                end
            end
            if (in_fire && blast)
                lfull <= 1'b1;
            else if (l2a)
                lfull <= 1'b0;
        end
    end

    // ---- analysis 1 (L -> A), all positions in parallel. Timing (Step 8,
    // family 1): no '+' here (each one is a CARRY4 chain). The counts are
    // gate-level popcount trees or thermometer flags, the run lengths a
    // priority select of constants, and the run_before table moved behind
    // the A registers (a_zl/a_run -> cavlc_rb at the walker load).
    wire        b_ac  = (lkind == KAC);
    wire        b_cdc = (lkind == KCDC);
    wire [15:0] b_sig = lsig;       // kind applied at load
    wire [15:0] b_non1 = b_sig & ~lone;
    reg  [15:0] b_ge1, b_ge2, b_ge3; // >= 1 / 2 / 3 nonzeros above position j
    reg  [15:0] b_nab;              // a non-+-1 nonzero above position j
    reg  [15:0] b_tone, b_top1, b_top2, b_top3, b_emit;
    reg  [2:0]  b_zl [0:15];        // min(zerosLeft, 7) at position j
    reg  [3:0]  b_run [0:15];       // zeros directly below position j
    reg  [4:0]  b_nz;
    reg  [15:0] b_lo;
    integer     aj, ak;
    reg         ac_1, ac_2, ac_3, ac_n;
    always @* begin
        ac_1 = 1'b0;
        ac_2 = 1'b0;
        ac_3 = 1'b0;
        ac_n = 1'b0;
        for (aj = 15; aj >= 0; aj = aj - 1) begin
            b_ge1[aj] = ac_1;
            b_ge2[aj] = ac_2;
            b_ge3[aj] = ac_3;
            b_nab[aj] = ac_n;
            ac_3 = ac_3 | (ac_2 & b_sig[aj]);
            ac_2 = ac_2 | (ac_1 & b_sig[aj]);
            ac_1 = ac_1 | b_sig[aj];
            ac_n = ac_n | b_non1[aj];
        end
        for (aj = 0; aj < 16; aj = aj + 1) begin
            b_tone[aj] = b_sig[aj] & lone[aj] & ~b_ge3[aj] & ~b_nab[aj];
            b_top1[aj] = b_sig[aj] & ~b_ge1[aj];
            b_top2[aj] = b_sig[aj] & b_ge1[aj] & ~b_ge2[aj];
            b_top3[aj] = b_sig[aj] & b_ge2[aj] & ~b_ge3[aj];
            // run_before of the coefficient at j: zerosLeft = zeros of the
            // block below j, run = zeros directly below j; coded if a
            // nonzero is below j and zerosLeft > 0
            b_lo = (16'd1 << aj) - 16'd1;           // constant per j
            b_nz = popc16(lzero & b_lo);
            b_zl[aj] = |b_nz[4:3] ? 3'd7 : b_nz[2:0];
            b_run[aj] = 4'd0;
            for (ak = 0; ak < aj; ak = ak + 1)       // nearest nonzero below wins
                if (b_sig[ak]) b_run[aj] = aj - 1 - ak;
            b_emit[aj] = b_sig[aj] && |(b_sig & b_lo) && |(lzero & b_lo);
        end
    end
    wire [4:0]  b_tc = popc16(b_sig);
    // trailing ones are the top 1..3 nonzeros (none past a non-+-1 one)
    wire        b_th1 = |(b_tone & b_top1), b_th2 = |(b_tone & b_top2), b_th3 = |(b_tone & b_top3);
    wire [1:0]  b_t1 = b_th3 ? 2'd3 : b_th2 ? 2'd2 : b_th1 ? 2'd1 : 2'd0;
    wire        b_s1 = |(b_top1 & lneg), b_s2 = |(b_top2 & lneg), b_s3 = |(b_top3 & lneg);

    // ---- A: analysis registers
    reg  [15:0] acoef [0:15];
    reg  [15:0] a_lmask, a_emask;
    reg  [2:0]  a_zl [0:15];
    reg  [3:0]  a_run [0:15];
    reg  [3:0]  a_p0;
    reg  [4:0]  a_tc;
    reg  [1:0]  a_t1;
    reg  [2:0]  a_sgn;
    reg         a_ac, a_cdc;
    reg  [4:0]  a_nc;
    wire        a2c;                // A -> C move
    integer     ai;
    always @(posedge clk) begin
        if (rst)
            a_full <= 1'b0;
        else begin
            if (l2a)
                a_full <= 1'b1;
            else if (a2c)
                a_full <= 1'b0;
        end
        if (l2a) begin
            for (ai = 0; ai < 16; ai = ai + 1) begin
                acoef[ai] <= lcoef[ai];
                a_zl[ai]  <= b_zl[ai];
                a_run[ai] <= b_run[ai];
            end
            a_lmask <= b_sig & ~b_tone;
            a_emask <= b_emit;
            a_p0    <= enc16(b_top1);
            a_tc    <= b_tc;
            a_t1    <= b_t1;
            a_sgn   <= (b_t1 == 2'd3) ? {b_s1, b_s2, b_s3} :
                       (b_t1 == 2'd2) ? {1'b0, b_s1, b_s2} :
                       (b_t1 == 2'd1) ? {2'b0, b_s1} : 3'd0;
            a_ac    <= b_ac;
            a_cdc   <= b_cdc;
            a_nc    <= lnc;
        end
    end

    // ---- analysis 2 (A -> C): coeff_token word, total_zeros code, first pair
    wire [1:0]  a_tab = a_cdc ? 2'd3 : (a_nc < 5'd2) ? 2'd0 : (a_nc < 5'd4) ? 2'd1 : 2'd2;
    wire        a_flc = !a_cdc && (a_nc >= 5'd8);
    wire [10:0] a_ctt = cavlc_ct(a_tab, a_tc, a_t1);
    wire [5:0]  a_ctf = (a_tc == 5'd0) ? 6'd3 : {a_tc[3:0] - 4'd1, a_t1};
    wire [4:0]  a_ctl = a_flc ? 5'd6 : a_ctt[10:6];
    wire [5:0]  a_ctc = a_flc ? a_ctf : a_ctt[5:0];
    wire [3:0]  a_tz  = a_p0 + 4'd1 - a_tc[3:0] - {3'd0, a_ac};
    wire [6:0]  a_tzc = cavlc_tz(a_cdc, a_tc[3:0], a_tz);
    wire [4:0]  a_max = a_cdc ? 5'd4 : a_ac ? 5'd15 : 5'd16;
    wire        a_need_run = (a_tc != 5'd0) && (a_tc != a_max);
    wire [4:0]  a_nlvc = a_tc - {3'd0, a_t1} + 5'd1;
    wire [15:0] a_la = hsb(a_lmask);
    wire [15:0] a_lb = hsb(a_lmask & ~a_la);

    // =====================================================================
    // C: coding registers and issue stage P
    // =====================================================================
    reg  [15:0] ccoef [0:15];
    reg  [15:0] clmask, cla, clb;   // remaining levels, next pair (one-hot)
    reg  [3:0]  c_nlv;              // LV tokens left
    reg  [1:0]  pst;
    reg  [8:0]  c_ctw;
    reg  [4:0]  c_ctl;
    reg         c_need_run, c_slinit, c_t1lt3, c_first;

    // T: token register
    reg         t_valid;
    reg  [1:0]  t_typ;
    reg  [8:0]  t_code;
    reg  [4:0]  t_len;
    reg  [15:0] t_v0, t_v1;
    reg         t_n2, t_first, t_slinit, t_t1lt3, t_last, t_run;
    wire        w_rdy;
    wire        t_rdy = !t_valid || w_rdy;

    reg  [15:0] pv0, pv1;
    integer     sj;
    always @* begin
        pv0 = 16'd0;
        pv1 = 16'd0;
        for (sj = 0; sj < 16; sj = sj + 1) begin
            pv0 = pv0 | (ccoef[sj] & {16{cla[sj]}});
            pv1 = pv1 | (ccoef[sj] & {16{clb[sj]}});
        end
    end
    wire [15:0] lnext = clmask & ~cla & ~clb;
    wire [15:0] nla = hsb(lnext);
    wire [15:0] nlb = hsb(lnext & ~nla);

    wire        p_issue = t_rdy && (pst != P_IDLE);
    wire        p_lastc = (pst == P_CT) || (pst == P_LV && c_nlv == 4'd1);
    wire        r_busy_end;         // walker idle or on its last step
    assign a2c = a_full && r_busy_end && ((pst == P_IDLE) || (p_lastc && t_rdy));

    integer ci;
    always @(posedge clk) begin
        if (rst) begin
            pst     <= P_IDLE;
            t_valid <= 1'b0;
        end else begin
            if (t_rdy)
                t_valid <= p_issue;
            if (p_issue) begin
                t_last   <= p_lastc;
                t_run    <= p_lastc && c_need_run;
                t_typ    <= (pst == P_CT) ? TK_CT : TK_LV;
                t_code   <= c_ctw;
                t_len    <= c_ctl;
                t_v0     <= pv0;
                t_v1     <= pv1;
                t_n2     <= |clb;
                t_first  <= c_first;
                t_slinit <= c_slinit;
                t_t1lt3  <= c_t1lt3;
                case (pst)
                    P_CT: pst <= P_IDLE;
                    P_LV: begin
                        clmask  <= lnext;
                        cla     <= nla;
                        clb     <= nlb;
                        c_nlv   <= c_nlv - 4'd1;
                        c_first <= 1'b0;
                        pst <= (c_nlv != 4'd1) ? P_LV : P_IDLE;
                    end
                    default: pst <= P_IDLE;
                endcase
            end
            if (a2c) begin
                for (ci = 0; ci < 16; ci = ci + 1)
                    ccoef[ci] <= acoef[ci];
                clmask     <= a_lmask;
                cla        <= a_la;
                clb        <= a_lb;
                c_nlv      <= a_nlvc[4:1];
                c_ctw      <= ({3'd0, a_ctc} << a_t1) | {6'd0, a_sgn};
                c_ctl      <= a_ctl + {3'd0, a_t1};
                c_need_run <= a_need_run;
                c_slinit   <= (a_tc > 5'd10) && (a_t1 != 2'd3);
                c_t1lt3    <= (a_t1 != 2'd3);
                c_first    <= 1'b1;
                pst        <= (a_nlvc[4:1] != 4'd0) ? P_LV : P_CT;
            end
        end
    end

    // =====================================================================
    // W: |level|, levelCode, comparison flags
    // =====================================================================
    reg         w_valid;
    reg  [1:0]  w_typ;
    reg  [8:0]  w_code;
    reg  [4:0]  w_len;
    reg  [16:0] w_lc0, w_lc1;
    reg  [5:1]  w_gt0, w_gt1;       // |level| > 3 << (k-1), k = 1..5
    reg  [7:0]  w_lt0, w_lt1;       // levelCode < 14, < 30, < 15 << s (s = 1..6)
    reg         w_n2, w_first, w_slinit, w_last, w_run;
    wire        u_rdy;
    assign      w_rdy = !w_valid || u_rdy;

    wire [15:0] m0 = t_v0[15] ? -t_v0 : t_v0;
    wire [15:0] m1 = t_v1[15] ? -t_v1 : t_v1;
    wire [16:0] lc0 = {m0, 1'b0} - 17'd2 + {16'd0, t_v0[15]} - ((t_first && t_t1lt3) ? 17'd2 : 17'd0);
    wire [16:0] lc1 = {m1, 1'b0} - 17'd2 + {16'd0, t_v1[15]};
    function [7:0] lt_flags;
        input [16:0] lc;
        integer s;
        begin
            lt_flags[0] = lc < 17'd14;
            lt_flags[1] = lc < 17'd30;
            for (s = 1; s <= 6; s = s + 1)
                lt_flags[s + 1] = lc < (17'd15 << s);
        end
    endfunction
    function [5:1] gt_flags;
        input [15:0] m;
        integer k;
        begin
            for (k = 1; k <= 5; k = k + 1)
                gt_flags[k] = m > (16'd3 << (k - 1));
        end
    endfunction

    always @(posedge clk) begin
        if (rst)
            w_valid <= 1'b0;
        else if (w_rdy) begin
            w_valid  <= t_valid;
            w_typ    <= t_typ;
            w_code   <= t_code;
            w_len    <= t_len;
            w_lc0    <= lc0;
            w_lc1    <= lc1;
            w_gt0    <= gt_flags(m0);
            w_gt1    <= gt_flags(m1);
            w_lt0    <= lt_flags(lc0);
            w_lt1    <= lt_flags(lc1);
            w_n2     <= t_n2;
            w_first  <= t_first;
            w_slinit <= t_slinit;
            w_last   <= t_last;
            w_run    <= t_run;
        end
    end

    // =====================================================================
    // U: suffixLength chain over the pair (9.2.2.1)
    // =====================================================================
    function [2:0] sl_upd;
        input [2:0] s;
        input [5:1] gt;
        reg [2:0] t;
        begin
            t = (s == 3'd0) ? 3'd1 : s;
            if (t < ((BUG == 1) ? 3'd3 : 3'd6) && gt[t])
                t = t + 3'd1;
            sl_upd = t;
        end
    endfunction

    reg         u_valid;
    reg  [1:0]  u_typ;
    reg  [8:0]  u_code;
    reg  [4:0]  u_len;
    reg  [16:0] u_lc0, u_lc1;
    reg  [2:0]  u_sl0, u_sl1;
    reg         u_lt0, u_lt1, u_e19_0, u_e19_1;   // normal code / 19-bit escape
    reg         u_n2, u_last, u_first, u_run;
    reg  [2:0]  slreg;
    wire        v_rdy;
    assign      u_rdy = !u_valid || v_rdy;
    wire [2:0]  sl0 = w_first ? {2'd0, w_slinit} : slreg;
    wire [2:0]  sl1 = sl_upd(sl0, w_gt0);
    wire [2:0]  sl2 = w_n2 ? sl_upd(sl1, w_gt1) : sl1;

    always @(posedge clk) begin
        if (rst) begin
            u_valid <= 1'b0;
            slreg   <= 3'd0;
        end else if (u_rdy) begin
            u_valid <= w_valid;
            u_typ   <= w_typ;
            u_code  <= w_code;
            u_len   <= w_len;
            u_lc0   <= w_lc0;
            u_lc1   <= w_lc1;
            u_sl0   <= sl0;
            u_sl1   <= sl1;
            u_lt0   <= (sl0 == 3'd0) ? w_lt0[0] : w_lt0[sl0 + 3'd1];
            u_lt1   <= w_lt1[sl1 + 3'd1];
            u_e19_0 <= (sl0 == 3'd0) && w_lt0[1];
            u_e19_1 <= 1'b0;                        // sl1 >= 1 always
            u_n2    <= w_n2;
            u_last  <= w_last;
            u_first <= w_first;
            u_run   <= w_run;
            if (w_valid && w_typ == TK_LV)
                slreg <= sl2;
        end
    end

    // =====================================================================
    // V: level_prefix + level_suffix words {len[4:0], code[12:0]}
    // =====================================================================
    function [17:0] lvl_code;
        input [16:0] lc;
        input [2:0]  sl;
        input        lt;            // lc < limit: plain prefix/suffix
        input        e19;           // sl == 0, 14 <= lc < 30
        reg [16:0] e, p;
        begin
            p = lc >> sl;
            e = lc - ((sl == 3'd0) ? 17'd30 : (17'd15 << sl));
            if (lt)
                lvl_code = {p[4:0] + 5'd1 + {2'd0, sl}, (13'd1 << sl) | (lc[12:0] & ~(13'h1FFF << sl))};
            else if (e19)
                lvl_code = {5'd19, 9'd1, lc[3:0] - 4'd14};
            else
                lvl_code = {5'd28, 1'b1, e[11:0]};
        end
    endfunction

    // V is a two-entry skid stage (cp18: the combinational ready from S
    // back through V, U, W, T to C's clock enables was clk_core's worst
    // path, 13 hops). V is the head that S reads; X catches U's token when
    // S does not take V in the same clock. Upstream sees v_rdy = !x_valid,
    // a register, so the ready of U/W/T/C is made of valid bits only, and
    // s_rdy drives only S, V and X. Throughput stays one token per clock
    // and the U -> V -> S latency is unchanged (X is filled only on a
    // stall); the extra entry lets the upstream run one token further.
    reg         v_valid;
    reg  [12:0] v_c0, v_c1;
    reg  [4:0]  v_l0, v_l1;
    reg  [8:0]  v_ct;
    reg  [4:0]  v_ctl;
    reg         v_has0, v_n2, v_hasct, v_run, v_last;
    reg         x_valid;
    reg  [12:0] x_c0, x_c1;
    reg  [4:0]  x_l0, x_l1;
    reg  [8:0]  x_ct;
    reg  [4:0]  x_ctl;
    reg         x_has0, x_n2, x_hasct, x_run, x_last;
    wire        s_rdy;
    assign      v_rdy = !x_valid;               // registered: U -> V/X move
    wire        v_en = !v_valid || s_rdy;       // V loads (S takes V or V empty)
    wire        u_mv = u_valid && !x_valid;     // U's token moves this clock
    wire [17:0] lw0 = lvl_code(u_lc0, u_sl0, u_lt0, u_e19_0);
    wire [17:0] lw1 = lvl_code(u_lc1, u_sl1, u_lt1, u_e19_1);
    // U's token as V/X fields: {c0, l0, c1, l1, ct, ctl, has0, n2, hasct, run, last}
    wire [54:0] u_tok = {lw0[12:0], lw0[17:13], lw1[12:0], lw1[17:13], u_code, u_len,
                         u_typ == TK_LV, (u_typ == TK_LV) && u_n2, u_first, u_run, u_last};
    wire [54:0] x_tok = {x_c0, x_l0, x_c1, x_l1, x_ct, x_ctl, x_has0, x_n2, x_hasct, x_run, x_last};
    wire [54:0] v_d = x_valid ? x_tok : u_tok;  // select is a register

    always @(posedge clk) begin
        if (rst) begin
            v_valid <= 1'b0;
            x_valid <= 1'b0;
        end else begin
            if (v_en) begin
                v_valid <= x_valid || u_mv;
                {v_c0, v_l0, v_c1, v_l1, v_ct, v_ctl, v_has0, v_n2, v_hasct, v_run, v_last} <= v_d;
            end
            // X: empties into V; fills when U moves while V is held
            if (x_valid) begin
                if (v_en)
                    x_valid <= 1'b0;
            end else if (u_mv && !v_en && BUG != 5)
                x_valid <= 1'b1;
            if (!x_valid && !v_en)
                {x_c0, x_l0, x_c1, x_l1, x_ct, x_ctl, x_has0, x_n2, x_hasct, x_run, x_last} <= u_tok;
        end
    end
`ifdef SIM
    // S2 clamps levels to +-2063 (Baseline, level_prefix <= 15 at suffixLength 0);
    // n_lvl_err counts violations (the bench requires 0)
    reg [31:0] n_lvl_err = 0;
    always @(posedge clk)
        if (!rst && t_valid && w_rdy && t_typ == TK_LV && (m0 > 16'd2063 || (t_n2 && m1 > 16'd2063))) begin
            $display("%0t: h264_cavlc: ERROR: |level| > 2063", $time);
            n_lvl_err = n_lvl_err + 1;
        end
    always @(posedge clk)
        if (!rst && u_valid && v_rdy && u_typ == TK_LV
            && ((u_lc0 >= ((u_sl0 == 3'd0) ? 17'd30 : (17'd15 << u_sl0)) + 17'd4096)
                || (u_n2 && u_lc1 >= (17'd15 << u_sl1) + 17'd4096)))
        begin
            $display("%0t: h264_cavlc: ERROR: level outside the Baseline escape range", $time);
            n_lvl_err = n_lvl_err + 1;
        end
`endif

    // =====================================================================
    // S: token pieces {coeff_token, level 0, level 1} -> <= 3 words
    // (greedy, each <= 32 bits; grouped from the V registers), then the
    // run piece: appended to the last word if it fits, else one more word
    // =====================================================================
    // grouping (V -> S): pieces absent have length 0 and value 0
    wire [5:0]  g_lc = v_hasct ? {1'b0, v_ctl} : 6'd0;
    wire [5:0]  g_la = v_has0 ? {1'b0, v_l0} : 6'd0;
    wire [5:0]  g_lb = v_n2 ? {1'b0, v_l1} : 6'd0;
    wire [31:0] g_c  = v_hasct ? {23'd0, v_ct} : 32'd0;
    wire [31:0] g_a  = v_has0 ? {19'd0, v_c0} : 32'd0;
    wire [31:0] g_b  = v_n2 ? {19'd0, v_c1} : 32'd0;
    wire [6:0]  g_lab = {1'b0, g_la} + {1'b0, g_lb};
    wire [6:0]  g_lca = {1'b0, g_lc} + {1'b0, g_la};
    wire [7:0]  g_all = {1'b0, g_lab} + {2'd0, g_lc};
    wire [31:0] g_ab = (g_a << g_lb) | g_b;
    reg  [31:0] g_w0, g_w1, g_w2;
    reg  [5:0]  g_l0, g_l1, g_l2;
    reg  [1:0]  g_nw;
    reg  [5:0]  g_ll;               // length of the last grouped word
    always @* begin
        g_w1 = 32'd0; g_l1 = 6'd0; g_w2 = 32'd0; g_l2 = 6'd0;
        if (g_all <= 8'd32) begin                   // one word
            g_w0 = (g_c << g_lab[5:0]) | g_ab;      g_l0 = g_all[5:0];      g_nw = 2'd1;
            g_ll = g_all[5:0];
        end else if (g_lca <= 7'd32) begin          // coeff_token + level 0 | level 1
            g_w0 = (g_c << g_la) | g_a;             g_l0 = g_lca[5:0];
            g_w1 = g_b;                             g_l1 = g_lb;            g_nw = 2'd2;
            g_ll = g_lb;
        end else if (g_lab <= 7'd32) begin          // coeff_token | pair
            g_w0 = g_c;                             g_l0 = g_lc;
            g_w1 = g_ab;                            g_l1 = g_lab[5:0];      g_nw = 2'd2;
            g_ll = g_lab[5:0];
        end else begin                              // coeff_token | level 0 | level 1
            g_w0 = g_c;                             g_l0 = g_lc;
            g_w1 = g_a;                             g_l1 = g_la;
            g_w2 = g_b;                             g_l2 = g_lb;            g_nw = 2'd3;
            g_ll = g_lb;
        end
    end

    reg         s_valid;
    reg  [31:0] s_w0, s_w1, s_w2;
    reg  [5:0]  s_l0, s_l1, s_l2, s_ll;
    reg  [1:0]  s_nw, s_idx;
    reg         s_run, s_ct, s_last;

    wire        rf_empty;           // run FIFO (walker -> S)
    wire [31:0] rf_acc;
    wire [5:0]  rf_len;
    wire        of_full;            // output FIFO (S -> out)

    wire [31:0] s_cw = (s_idx == 2'd0) ? s_w0 : (s_idx == 2'd1) ? s_w1 : s_w2;
    wire [5:0]  s_cl = (s_idx == 2'd0) ? s_l0 : (s_idx == 2'd1) ? s_l1 : s_l2;
    wire        s_atl = (s_idx == s_nw - 2'd1);     // the token's last grouped word
    wire        s_rw = (s_idx == s_nw);             // the run piece alone
    // the run-piece fit uses s_ll (registered: the last grouped word's
    // length), not the s_idx-selected s_cl: s_rfit is only used at s_atl,
    // where they are equal, and it keeps the s_idx mux out of s_rdy
    wire [6:0]  s_rl = {1'b0, s_ll} + {1'b0, rf_len};
    wire        s_rfit = (s_rl <= 7'd32) || (BUG == 4);
    wire        s_needrf = s_run && (s_rw || s_atl);
    wire        s_push = s_valid && !of_full && (!s_needrf || !rf_empty);
    wire        s_fin = s_rw || (s_atl && (!s_run || s_rfit));     // token's last word
    wire        s_done = s_push && s_fin;
    assign s_rdy = !s_valid || s_done
                 || (BUG == 2 && s_valid && of_full && s_ct);
    wire        rf_pop = s_done && s_run;

    reg  [31:0] s_bits;
    reg  [5:0]  s_len;
    reg         s_lastw;
    always @* begin
        if (s_rw) begin
            s_bits = rf_acc;                        s_len = rf_len;
        end else if (s_atl && s_run && s_rfit) begin
            s_bits = (s_cw << rf_len) | rf_acc;     s_len = s_rl[5:0];
        end else begin
            s_bits = s_cw;                          s_len = s_cl;
        end
        s_lastw = s_last && s_fin;
    end

    always @(posedge clk) begin
        if (rst) begin
            s_valid <= 1'b0;
            s_idx   <= 2'd0;
        end else begin
            if ((s_push || (BUG == 3 && s_valid && of_full)) && !s_fin)
                s_idx <= s_idx + 2'd1;
            if (s_rdy) begin
                s_valid <= v_valid;
                s_w0    <= g_w0;
                s_w1    <= g_w1;
                s_w2    <= g_w2;
                s_l0    <= g_l0;
                s_l1    <= g_l1;
                s_l2    <= g_l2;
                s_ll    <= g_ll;
                s_nw    <= g_nw;
                s_idx   <= 2'd0;
                s_run   <= v_run;
                s_ct    <= v_hasct;
                s_last  <= v_last;
            end
        end
    end

    // output FIFO, 4 words; write pointer owned by S, read pointer by the port
    reg  [38:0] of_m [0:3];
    reg  [2:0]  of_wp, of_rp;
    assign of_full = (of_wp[1:0] == of_rp[1:0]) && (of_wp[2] != of_rp[2]);
    assign out_valid = (of_wp != of_rp);
    assign {out_last, out_len, out_bits} = of_m[of_rp[1:0]];
    wire        out_fire = out_valid && out_ready;
    always @(posedge clk) begin
        if (rst)
            of_wp <= 3'd0;
        else if (s_push) begin
            of_m[of_wp[1:0]] <= {s_lastw, s_len, s_bits};
            of_wp <= of_wp + 3'd1;
        end
    end
    always @(posedge clk) begin
        if (rst)
            of_rp <= 3'd0;
        else if (out_fire)
            of_rp <= of_rp + 3'd1;
    end

    // =====================================================================
    // run walker: total_zeros, then the emitted run_before codes, 2/cycle
    // =====================================================================
    reg         r_busy, r_first;
    reg  [15:0] r_emask;
    reg  [6:0]  r_rbc [0:15];
    reg  [6:0]  r_tzc;
    reg  [4:0]  r_left;             // codes still to issue (incl. total_zeros)
    reg         q1_valid, q1_end;
    reg  [3:0]  q1_l0, q1_l1;
    reg  [2:0]  q1_c0, q1_c1;
    reg  [31:0] r_acc;
    reg  [5:0]  r_alen;
    wire        rf_full;
    wire        r_adv = !(q1_valid && q1_end && rf_full);
    wire        r_issue = r_busy && r_adv;
    wire        r_end = (r_left <= 5'd2);
    assign r_busy_end = !r_busy || (r_issue && r_end);

    wire [15:0] re1 = hsb(r_emask);
    wire [15:0] re2 = hsb(r_emask & ~re1);
    reg  [6:0]  rc1, rc2;
    integer     rj;
    always @* begin
        rc1 = 7'd0;
        rc2 = 7'd0;
        for (rj = 0; rj < 16; rj = rj + 1) begin
            rc1 = rc1 | (r_rbc[rj] & {7{re1[rj]}});
            rc2 = rc2 | (r_rbc[rj] & {7{re2[rj]}});
        end
    end
    wire [6:0]  ri0 = r_first ? r_tzc : rc1;
    wire [6:0]  ri1 = (r_left >= 5'd2) ? (r_first ? rc1 : rc2) : 7'd0;

    integer wi;
    always @(posedge clk) begin
        if (rst) begin
            r_busy   <= 1'b0;
            q1_valid <= 1'b0;
        end else begin
            if (r_adv) begin
                q1_valid <= r_issue;
                q1_end   <= r_end;
                q1_l0    <= ri0[6:3];
                q1_c0    <= ri0[2:0];
                q1_l1    <= ri1[6:3];
                q1_c1    <= ri1[2:0];
                if (r_issue) begin
                    r_first <= 1'b0;
                    r_left  <= r_left - 5'd2;
                    r_emask <= r_first ? (r_emask & ~re1) : (r_emask & ~re1 & ~re2);
                    if (r_end)
                        r_busy <= 1'b0;
                end
            end
            if (a2c && a_need_run) begin
                r_busy  <= 1'b1;
                r_first <= 1'b1;
                r_emask <= a_emask;
                r_left  <= popc16(a_emask) + 5'd1;
                r_tzc   <= a_tzc;
                for (wi = 0; wi < 16; wi = wi + 1)   // run_before table here
                    r_rbc[wi] <= cavlc_rb(a_zl[wi], a_run[wi]);
            end
        end
    end

    wire [4:0]  l01 = {1'b0, q1_l0} + {1'b0, q1_l1};
    wire [31:0] acc_next = (r_acc << l01) | ({29'd0, q1_c0} << q1_l1) | {29'd0, q1_c1};
    wire [5:0]  alen_next = r_alen + {1'b0, l01};
    wire        rf_push = q1_valid && q1_end && r_adv;
    always @(posedge clk) begin
        if (rst) begin
            r_acc  <= 32'd0;
            r_alen <= 6'd0;
        end else if (q1_valid && r_adv) begin
            r_acc  <= q1_end ? 32'd0 : acc_next;    // restart for the next block
            r_alen <= q1_end ? 6'd0 : alen_next;
        end
    end

    // run FIFO, 4 entries; write pointer owned by the walker, read pointer by S
    reg  [37:0] rf_m [0:3];
    reg  [2:0]  rf_wp, rf_rp;
    assign rf_empty = (rf_wp == rf_rp);
    assign rf_full = (rf_wp[1:0] == rf_rp[1:0]) && (rf_wp[2] != rf_rp[2]);
    assign {rf_len, rf_acc} = rf_m[rf_rp[1:0]];
    always @(posedge clk) begin
        if (rst)
            rf_wp <= 3'd0;
        else if (rf_push) begin
            rf_m[rf_wp[1:0]] <= {alen_next, acc_next};
            rf_wp <= rf_wp + 3'd1;
        end
    end
    always @(posedge clk) begin
        if (rst)
            rf_rp <= 3'd0;
        else if (rf_pop)
            rf_rp <= rf_rp + 3'd1;
    end

    // =====================================================================
    // simulation-only protocol checkers
    // =====================================================================
`ifdef SIM
    wire busy_any = lfull || a_full || (pst != P_IDLE) || t_valid || w_valid || u_valid
                    || v_valid || x_valid || s_valid || out_valid;
    wire [31:0] e_in, e_out, e_live;
    vr_check #(.W(71), .NAME("h264_cavlc.in")) u_chk_in (
        .clk(clk), .rst(rst), .valid(in_valid), .ready(in_ready),
        .data({in_kind, in_nc, in_data}), .error(), .n_err(e_in), .n_xfer());
    vr_check #(.W(39), .NAME("h264_cavlc.out")) u_chk_out (
        .clk(clk), .rst(rst), .valid(out_valid), .ready(out_ready),
        .data({out_last, out_len, out_bits}), .error(), .n_err(e_out), .n_xfer());
    liveness_check #(.N(16), .NAME("h264_cavlc.progress")) u_chk_live (
        .clk(clk), .rst(rst), .start(1'b0), .done(1'b0),
        .busy(busy_any && out_ready), .progress(out_fire),
        .error(), .n_err(e_live), .outstanding(), .n_done(), .max_lat());
    assign sim_n_err = e_in + e_out + e_live + n_lvl_err;
`else
    assign sim_n_err = 32'd0;
`endif
endmodule
