// s2_quant: the shared 4-lane quantiser + dequantiser of S2 (Phase 6b R2).
//
// One row of 4 values per cycle enters through the port (q_we), which the
// arbiter in s2_xform hands to one requester at a time (AC blocks, luma DC,
// chroma DC). Fixed-latency pipeline, no stall (all receivers reserve room
// before the arbiter grants):
//   Qb  |x|, sign, MF, rounding f, shift (from the row tag)
//   Qc  |x| * MF          (DSP48 M)
//   Qd  + f               (DSP48 P)
//   Qs  >> qbits (fixed 15, then qP/6 [+1]); per-lane nonzero flags
//   Qe  clamp to +-2063, sign -> levels (qe_*), TotalCoeff
//   Da  level * v         (v = normAdjust4x4, LevelScale4x4 = 16 v; DSP48 A, M)
//   Db  product register  (DSP48 P)
//   Dc  scale step by qP/6 -> d (dq_*)
// Qs / Qe and Db are timing stages (cp24: qd_p -> shift -> clamp -> negate
// -> TotalCoeff was one clock; DSP M -> fabric scale step another): don't
// merge them back (hand-over 4.2).
// Modes (s2_func.vh): M_AC quantises and dequantises a block row (lane 0
// of row 0 forced to 0 when the DC goes to a DC path); M_LQ/M_CQ quantise
// a DC row (MF(qP%6,0,0), qbits + 1, 2f), no dequant; M_LD/M_CD pass the
// value through the quantiser unchanged (MF 1, f 0, shift 0, no clamp) and
// dequantise it per 8.5.10 / 8.5.11. Dequant formulas (flat scaling,
// LevelScale = 16 v), equal to the standard's for every qP 0..51:
//   AC (8.5.12.1)     d   = (c v) << qP/6
//   luma DC (8.5.10)  dcY = (f v) << (qP/6 - 2)                   qP/6 >= 2
//                         = ((f v) + 2^(1 - qP/6)) >> (2 - qP/6)    qP/6 <  2
//                         (both = (((f v) << qP/6) + 2) >> 2)
//   chroma DC (8.5.11) dcC = ((f v) << qPc/6) >> 1
`timescale 1ps / 1ps
module s2_quant (
    input             clk,
    input             rst,
    input             q_we,
    input  [71:0]     q_x,          // 4 x s18
    input  [19:0]     q_tag,
    output reg        qe_v,
    output reg [71:0] qe_val,       // 4 x s18: levels (Q modes) or pass-through (D modes)
    output reg [19:0] qe_tag,
    output reg        qe_last,      // last row of the transaction
    output reg [4:0]  qe_tc,        // TotalCoeff so far (whole block on qe_last)
    output reg        dq_v,         // dequantised rows (modes AC, LD, CD)
    output reg [79:0] dq_d,         // 4 x s20
    output reg [19:0] dq_tag
);
`include "s2/s2_func.vh"
    localparam LMAX = 2063;

    // tag fields
    `define T_MODE(t)  t[19:17]
    `define T_ROW(t)   t[11:10]
    `define T_M6(t)    t[9:7]
    `define T_Q6(t)    t[6:3]
    `define T_INTER(t) t[2]
    `define T_DCSEP(t) t[1]

    // ---------------------------------------------------------------- Qb
    wire [2:0] in_mode = `T_MODE(q_tag);
    wire       in_byp  = in_mode == M_LD || in_mode == M_CD;
    wire       in_dcq  = in_mode == M_LQ || in_mode == M_CQ;
    wire [23:0] rnd_ac = f_rnd3(`T_Q6(q_tag)) >> `T_INTER(q_tag);
    reg         qb_v;
    reg  [19:0] qb_tag;
    reg  [17:0] qb_ax [0:3];
    reg  [13:0] qb_mf [0:3];
    reg  [3:0]  qb_neg;
    reg  [24:0] qb_rnd;
    reg  [4:0]  qb_sh;
    reg         qb_byp;
    reg signed [17:0] xi;
    integer i1, i2, i4, i5, i6, iz;
    always @(posedge clk) begin
        qb_v <= !rst && q_we;
        if (q_we) begin
            qb_tag <= q_tag;
            qb_byp <= in_byp;
            qb_rnd <= in_byp ? 25'd0 : in_dcq ? {rnd_ac, 1'b0} : {1'b0, rnd_ac};
            qb_sh  <= in_byp ? 5'd0 : `T_Q6(q_tag) + in_dcq;    // after the fixed >> 15
            for (i1 = 0; i1 < 4; i1 = i1 + 1) begin
                xi = q_x[18*i1 +: 18];
                if (in_mode == M_AC && `T_DCSEP(q_tag) && `T_ROW(q_tag) == 2'd0 && i1 == 0)
                    xi = 18'sd0;
                qb_neg[i1] <= xi < 0;
                qb_ax[i1]  <= xi < 0 ? -xi : xi;
                qb_mf[i1]  <= in_byp ? 14'd1 : f_mf(`T_M6(q_tag), in_dcq ? 2'd0 : f_cls(`T_ROW(q_tag), i1[1:0]));
            end
        end
    end

    // ---------------------------------------------------------------- Qc, Qd (DSP48)
    reg         qc_v, qd_v;
    reg  [19:0] qc_tag, qd_tag;
    reg  [3:0]  qc_neg, qd_neg;
    reg  [24:0] qc_rnd;
    reg  [4:0]  qc_sh, qd_sh;
    reg  [17:0] qd_msk;             // ~0 << qd_sh: the bits that survive the shift
    reg         qc_byp, qd_byp;
    reg  [31:0] qc_m [0:3];
    reg  [32:0] qd_p [0:3];
    always @(posedge clk) begin
        qc_v <= !rst && qb_v;
        qd_v <= !rst && qc_v;
        qc_tag <= qb_tag; qc_neg <= qb_neg; qc_rnd <= qb_rnd; qc_sh <= qb_sh; qc_byp <= qb_byp;
        qd_tag <= qc_tag; qd_neg <= qc_neg; qd_sh <= qc_sh; qd_byp <= qc_byp;
        qd_msk <= 18'h3ffff << qc_sh;
        for (i2 = 0; i2 < 4; i2 = i2 + 1) begin
            qc_m[i2] <= qb_ax[i2] * qb_mf[i2];
            qd_p[i2] <= qc_m[i2] + qc_rnd;
        end
    end

    // ---------------------------------------------------------------- Qs
    // |level| = (|x| MF + f) >> (15 + qP/6 [+ 1 for DC]): a fixed >> 15,
    // then a 10-way shift of an 18-bit value; bypass rows skip both (their
    // shift is 0, mask all ones). Nonzero flag: a bit at or above the shift.
    reg         qs_v;
    reg  [19:0] qs_tag;
    reg  [3:0]  qs_neg, qs_nz;
    reg         qs_byp;
    reg  [71:0] qs_z;               // 4 x shifted, before the clamp
    reg  [17:0] t18;
    always @(posedge clk) begin
        qs_v <= !rst && qd_v;
        qs_tag <= qd_tag; qs_neg <= qd_neg; qs_byp <= qd_byp;
        for (iz = 0; iz < 4; iz = iz + 1) begin
            t18 = qd_byp ? qd_p[iz][17:0] : qd_p[iz][32:15];
            qs_z[18*iz +: 18] <= t18 >> qd_sh;
            qs_nz[iz] <= qd_byp ? |qd_p[iz][17:0] : |(qd_p[iz][32:15] & qd_msk);
        end
    end

    // ---------------------------------------------------------------- Qe
    reg  [4:0]  tc_acc;             // nonzero count of the rows so far
    wire [2:0]  qs_mode = `T_MODE(qs_tag);
    wire        qs_last = qs_mode == M_CQ || qs_mode == M_CD || `T_ROW(qs_tag) == 2'd3;
    wire [2:0]  nz = qs_nz[0] + qs_nz[1] + qs_nz[2] + qs_nz[3];
`ifdef S2_BROKEN_QSNEG
    // deliberately broken: the sign is taken one stage early (not carried through Qs)
    wire [3:0]  qe_neg_in = qd_neg;
`else
    wire [3:0]  qe_neg_in = qs_neg;
`endif
    reg  [17:0] zc;
    always @(posedge clk) begin
        qe_v <= !rst && qs_v;
        qe_tag <= qs_tag;
        qe_last <= qs_last;
        for (i4 = 0; i4 < 4; i4 = i4 + 1) begin
            zc = (!qs_byp && qs_z[18*i4 +: 18] > LMAX) ? 18'd2063 : qs_z[18*i4 +: 18];
            qe_val[18*i4 +: 18] <= qe_neg_in[i4] ? -zc : zc;
        end
        if (qs_v) begin
            qe_tc <= (`T_ROW(qs_tag) == 2'd0 ? 5'd0 : tc_acc) + nz;
            tc_acc <= (`T_ROW(qs_tag) == 2'd0 ? 5'd0 : tc_acc) + nz;
        end
    end

    // ---------------------------------------------------------------- Da, Db, Dc
    wire [2:0] qe_mode = `T_MODE(qe_tag);
    reg         da_v, db_v;
    reg  [19:0] da_tag, db_tag;
    reg  signed [23:0] da_x [0:3];
    reg  signed [23:0] db_x [0:3];
    reg  signed [17:0] lv;
    reg  [4:0]  vv;
    always @(posedge clk) begin
        da_v <= !rst && qe_v && (qe_mode == M_AC || qe_mode == M_LD || qe_mode == M_CD);
        da_tag <= qe_tag;
        db_v <= !rst && da_v;
        db_tag <= da_tag;
        for (i5 = 0; i5 < 4; i5 = i5 + 1) begin
            lv = qe_val[18*i5 +: 18];
            vv = f_v(`T_M6(qe_tag), qe_mode == M_AC ? f_cls(`T_ROW(qe_tag), i5[1:0]) : 2'd0);
            da_x[i5] <= lv * $signed({1'b0, vv});
            db_x[i5] <= da_x[i5];
        end
    end

    // AC: d = x << qP/6; luma DC: ((x << qP/6) + 2) >> 2 (equals the
    // 8.5.10 forms: x << (qP/6 - 2) for qP/6 >= 2, (x + 2^(1 - qP/6)) >>
    // (2 - qP/6) below); chroma DC: (x << qPc/6) >> 1. |x| < 2^23.
`ifdef S2_BROKEN_DBTAG
    // deliberately broken: the scale step reads the tag one stage early (not carried through Db)
    wire [2:0] da_mode = `T_MODE(da_tag);
    wire [3:0] da_q6 = `T_Q6(da_tag);
`else
    wire [2:0] da_mode = `T_MODE(db_tag);
    wire [3:0] da_q6 = `T_Q6(db_tag);
`endif
    reg signed [31:0] dl, dr;
`ifdef SIM
    reg [31:0] n_err;
    initial n_err = 0;
`endif
    always @(posedge clk) begin
        dq_v <= !rst && db_v;
        dq_tag <= db_tag;
        for (i6 = 0; i6 < 4; i6 = i6 + 1) begin
            dl = db_x[i6] <<< da_q6;
            if (da_mode == M_LD)
                dr = (dl + 32'sd2) >>> 2;
            else if (da_mode == M_CD)
                dr = dl >>> 1;
            else
                dr = dl;
            dq_d[20*i6 +: 20] <= dr[19:0];
`ifdef SIM
            if (db_v && (dr < -32'sd524288 || dr > 32'sd524287)) begin
                $display("%0t ps: s2_quant: ERROR: dequantised value %0d exceeds 20 bits", $time, dr);
                n_err = n_err + 1;
            end
`endif
        end
    end
    `undef T_MODE
    `undef T_ROW
    `undef T_M6
    `undef T_Q6
    `undef T_INTER
    `undef T_DCSEP
endmodule
