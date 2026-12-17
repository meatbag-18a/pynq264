// h264_cavlc: CAVLC residual_block encoder for the new mode A core (S3,
// Phase 6b R1, docs/h264-core.md §2/§3.4, D2/D11; K = 4 since 2026-12-16).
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
//     word of the block. One token per cycle, K = 4 levels per token; a
//     block is max(1, ceil(levels/4)) tokens (R1b): the first token also
//     carries coeff_token + trailing-ones signs, the last one total_zeros
//     + all run_before (<= 30 bits, from the run walker). A token's
//     pieces go out in words of <= 32 bits (usually one word; level pairs
//     are joined first, then coeff_token/pair/pair grouped greedily; a
//     token with a pair longer than 32 bits goes through G/S unjoined in
//     two passes, {coeff_token, lane 0, lane 1} and {lane 2, lane 3}). A
//     block with no levels (TotalCoeff 0 or trailing ones only) is the
//     coeff_token piece and its run piece.
//
// Pipeline (timing first, D9: every stage is a few LUT levels; all
// stage-to-stage moves are valid/ready, no fixed-latency assumptions):
//   L  load registers, 1 beat/cycle (sig/one/sign flags per level)
//   A  analysis registers: TotalCoeff, trailing ones, level mask, the
//      run_before code of every position and the rank of every nonzero
//      (nonzeros at or above it), all computed in parallel
//   C  coding registers: coeff_token word, total_zeros code, per
//      position the level's token number and lane (rank - T1 - 1 split
//      in 2+2 bits); issue stage P emits one token per cycle:
//      LV (up to four levels; the first with coeff_token, the last with
//      the run piece) or CT (a block without levels: coeff_token + run
//      piece); the next token's lane one-hots are one LUT from registers
//   T -> W (levelCode, magnitude flags, levelCode class, 4 lanes) -> Q (the
//      suffixLength maps of the four levels composed: the suffixLength
//      after 1, 2, 3, 4 levels as a table over the start value 1..6) ->
//      U (start = first ? init : the loop register; every lane's
//      suffixLength is one 6:1 mux of 3 bits; the loop is the same mux)
//      -> V (level_prefix/suffix words; a two-entry skid stage, so the
//      ready seen by U and earlier is registered) -> G (level pairs
//      joined, or two unjoined passes; V holds the token for the first)
//      -> S (coeff_token/A/B grouped into <= 3 words in slots 0..2; the
//      run piece appended to the last one or
//      sent after it) -> output FIFO (4 words) -> out
//   run walker: concatenates total_zeros and the emitted run_before
//      codes, four per cycle, into a 4-entry FIFO read by S. Its input is
//      a one-block queue (loaded at the A -> C move), so the next block
//      can enter C while the walker still works on the previous one.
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
    //     is dropped,
    // 6 = the fourth level of a token gets the third level's suffixLength
    //     (map composition one short),
    // 7 = the second pass of a big token (a level pair over 32 bits)
    //     loses lane 3,
    // 8 = the levelCode threshold 30 is taken as 32 (W's class: lc 30, 31
    //     coded as if below the limit of suffixLength 1, or as the
    //     19-bit escape at suffixLength 0)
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
    // levels are kept as 13-bit two's complement from L on (S2 clamps them
    // to +-2063; SIM checks the input range); flags use all 16 input bits
    reg  [12:0] lcoef [0:15];       // scan order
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
                    lcoef[gs] <= v[12:0];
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
    reg  [4:0]  b_nz, b_nsa;
    reg  [15:0] b_lo;
    reg  [3:0]  b_sa [0:15];        // nonzeros at or above position j (mod 16)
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
            // rank of a nonzero (1 = the highest): its level index is
            // rank - 1 - T1 (C), a gate-level popcount like b_nz
            b_nsa = popc16(b_sig & ~b_lo);
            b_sa[aj] = b_nsa[3:0];
        end
    end
    wire [4:0]  b_tc = popc16(b_sig);
    // trailing ones are the top 1..3 nonzeros (none past a non-+-1 one)
    wire        b_th1 = |(b_tone & b_top1), b_th2 = |(b_tone & b_top2), b_th3 = |(b_tone & b_top3);
    wire [1:0]  b_t1 = b_th3 ? 2'd3 : b_th2 ? 2'd2 : b_th1 ? 2'd1 : 2'd0;
    wire        b_s1 = |(b_top1 & lneg), b_s2 = |(b_top2 & lneg), b_s3 = |(b_top3 & lneg);

    // ---- A: analysis registers
    reg  [12:0] acoef [0:15];
    reg  [15:0] a_lmask, a_emask;
    reg  [2:0]  a_zl [0:15];
    reg  [3:0]  a_run [0:15];
    reg  [3:0]  a_sa [0:15];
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
                a_sa[ai]  <= b_sa[ai];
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
    wire [4:0]  a_nlv = a_tc - {3'd0, a_t1};           // levels (non-trailing-one nonzeros)
    wire [4:0]  a_ntok = a_nlv + 5'd3;                  // LV tokens: a_ntok[4:2] = ceil(levels / 4)
    // per position: level index li = rank - 1 - T1 (levels only); token li[3:2], lane li[1:0]
    reg  [3:0]  a_li [0:15];
    reg  [15:0] a_lane [0:3];       // [s][j]: position j is the level in lane s of its token
    integer     li_j;
    always @* begin
        for (li_j = 0; li_j < 16; li_j = li_j + 1) begin
            a_li[li_j] = a_sa[li_j] - 4'd1 - {2'd0, a_t1};
            a_lane[0][li_j] = a_lmask[li_j] && (a_li[li_j][1:0] == 2'd0);
            a_lane[1][li_j] = a_lmask[li_j] && (a_li[li_j][1:0] == 2'd1);
            a_lane[2][li_j] = a_lmask[li_j] && (a_li[li_j][1:0] == 2'd2);
            a_lane[3][li_j] = a_lmask[li_j] && (a_li[li_j][1:0] == 2'd3);
        end
    end

    // =====================================================================
    // C: coding registers and issue stage P
    // =====================================================================
    reg  [12:0] ccoef [0:15];
    reg  [15:0] c_lane [0:3];       // lane one-hots of all the block's levels
    reg  [1:0]  c_tok [0:15];       // token number of the level at each position
    reg  [15:0] c_cl [0:3];         // lane one-hots of the token P issues next
    reg  [1:0]  c_k;                // token number after that one
    reg  [2:0]  c_nlv;              // LV tokens left
    reg  [1:0]  pst;
    reg  [8:0]  c_ctw;
    reg  [4:0]  c_ctl;
    reg         c_need_run, c_slinit, c_t1lt3, c_first;

    // T: token register
    reg         t_valid;
    reg  [1:0]  t_typ;
    reg  [8:0]  t_code;
    reg  [4:0]  t_len;
    reg  [15:0] t_v [0:3];
    reg  [3:1]  t_h;                // lanes 1..3 present (lane 0: every LV token)
    reg         t_first, t_slinit, t_t1lt3, t_last, t_run;
    wire        w_rdy;
    wire        t_rdy = !t_valid || w_rdy;

    reg  [12:0] pv [0:3];
    reg  [15:0] p_nxt [0:3];        // the following token's lane one-hots
    integer     sj, sk;
    always @* begin
        for (sk = 0; sk < 4; sk = sk + 1) begin
            pv[sk] = 13'd0;
            for (sj = 0; sj < 16; sj = sj + 1) begin
                // the level at scan position j has index <= 15 - j (rank
                // <= 16 - j): lane k never takes positions j > 15 - k
                if (sj + sk <= 15)
                    pv[sk] = pv[sk] | (ccoef[sj] & {13{c_cl[sk][sj]}});
                p_nxt[sk][sj] = c_lane[sk][sj] && (c_tok[sj] == c_k);
            end
        end
    end

    wire        p_issue = t_rdy && (pst != P_IDLE);
    wire        p_lastc = (pst == P_CT) || (pst == P_LV && c_nlv == 3'd1);
    wire        wq_free;            // the walker queue can take this block's run piece
    assign a2c = a_full && (!a_need_run || wq_free) && ((pst == P_IDLE) || (p_lastc && t_rdy));

    integer ci, cs;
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
                for (cs = 0; cs < 4; cs = cs + 1)
                    t_v[cs] <= {{3{pv[cs][12]}}, pv[cs]};
                t_h      <= {|c_cl[3], |c_cl[2], |c_cl[1]};
                t_first  <= c_first;
                t_slinit <= c_slinit;
                t_t1lt3  <= c_t1lt3;
                case (pst)
                    P_CT: pst <= P_IDLE;
                    P_LV: begin
                        for (cs = 0; cs < 4; cs = cs + 1)
                            c_cl[cs] <= p_nxt[cs];
                        c_k     <= c_k + 2'd1;
                        c_nlv   <= c_nlv - 3'd1;
                        c_first <= 1'b0;
                        pst <= (c_nlv != 3'd1) ? P_LV : P_IDLE;
                    end
                    default: pst <= P_IDLE;
                endcase
            end
            if (a2c) begin
                for (ci = 0; ci < 16; ci = ci + 1) begin
                    ccoef[ci] <= acoef[ci];
                    c_tok[ci] <= a_li[ci][3:2];
                    for (cs = 0; cs < 4; cs = cs + 1)
                        c_cl[cs][ci] <= a_lane[cs][ci] && (a_li[ci][3:2] == 2'd0);
                end
                for (cs = 0; cs < 4; cs = cs + 1)
                    c_lane[cs] <= a_lane[cs];
                c_k        <= 2'd1;
                c_nlv      <= a_ntok[4:2];
                c_ctw      <= ({3'd0, a_ctc} << a_t1) | {6'd0, a_sgn};
                c_ctl      <= a_ctl + {3'd0, a_t1};
                c_need_run <= a_need_run;
                c_slinit   <= (a_tc > 5'd10) && (a_t1 != 2'd3);
                c_t1lt3    <= (a_t1 != 2'd3);
                c_first    <= 1'b1;
                pst        <= (a_ntok[4:2] != 3'd0) ? P_LV : P_CT;
            end
        end
    end

    // =====================================================================
    // W: levelCode, magnitude flags (4 lanes)
    // =====================================================================
    // One short carry chain per lane: with x = v ^ {16{sign}} (|v| - 1 for
    // v < 0, v for v > 0), levelCode = 2|v| - 2 + sign - adj (adj = 2 on
    // lane 0 of a block's first token when T1 < 3) is {x - n, sign},
    // n = !sign + adj/2. Only its bits 11:0 reach V (lvl_code), so the
    // chain is 11 bits (x - n as ~n - ~x: the CARRY4 DI operand is then
    // constant above bit 1, no LUT per bit) and its carry out (x[10:0] >= n)
    // gives "levelCode bits 16:12 not all zero" = x[15:12] != 0 or (x[11]
    // and no borrow), all the class below needs of them.
    // gt (|level| > 3 << (k-1), for Q's maps): on lanes 1..3 (n = !sign)
    // the chain gives |v| - 1, and |v| > t <=> |v| - 1 >= t, a reduction
    // that shares the class's; on lane 0 (adj) it comes from x directly:
    // |v| > t <=> sign ? x >= t : x > t. The levelCode's 8 limit flags
    // (< 14, < 30, < 15 << s for s = 1..6) form a thermometer (15 << 1 is
    // 30): w_m counts the thresholds 14, 30, 60, .. 960 that lc reaches,
    // so lc < limit(sl) <=> w_m <= sl for every sl = 0..6 (limit(0) = 14),
    // and the 19-bit escape (sl 0, lc < 30) is w_m <= 1. Each threshold
    // is a reduction (lc >> s >= 15: a bit above s + 3 set, or bits
    // s + 3..s all ones), no carry chain. Verified exhaustively (all
    // 16-bit levels, both adj values) against the 17-bit levelCode and the
    // comparisons they replace.
    reg         w_valid;
    reg  [1:0]  w_typ;
    reg  [8:0]  w_code;
    reg  [4:0]  w_len;
    reg  [11:0] w_lc [0:3];         // levelCode bits 11:0
    reg  [5:1]  w_gt [0:3];         // |level| > 3 << (k-1), k = 1..5
    reg  [2:0]  w_m [0:3];          // thresholds 14, 30, 60, .. 960 reached by the levelCode
    reg  [3:1]  w_h;
    reg         w_first, w_slinit, w_last, w_run;
    wire        q_rdy;
    assign      w_rdy = !w_valid || q_rdy;

    function [2:0] lc_cls;
        input [16:0] lc;
        reg [6:0] th;
        integer s;
        begin
            th[0] = (|lc[16:4]) || (&lc[3:1]);                      // >= 14
            for (s = 1; s <= 6; s = s + 1)                          // >= 15 << s
                th[s] = (|(lc >> (s + 4))) || (((lc >> s) & 17'd15) == 17'd15);
            if (BUG == 8)                                           // >= 32 for >= 30
                th[1] = |lc[16:5];
            lc_cls[2] = th[3];
            lc_cls[1] = (th[1] & ~th[3]) | th[5];
            lc_cls[0] = (th[0] & ~th[1]) | (th[2] & ~th[3]) | (th[4] & ~th[5]) | th[6];
        end
    endfunction
    function [5:1] gt_am1;          // |v| > 3 << (k-1) from a = |v| - 1
        input [15:0] a;
        integer k;
        begin
            for (k = 1; k <= 5; k = k + 1)
                gt_am1[k] = (|(a >> (k + 1))) || (((a >> (k - 1)) & 16'd3) == 16'd3);
        end
    endfunction
    function [5:1] gt_flags;
        input [15:0] x;
        input        sgn;
        integer k;
        begin
            for (k = 1; k <= 5; k = k + 1)
                gt_flags[k] = (|(x >> (k + 1)))
                              || ((((x >> (k - 1)) & 16'd3) == 16'd3) && (sgn || (|(x & ~(16'hFFFF << (k - 1))))));
        end
    endfunction

    reg  [15:0] wx [0:3];
    reg  [1:0]  wn [0:3];
    reg  [11:0] wd [0:3];           // {x[10:0] >= n, (x - n)[10:0]}
    reg  [16:0] wlc [0:3];          // levelCode; bits 16:12 = "any of them set" (for the class)
    integer     wk;
    always @* begin
        for (wk = 0; wk < 4; wk = wk + 1) begin
            wx[wk] = t_v[wk] ^ {16{t_v[wk][15]}};
            // n = !sign + adj/2, 0..2
            wn[wk] = (wk == 0 && t_first && t_t1lt3) ? {!t_v[wk][15], t_v[wk][15]} : {1'b0, !t_v[wk][15]};
            wd[wk] = {1'b1, 9'h1FF, ~wn[wk]} - {1'b0, t_v[wk][10:0] ^ {11{!t_v[wk][15]}}};
            wlc[wk] = {{5{(|wx[wk][15:12]) || (wx[wk][11] && wd[wk][11])}}, wd[wk][10:0], t_v[wk][15]};
        end
    end

    always @(posedge clk) begin
        if (rst)
            w_valid <= 1'b0;
        else if (w_rdy) begin
            w_valid  <= t_valid;
            w_typ    <= t_typ;
            w_code   <= t_code;
            w_len    <= t_len;
            for (wk = 0; wk < 4; wk = wk + 1) begin
                w_lc[wk] <= wlc[wk][11:0];
                w_gt[wk] <= (wk == 0) ? gt_flags(wx[wk], t_v[wk][15]) : gt_am1(wlc[wk][16:1]);
                w_m[wk]  <= lc_cls(wlc[wk]);
            end
            w_h      <= t_h;
            w_first  <= t_first;
            w_slinit <= t_slinit;
            w_last   <= t_last;
            w_run    <= t_run;
        end
    end

    // =====================================================================
    // Q: the four levels' suffixLength maps (9.2.2.1), composed
    // =====================================================================
    // Each level maps the suffixLength s it is coded with to the next one:
    // f(s) = s' + (s' < 6 && |level| > 3 << (s' - 1)), s' = max(s, 1).
    // Composed a stage before the loop (as carry lookahead does): for
    // every start value s = 1..6, q_sl[k] holds f_k-1(..f_0(s)), the
    // suffixLength of lane k (k = 1..3) and after the token (k = 4); an
    // absent lane is the identity. f(0) = f(1), so start 0 (the block's
    // first level, suffixLength 0) indexes entry 1. Verified exhaustively
    // against the chained update (sim/h264/test_cavlc.py, slmap test).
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

    reg         q_valid;
    reg  [1:0]  q_typ;
    reg  [8:0]  q_code;
    reg  [4:0]  q_len;
    reg  [11:0] q_lc [0:3];
    reg  [2:0]  q_m [0:3];
    reg  [17:0] q_sl [1:4];         // [k]: 6 entries of 3 bits, start s = 1 in bits 2:0
    reg  [3:1]  q_h;
    reg         q_first, q_slinit, q_last, q_run;
    wire        u_rdy;
    assign      q_rdy = !q_valid || u_rdy;

    reg  [17:0] smap [1:4];
    reg  [2:0]  sx;
    integer     qs, qk;
    always @* begin
        for (qs = 1; qs <= 6; qs = qs + 1) begin
            sx = qs;
            for (qk = 0; qk < 4; qk = qk + 1) begin
                if (qk == 0 || w_h[qk])
                    sx = sl_upd(sx, w_gt[qk]);
                smap[qk + 1][3 * (qs - 1) +: 3] = sx;
            end
        end
        if (BUG == 6)
            smap[3] = smap[2];
    end

    always @(posedge clk) begin
        if (rst)
            q_valid <= 1'b0;
        else if (q_rdy) begin
            q_valid  <= w_valid;
            q_typ    <= w_typ;
            q_code   <= w_code;
            q_len    <= w_len;
            for (qk = 0; qk < 4; qk = qk + 1) begin
                q_lc[qk] <= w_lc[qk];
                q_m[qk]  <= w_m[qk];
                q_sl[qk + 1] <= smap[qk + 1];
            end
            q_h      <= w_h;
            q_first  <= w_first;
            q_slinit <= w_slinit;
            q_last   <= w_last;
            q_run    <= w_run;
        end
    end

    // =====================================================================
    // U: suffixLength of every lane: one 6:1 mux of 3 bits each
    // =====================================================================
    reg         u_valid;
    reg  [1:0]  u_typ;
    reg  [8:0]  u_code;
    reg  [4:0]  u_len;
    reg  [11:0] u_lc [0:3];
    reg  [2:0]  u_sl [0:3];
    reg  [3:0]  u_lt;               // normal code (prefix < 15)
    reg         u_e19;              // lane 0, suffixLength 0: 19-bit escape
    reg  [3:1]  u_h;
    reg         u_last, u_first, u_run;
    reg  [2:0]  slreg;
    wire        v_rdy;
    assign      u_rdy = !u_valid || v_rdy;
    wire [2:0]  ust = q_first ? {2'd0, q_slinit} : slreg;   // start suffixLength
    wire [2:0]  uix = (ust == 3'd0) ? 3'd0 : ust - 3'd1;      // table entry (start 0 -> entry of 1)
    function [2:0] tsel;            // entry i of a 6-entry suffixLength table
        input [17:0] t;
        input [2:0]  i;
        begin
            case (i)
                3'd0: tsel = t[2:0];
                3'd1: tsel = t[5:3];
                3'd2: tsel = t[8:6];
                3'd3: tsel = t[11:9];
                3'd4: tsel = t[14:12];
                default: tsel = t[17:15];
            endcase
        end
    endfunction
    wire [2:0]  usl1 = tsel(q_sl[1], uix);
    wire [2:0]  usl2 = tsel(q_sl[2], uix);
    wire [2:0]  usl3 = tsel(q_sl[3], uix);
    wire [2:0]  usl4 = tsel(q_sl[4], uix);
    integer     uk;

    always @(posedge clk) begin
        if (rst) begin
            u_valid <= 1'b0;
            slreg   <= 3'd0;
        end else if (u_rdy) begin
            u_valid <= q_valid;
            u_typ   <= q_typ;
            u_code  <= q_code;
            u_len   <= q_len;
            for (uk = 0; uk < 4; uk = uk + 1)
                u_lc[uk] <= q_lc[uk];
            u_sl[0] <= ust;
            u_sl[1] <= usl1;
            u_sl[2] <= usl2;
            u_sl[3] <= usl3;
            // lc < limit(sl) <=> class <= sl (W)
            u_lt[0] <= (q_m[0] <= ust);
            u_lt[1] <= (q_m[1] <= usl1);
            u_lt[2] <= (q_m[2] <= usl2);
            u_lt[3] <= (q_m[3] <= usl3);
            u_e19   <= (ust == 3'd0) && (q_m[0] <= 3'd1);
            u_h     <= q_h;
            u_last  <= q_last;
            u_first <= q_first;
            u_run   <= q_run;
            if (q_valid && q_typ == TK_LV)
                slreg <= usl4;
        end
    end

    // =====================================================================
    // V: level_prefix + level_suffix words {len[4:0], code[12:0]}
    // =====================================================================
    // Only levelCode bits 11:0 reach the word: the prefix is lc >> sl < 15
    // when lt (4 bits), the suffix of a plain code is lc's low sl <= 6
    // bits, the escape suffix is (lc - limit) mod 4096, and the 19-bit
    // escape's 4 bits lc - 14 equal (lc - 30) mod 16, the escape
    // difference at suffixLength 0. Exhaustively equal (every 17-bit lc,
    // sl 0..6, the lt/e19 the design gives) to the 17-bit form it replaces.
    function [17:0] lvl_code;
        input [11:0] lc;
        input [2:0]  sl;            // 0..6
        input        lt;            // lc < limit: plain prefix/suffix
        input        e19;           // sl == 0, 14 <= lc < 30
        reg [11:0] e;
        reg [3:0]  p;
        begin
            p = lc >> sl;
            e = lc - ((sl == 3'd0) ? 12'd30 : (12'd15 << sl));
            if (lt)
                lvl_code = {{1'b0, p} + 5'd1 + {2'd0, sl}, 6'd0, (7'd1 << sl) | (lc[6:0] & ~(7'h7F << sl))};
            else if (e19)
                lvl_code = {5'd19, 9'd1, e[3:0]};
            else
                lvl_code = {5'd28, 1'b1, e};
        end
    endfunction

    // V is a two-entry skid stage (cp18: the combinational ready from S
    // back through V, U, W, T to C's clock enables was clk_core's worst
    // path, 13 hops). V is the head that G reads; X catches U's token when
    // G does not take V in the same clock. Upstream sees v_rdy = !x_valid,
    // a register, so the ready of U/Q/W/T/C is made of valid bits only, and
    // s_rdy drives only S, G, V and X. Throughput stays one token per clock
    // and the U -> V -> G latency is unchanged (X is filled only on a
    // stall); the extra entry lets the upstream run one token further.
    localparam TW = 1 + 4 * 18 + 9 + 5 + 4 + 3;   // token: big, 4 x {code, len}, ct, ctl, has[3:0], hasct, run, last
    reg         v_valid, x_valid;
    reg  [TW-1:0] v_tok, x_tok;
    wire        g_en;               // G loads (S takes G or G empty)
    assign      v_rdy = !x_valid;               // registered: U -> V/X move
    wire        v_en;               // V loads (G takes V's token, last pass, or V empty)
    wire        u_mv = u_valid && !x_valid;     // U's token moves this clock
    wire [17:0] lw0 = lvl_code(u_lc[0], u_sl[0], u_lt[0], u_e19);
    wire [17:0] lw1 = lvl_code(u_lc[1], u_sl[1], u_lt[1], 1'b0);
    wire [17:0] lw2 = lvl_code(u_lc[2], u_sl[2], u_lt[2], 1'b0);
    wire [17:0] lw3 = lvl_code(u_lc[3], u_sl[3], u_lt[3], 1'b0);
    wire        u_lv = (u_typ == TK_LV);
    // a + b > 32 as gates (no '+', which maps to a CARRY4 chain)
    function gt32;
        input [4:0] a, b;
        integer j;
        reg c;
        reg [4:0] s;
        begin
            c = 1'b0;
            for (j = 0; j < 5; j = j + 1) begin
                s[j] = a[j] ^ b[j] ^ c;
                c = (a[j] & b[j]) | (a[j] & c) | (b[j] & c);
            end
            gt32 = c && (s != 5'd0);
        end
    endfunction
    // big: a level pair over 32 bits (G takes the token unjoined; decided
    // here so that V/X's load enable sees a register)
    wire        u_big = u_lv && (gt32(lw0[17:13], u_h[1] ? lw1[17:13] : 5'd0)
                                 || (u_h[2] && gt32(lw2[17:13], u_h[3] ? lw3[17:13] : 5'd0)));
    // U's token: {big, lane 3..0 as {len[4:0], code[12:0]}, ct, ctl, has[3:0], hasct, run, last}
    wire [TW-1:0] u_tok = {u_big, lw3, lw2, lw1, lw0, u_code, u_len, u_lv && u_h[3], u_lv && u_h[2], u_lv && u_h[1], u_lv,
                           u_first, u_run, u_last};
    wire [TW-1:0] v_d = x_valid ? x_tok : u_tok;  // select is a register

    always @(posedge clk) begin
        if (rst) begin
            v_valid <= 1'b0;
            x_valid <= 1'b0;
        end else begin
            if (v_en) begin
                v_valid <= x_valid || u_mv;
                v_tok   <= v_d;
            end
            // X: empties into V; fills when U moves while V is held
            if (x_valid) begin
                if (v_en)
                    x_valid <= 1'b0;
            end else if (u_mv && !v_en && BUG != 5)
                x_valid <= 1'b1;
            if (!x_valid && !v_en)
                x_tok <= u_tok;
        end
    end
    wire [12:0] v_c0, v_c1, v_c2, v_c3;
    wire [4:0]  v_l0, v_l1, v_l2, v_l3;
    wire [8:0]  v_ct;
    wire [4:0]  v_ctl;
    wire [3:0]  v_has;
    wire        v_hasct, v_run, v_last, v_bigr;
    assign {v_bigr, v_l3, v_c3, v_l2, v_c2, v_l1, v_c1, v_l0, v_c0, v_ct, v_ctl, v_has, v_hasct, v_run, v_last} = v_tok;
`ifdef SIM
    // S2 clamps levels to +-2063 (Baseline, level_prefix <= 15 at suffixLength 0);
    // n_lvl_err counts violations (the bench requires 0)
    reg [31:0] n_lvl_err = 0;
    integer    sk_;
    // checked at the input: from L on the levels are 13 bits wide
    reg [15:0] lv_;
    always @(posedge clk)
        if (!rst && in_fire)
            for (sk_ = 0; sk_ < 4; sk_ = sk_ + 1) begin
                lv_ = in_data[16 * sk_ +: 16];
                if (!(bkind == KAC && lcnt == 2'd0 && sk_ == 0)          // AC: the DC is ignored
                    && (lv_[15] ? -lv_ : lv_) > 16'd2063) begin
                    $display("%0t: h264_cavlc: ERROR: |level| > 2063", $time);
                    n_lvl_err = n_lvl_err + 1;
                end
            end
    // the full 17-bit levelCode (W keeps bits 11:0), through W, Q, U
    reg [16:0] w_lcs [0:3], q_lcs [0:3], u_lcs [0:3];
    always @(posedge clk)
        for (sk_ = 0; sk_ < 4; sk_ = sk_ + 1) begin
            if (w_rdy)
                w_lcs[sk_] <= {(t_v[sk_][15] ? -t_v[sk_] : t_v[sk_]), 1'b0} - 17'd2 + {16'd0, t_v[sk_][15]}
                              - ((sk_ == 0 && t_first && t_t1lt3) ? 17'd2 : 17'd0);
            if (q_rdy)
                q_lcs[sk_] <= w_lcs[sk_];
            if (u_rdy)
                u_lcs[sk_] <= q_lcs[sk_];
        end
    always @(posedge clk)
        if (!rst && u_valid && v_rdy && u_typ == TK_LV)
            for (sk_ = 0; sk_ < 4; sk_ = sk_ + 1)
                if ((sk_ == 0 || u_h[sk_])
                    && u_lcs[sk_] >= ((u_sl[sk_] == 3'd0) ? 17'd30 : (17'd15 << u_sl[sk_])) + 17'd4096) begin
                    $display("%0t: h264_cavlc: ERROR: level outside the Baseline escape range", $time);
                    n_lvl_err = n_lvl_err + 1;
                end
`endif

    // =====================================================================
    // G: level pairs joined, {lane 0, lane 1} and {lane 2, lane 3}
    // =====================================================================
    // G's two fields A (g_p01) and B (g_p23) are the token's level pieces;
    // absent pieces have length 0 and value 0. Normally A = pair 01 and
    // B = pair 23, each joined. A token with a pair over 32 bits ("big",
    // 4-6 % of tokens) goes through G unjoined, in two passes:
    // {coeff_token, A = lane 0, B = lane 1}, then {A = lane 2, B = lane 3}
    // with the run piece and the last flag. V keeps the token during the
    // first pass (g_hold: G holds pass 1). A big token without lane 2 takes
    // one pass. Each pass is grouped by S like a normal token (no field is
    // over 28 bits), so S has no split mode; its words are never more than
    // every piece alone. S spends >= 2 clocks on one of the two passes
    // (a pair over 32 bits is two words), so the extra G load costs no
    // output clock. The split is decided at the U -> V/X move (u_big, a
    // token bit), so v_en is made of registers and s_rdy only.
    reg         g_valid;
    reg  [8:0]  g_ct;
    reg  [4:0]  g_ctl;
    reg  [31:0] g_p01, g_p23;
    reg  [5:0]  g_lp01, g_lp23;
    reg         g_hasct, g_run, g_last;
    reg         g_hold;             // G holds pass 1 of a two-pass token (V keeps it)
    wire        s_rdy;
    assign      g_en = !g_valid || s_rdy;
    wire [4:0]  vl0 = v_has[0] ? v_l0 : 5'd0;
    wire [4:0]  vl1 = v_has[1] ? v_l1 : 5'd0;
    wire [4:0]  vl2 = v_has[2] ? v_l2 : 5'd0;
    wire [4:0]  vl3 = v_has[3] ? v_l3 : 5'd0;
    wire [12:0] vc0 = v_has[0] ? v_c0 : 13'd0;
    wire [12:0] vc1 = v_has[1] ? v_c1 : 13'd0;
    wire [12:0] vc2 = v_has[2] ? v_c2 : 13'd0;
    wire [12:0] vc3 = v_has[3] ? v_c3 : 13'd0;
    wire [5:0]  vl01 = {1'b0, vl0} + {1'b0, vl1};
    wire [5:0]  vl23 = {1'b0, vl2} + {1'b0, vl3};
    wire        v_big = v_bigr;     // registered at the U -> V/X move
`ifdef SIM
    always @(posedge clk)
        if (!rst && v_valid && v_bigr != (gt32(vl0, vl1) || gt32(vl2, vl3))) begin
            $display("%0t: h264_cavlc: ERROR: V's big flag disagrees with its lengths", $time);
            n_lvl_err = n_lvl_err + 1;
        end
`endif
    wire        v_p1 = v_big && v_has[2] && !g_hold;    // this load is pass 1 of two
    assign      v_en = !v_valid || (g_en && !v_p1);
    // the unjoined lanes of this pass
    wire [12:0] vca = g_hold ? vc2 : vc0;
    wire [4:0]  vla = g_hold ? vl2 : vl0;
    wire [12:0] vcb = (g_hold && BUG == 7) ? 13'd0 : g_hold ? vc3 : vc1;
    wire [4:0]  vlb = (g_hold && BUG == 7) ? 5'd0 : g_hold ? vl3 : vl1;
    // S's grouping sums, registered here (S then starts from registers):
    // A + B, coeff_token + A, all three, and their fits in 32 bits
    wire [5:0]  gla = v_big ? {1'b0, vla} : vl01;
    wire [5:0]  glb = v_big ? {1'b0, vlb} : vl23;
    wire [4:0]  glc = (v_hasct && !g_hold) ? v_ctl : 5'd0;
    wire [6:0]  glab = {1'b0, gla} + {1'b0, glb};
    wire [6:0]  glca = {2'd0, glc} + {1'b0, gla};
    wire [7:0]  glall = {1'b0, glab} + {3'd0, glc};
    reg  [5:0]  g_lab, g_lca, g_all;
    reg         g_fab, g_fca, g_fall;

    always @(posedge clk)
        if (g_en) begin
            g_lab  <= glab[5:0];
            g_lca  <= glca[5:0];
            g_all  <= glall[5:0];
            g_fab  <= (glab <= 7'd32);
            g_fca  <= (glca <= 7'd32);
            g_fall <= (glall <= 8'd32);
        end

    always @(posedge clk) begin
        if (rst) begin
            g_valid <= 1'b0;
            g_hold  <= 1'b0;
        end else if (g_en) begin
            g_valid <= v_valid;
            g_hold  <= v_valid && v_p1;
            g_ct    <= (v_hasct && !g_hold) ? v_ct : 9'd0;
            g_ctl   <= glc;
            g_p01   <= v_big ? {19'd0, vca} : (({19'd0, vc0} << vl1) | {19'd0, vc1});
            g_lp01  <= gla;
            g_p23   <= v_big ? {19'd0, vcb} : (({19'd0, vc2} << vl3) | {19'd0, vc3});
            g_lp23  <= glb;
            g_hasct <= v_hasct && !g_hold;
            g_run   <= v_run && !v_p1;
            g_last  <= v_last && !v_p1;
        end
    end

    // =====================================================================
    // S: token pieces -> word slots 0..2, then the run piece (appended to
    // the last word if it fits, else one more word)
    // =====================================================================
    // {coeff_token, A, B} grouped greedily into <= 3 words (as the K = 2
    // engine grouped its three pieces). A and B are <= 32 bits and
    // coeff_token <= 16, so the occupied slots are always 0..g_lst (a
    // coeff_token-alone slot needs coeff_token present; B is present when
    // A and B do not fit in one word).
    wire [5:0]  g_lc = {1'b0, g_ctl};
    wire [31:0] g_c  = {23'd0, g_ct};
    wire [31:0] g_ab = (g_p01 << g_lp23) | g_p23;
    reg  [31:0] g_w0, g_w1;
    reg  [5:0]  g_l0, g_l1, g_ll;
    reg  [1:0]  g_lst;              // last occupied slot
    always @* begin
        g_w1 = 32'd0; g_l1 = 6'd0;
        if (g_fall) begin                           // one word
            g_w0 = (g_c << g_lab) | g_ab;           g_l0 = g_all;
            g_lst = 2'd0;                           g_ll = g_all;
        end else if (g_fca) begin                   // coeff_token + A | B
            g_w0 = (g_c << g_lp01) | g_p01;         g_l0 = g_lca;
            g_w1 = g_p23;                           g_l1 = g_lp23;
            g_lst = 2'd1;                           g_ll = g_lp23;
        end else if (g_fab) begin                   // coeff_token | A + B
            g_w0 = g_c;                             g_l0 = g_lc;
            g_w1 = g_ab;                            g_l1 = g_lab;
            g_lst = 2'd1;                           g_ll = g_lab;
        end else begin                              // coeff_token | A | B (slot 2 = B)
            g_w0 = g_c;                             g_l0 = g_lc;
            g_w1 = g_p01;                           g_l1 = g_lp01;
            g_lst = 2'd2;                           g_ll = g_lp23;
        end
    end

    reg         s_valid;
    reg  [31:0] s_w0, s_w1, s_w2;
    reg  [5:0]  s_l0, s_l1, s_l2, s_ll;
    reg  [1:0]  s_idx, s_lst;       // current slot (3: the run piece alone), last slot
    reg         s_run, s_ct, s_last;

    wire        rf_empty;           // run FIFO (walker -> S)
    wire [31:0] rf_acc;
    wire [5:0]  rf_len;
    wire        of_full;            // output FIFO (S -> out)

    reg  [31:0] s_cw;
    reg  [5:0]  s_cl;
    always @* begin
        case (s_idx)
            2'd0: begin s_cw = s_w0; s_cl = s_l0; end
            2'd1: begin s_cw = s_w1; s_cl = s_l1; end
            default: begin s_cw = s_w2; s_cl = s_l2; end
        endcase
    end
    wire        s_atl = (s_idx == s_lst);           // the token's last grouped word
    wire        s_rw = (s_idx == 2'd3);             // the run piece alone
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
                s_idx <= s_atl ? 2'd3 : s_idx + 2'd1;
            if (s_rdy) begin
                s_valid <= g_valid;
                s_w0    <= g_w0;
                s_w1    <= g_w1;
                s_w2    <= g_p23;
                s_l0    <= g_l0;
                s_l1    <= g_l1;
                s_l2    <= g_lp23;
                s_ll    <= g_ll;
                s_idx   <= 2'd0;
                s_lst   <= g_lst;
                s_run   <= g_run;
                s_ct    <= g_hasct;
                s_last  <= g_last;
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
    // run walker: total_zeros, then the emitted run_before codes, 4/cycle
    // =====================================================================
    // Code i of a block's run piece is total_zeros (i = 0) or the
    // run_before of the emitted nonzero of rank i (the emitted nonzeros
    // are the top ones, so their rank among the emitted equals a_sa, 1..15;
    // positions that emit nothing get rank 0). Step k takes codes 4k..4k+3:
    // lane m selects the position whose rank is {k, m} (one LUT per
    // position and lane, from registers), then a 16-way AND-OR of 7 bits.
    // The block's last step is popcount(emask)[3:2]. W1 joins the four
    // codes in two pairs, the accumulator adds both pairs per cycle.
    // Input queue (one block): loaded at the A -> C move, taken by the
    // walker when it is idle or on its last step. The next block can move
    // to C while the walker still works on this one (its codes are
    // needed only when the block's last token reaches S).
    reg         wq_valid;
    reg  [3:0]  wq_rk [0:15];
    reg  [6:0]  wq_rbc [0:15];
    reg  [6:0]  wq_tzc;
    reg  [1:0]  wq_lst;
    reg         r_busy;
    reg  [3:0]  r_rk [0:15];
    reg  [6:0]  r_rbc [0:15];
    reg  [6:0]  r_tzc;
    reg  [1:0]  r_k, r_lst;         // current step, last step
    reg         q1_valid, q1_end;
    reg  [3:0]  q1_l [0:3];
    reg  [2:0]  q1_c [0:3];
    reg         q2_valid, q2_end;
    reg  [13:0] q2_p01, q2_p23;     // a pair: <= 3 + 11 value bits
    reg  [4:0]  q2_l23;
    reg  [5:0]  q2_ls;              // all four codes
    reg  [31:0] r_acc;
    reg  [5:0]  r_alen;
    wire        rf_full;
    wire        r_adv = !(q2_valid && q2_end && rf_full);
    wire        r_issue = r_busy && r_adv;
    wire        r_end = (r_k == r_lst);
    wire        r_busy_end = !r_busy || (r_issue && r_end);  // walker idle or on its last step
    wire        wq_take = wq_valid && r_busy_end;
    assign      wq_free = !wq_valid || wq_take;

    wire [4:0]  wq_npc = popc16(a_emask);   // run_before codes (<= 15)
    reg  [6:0]  rc [0:3];
    integer     rj, rm;
    always @* begin
        for (rm = 0; rm < 4; rm = rm + 1) begin
            rc[rm] = 7'd0;
            for (rj = 0; rj < 16; rj = rj + 1)
                if (r_rk[rj] == {r_k, rm[1:0]})
                    rc[rm] = rc[rm] | r_rbc[rj];
        end
        if (r_k == 2'd0)            // rank 0 is never a position's: lane 0 of step 0
            rc[0] = r_tzc;
    end

    integer wi;
    always @(posedge clk) begin
        if (rst) begin
            r_busy   <= 1'b0;
            q1_valid <= 1'b0;
            q2_valid <= 1'b0;
            wq_valid <= 1'b0;
        end else begin
            if (r_adv) begin
                q1_valid <= r_issue;
                q1_end   <= r_end;
                for (wi = 0; wi < 4; wi = wi + 1) begin
                    q1_l[wi] <= rc[wi][6:3];
                    q1_c[wi] <= rc[wi][2:0];
                end
                q2_valid <= q1_valid;
                q2_end   <= q1_end;
                q2_p01   <= ({11'd0, q1_c[0]} << q1_l[1]) | {11'd0, q1_c[1]};
                q2_p23   <= ({11'd0, q1_c[2]} << q1_l[3]) | {11'd0, q1_c[3]};
                q2_l23   <= {1'b0, q1_l[2]} + {1'b0, q1_l[3]};
                q2_ls    <= {2'd0, q1_l[0]} + {2'd0, q1_l[1]} + {2'd0, q1_l[2]} + {2'd0, q1_l[3]};
                if (r_issue) begin
                    r_k <= r_k + 2'd1;
                    if (r_end)
                        r_busy <= 1'b0;
                end
            end
            if (wq_take) begin
                r_busy <= 1'b1;
                r_k    <= 2'd0;
                r_lst  <= wq_lst;
                r_tzc  <= wq_tzc;
                for (wi = 0; wi < 16; wi = wi + 1) begin
                    r_rk[wi]  <= wq_rk[wi];
                    r_rbc[wi] <= wq_rbc[wi];
                end
            end
            if (wq_take)
                wq_valid <= 1'b0;
            if (a2c && a_need_run) begin
                wq_valid <= 1'b1;
                wq_lst   <= wq_npc[3:2];
                wq_tzc   <= a_tzc;
                for (wi = 0; wi < 16; wi = wi + 1) begin   // run_before table here
                    wq_rk[wi]  <= a_emask[wi] ? a_sa[wi] : 4'd0;
                    wq_rbc[wi] <= cavlc_rb(a_zl[wi], a_run[wi]);
                end
            end
        end
    end
    wire [31:0] acc_next = (r_acc << q2_ls) | ({18'd0, q2_p01} << q2_l23) | {18'd0, q2_p23};
    wire [5:0]  alen_next = r_alen + q2_ls;
    wire        rf_push = q2_valid && q2_end && r_adv;
    always @(posedge clk) begin
        if (rst) begin
            r_acc  <= 32'd0;
            r_alen <= 6'd0;
        end else if (q2_valid && r_adv) begin
            r_acc  <= q2_end ? 32'd0 : acc_next;    // restart for the next block
            r_alen <= q2_end ? 6'd0 : alen_next;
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
    wire busy_any = lfull || a_full || (pst != P_IDLE) || t_valid || w_valid || q_valid || u_valid || g_valid || wq_valid || r_busy
                    || q1_valid || q2_valid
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
