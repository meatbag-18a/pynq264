// s2_ldc: Intra 16x16 luma DC path of S2 (Phase 6b R2).
//
// Collector: the arbiter captures W[0][0] of each I16 luma block as its
// AC transaction enters the quantiser (cap). After 16 blocks the set is
// full; the AC path does not grant another I16 luma block until this unit
// has taken the set (coll_full). Blocks are tagged with the set's
// generation bit (coll_gen) so the inverse stage pairs them with the right
// dcY.
//
// Unit (one set at a time):
//   take set -> forward 4x4 Hadamard, (v + 1) >> 1 (8 cycles, one butterfly;
//      A2, 2026-12-11: was two butterflies with indexed operands, 4 cycles)
//   -> Q transaction: 4 rows into the quantiser (M_LQ, blk 24); the level
//      rows also go to the coefficient output (needs 4 credits, the arbiter
//      checks that)
//   -> collect the 4 level rows -> inverse Hadamard f = H c H (8 cycles)
//   -> D transaction (only when the previous dcY has been used up): 4 rows
//      through the quantiser in pass-through mode and the luma DC dequant
//      (M_LD) -> dcY regs (raster by block position x + 4y), dcy_valid.
// dcY is released (dcy_valid low) when the inverse stage has used it for
// 16 blocks: the consumer side owns dcy_free_tog.
// Each transaction is granted whole by the arbiter and ends with p_done.
`timescale 1ps / 1ps
module s2_ldc (
    input              clk,
    input              rst,
    // collector
    input              cap,
    input  [3:0]       cap_blk,         // luma4x4BlkIdx
    input  [15:0]      cap_val,         // W[0][0], signed
    input  [2:0]       cap_m6,
    input  [3:0]       cap_q6,
    input              cap_inter,
    output             coll_full,
    output reg         coll_gen,
    // quantiser port
    output             req,
    output             req_q,           // the request is a Q transaction (4 coefficient words)
    input              gnt,
    output             p_we,
    output [71:0]      p_x,
    output [19:0]      p_tag,
    output             p_done,
    // quantiser outputs
    input              qe_v,
    input  [71:0]      qe_val,
    input  [19:0]      qe_tag,
    input              dq_v,
    input  [79:0]      dq_d,
    input  [19:0]      dq_tag,
    // dcY to the inverse stage
    output [319:0]     dcy,             // 16 x s20, element x + 4y at [20(x + 4y) +: 20]
    output             dcy_valid,
    output reg         dcy_gen,
    input              dcy_free_tog
);
`include "s2/s2_func.vh"

    // ---------------------------------------------------------------- collector
    reg signed [15:0] c [0:15];
    reg [3:0]  cnt;
    reg        set_tog, clr_tog, set_gen;
    reg [2:0]  set_m6;
    reg [3:0]  set_q6;
    reg        set_inter;
    assign coll_full = set_tog ^ clr_tog;
    wire [3:0] cap_pos = {cap_blk[3], cap_blk[1], cap_blk[2], cap_blk[0]};    // {y, x}
    integer i2, j2;  // loop variables
    always @(posedge clk)
        if (rst) begin
            cnt <= 4'd0; set_tog <= 1'b0; coll_gen <= 1'b0; set_gen <= 1'b0;
        end else if (cap) begin
            c[cap_pos] <= cap_val;
            cnt <= cnt + 1'b1;
            if (cnt == 4'd15) begin
                set_tog <= ~set_tog;
                set_gen <= coll_gen;
                coll_gen <= ~coll_gen;
                set_m6 <= cap_m6; set_q6 <= cap_q6; set_inter <= cap_inter;
            end
        end

    // ---------------------------------------------------------------- unit
    localparam S_IDLE = 4'd0, S_H1 = 4'd1, S_H2 = 4'd2, S_RQ = 4'd3, S_WL = 4'd4,
               S_I1 = 4'd5, S_I2 = 4'd6, S_RD = 4'd7, S_WD = 4'd8;
    reg [3:0]  st;
    reg [1:0]  row;
    reg signed [19:0] h [0:15];
    reg [2:0]  u_m6;
    reg [3:0]  u_q6;
    reg        u_inter, u_gen;
    reg signed [19:0] dy [0:15];
    reg        dcy_set_tog;
    assign dcy_valid = dcy_set_tog ^ dcy_free_tog;

    genvar g;
    generate
        for (g = 0; g < 16; g = g + 1) begin : g_dcy
            assign dcy[20*g +: 20] = dy[g];
        end
    endgenerate

    assign req   = (st == S_RQ) || (st == S_RD && !dcy_valid);
    assign req_q = st == S_RQ;
    assign p_we  = gnt && (st == S_RQ || st == S_RD);
    assign p_done = p_we && row == 2'd3;
    assign p_x = {h[3][17:0], h[2][17:0], h[1][17:0], h[0][17:0]};      // row 0 (rows rotate)
    assign p_tag = {st == S_RQ ? M_LQ : M_LD, 5'd24, row, u_m6, u_q6, u_inter, 1'b0, u_gen};

    // One 4-point butterfly on fixed operands: column 0 (column pass) or
    // row 0 (row pass) of h (element x + 4y at h[x + 4y]). Each pass is 4
    // cycles: the matrix shifts one column left (column pass) or one row up
    // (row pass) per cycle and the butterfly's output enters as the last
    // column / row, so after 4 cycles every vector is transformed and back
    // in place. The Q / D transactions send row 0 and rotate the rows; the
    // quantiser's level rows (in row order) shift in as row 3.
    reg  [1:0] hc;                  // step of the pass
    // the pass decodes of st as registers, set from the next state st_n
    // (below): they select the 320-bit matrix update (fanout and timing,
    // closure step 3: rnd was a high-fanout net in P&R run 4)
    // hcol: st is S_H1 / S_I1; hrow: S_H2 / S_I2; rnd: S_H2 (encoder
    // forward, (v + 1) >> 1 after the row pass).
    // One copy per consumer group (closure plan A4: single hcol / hrow / rnd
    // registers had 356 / 198 / 127 sinks and topped the router's overuse
    // list in CP14): hcol_g[y] / hrow_g[y] for matrix row y (h[4y .. 4y+3],
    // 80 flip-flops), hrow_b[k] for the butterfly's operand b(k+1), rnd_g[k]
    // for output ov[k]. All copies hold the same value in every cycle.
    wire [3:0] hcol_g, hrow_g, rnd_g;
    wire [2:0] hrow_b;
    reg  [3:0] st_n;
    wire signed [19:0] b0 = h[0];
    wire signed [19:0] b1 = hrow_b[0] ? h[1] : h[4];
    wire signed [19:0] b2 = hrow_b[1] ? h[2] : h[8];
    wire signed [19:0] b3 = hrow_b[2] ? h[3] : h[12];
    wire signed [19:0] s01 = b0 + b1, s23 = b2 + b3, d01 = b0 - b1, d23 = b2 - b3;
    wire signed [19:0] o0 = s01 + s23, o1 = s01 - s23, o2 = d01 - d23, o3 = d01 + d23;
    wire signed [19:0] ov [0:3];
    assign ov[0] = rnd_g[0] ? (o0 + 20'sd1) >>> 1 : o0;
    assign ov[1] = rnd_g[1] ? (o1 + 20'sd1) >>> 1 : o1;
    assign ov[2] = rnd_g[2] ? (o2 + 20'sd1) >>> 1 : o2;
    assign ov[3] = rnd_g[3] ? (o3 + 20'sd1) >>> 1 : o3;
    wire       qe_row = st == S_WL && qe_v && qe_tag[19:17] == M_LQ;
    always @* begin
        st_n = st;
        case (st)
            S_IDLE:
                if (coll_full) st_n = S_H1;
            S_H1, S_H2, S_I1, S_I2:
                if (hc == 2'd3)
                    st_n = st == S_H1 ? S_H2 : st == S_H2 ? S_RQ : st == S_I1 ? S_I2 : S_RD;
            S_RQ, S_RD:
                if (p_we && row == 2'd3) st_n = st == S_RQ ? S_WL : S_WD;
            S_WL:
                if (qe_row && qe_tag[11:10] == 2'd3) st_n = S_I1;
            S_WD:
                if (dq_v && dq_tag[19:17] == M_LD && dq_tag[11:10] == 2'd3) st_n = S_IDLE;
            default: st_n = S_IDLE;
        endcase
        if (rst) st_n = S_IDLE;
    end
    wire       hcol_n = st_n == S_H1 || st_n == S_I1;
    wire       hrow_n = st_n == S_H2 || st_n == S_I2;
    wire       rnd_n  = st_n == S_H2;
    s2_ldc_rep #(.N(4), .BASE(0)) u_hcol (.clk(clk), .d(hcol_n), .q(hcol_g));
    s2_ldc_rep #(.N(7), .BASE(4)) u_hrow (.clk(clk), .d(hrow_n), .q({hrow_b, hrow_g}));
    s2_ldc_rep #(.N(4), .BASE(11)) u_rnd  (.clk(clk), .d(rnd_n),  .q(rnd_g));
    always @(posedge clk) begin
        st <= st_n;
        if (rst) begin
            clr_tog <= 1'b0; dcy_set_tog <= 1'b0; dcy_gen <= 1'b0; row <= 2'd0; hc <= 2'd0;
        end else case (st)
            S_IDLE:
                if (coll_full) begin
                    clr_tog <= ~clr_tog;
                    u_m6 <= set_m6; u_q6 <= set_q6; u_inter <= set_inter; u_gen <= set_gen;
                end
            S_H1, S_H2, S_I1, S_I2:         // H m H, H rows 1 1 1 1 / 1 1 -1 -1 / 1 -1 -1 1 / 1 -1 1 -1
                hc <= hc + 2'd1;
            S_RQ, S_RD:
                if (p_we) row <= row + 1'b1;
            S_WD:
                if (dq_v && dq_tag[19:17] == M_LD) begin
                    for (j2 = 0; j2 < 4; j2 = j2 + 1)
                        dy[4*dq_tag[11:10] + j2] <= dq_d[20*j2 +: 20];
                    if (dq_tag[11:10] == 2'd3) begin
                        dcy_set_tog <= ~dcy_set_tog;
                        dcy_gen <= u_gen;
                    end
                end
            default: ;
        endcase
        // the matrix, per element with its row's copies of hcol / hrow.
        // The butterfly output is the late input, so it is selected first,
        // by registers only: element i takes ov in the column pass if it is
        // in column 3 and in the row pass if it is in row 3 (ov index i / 4
        // or i - 12; both are 3 for element 15). The set load (S_IDLE) can
        // come after it because hcol / hrow are never set in S_IDLE.
        for (i2 = 0; i2 < 16; i2 = i2 + 1)
            if ((i2 % 4 == 3 && hcol_g[i2 / 4]) || (i2 >= 12 && hrow_g[i2 / 4]))
                h[i2] <= ov[i2 >= 12 ? i2 - 12 : i2 / 4];
            else if (st == S_IDLE && coll_full)
                h[i2] <= c[i2];
            else if (hcol_g[i2 / 4])
                h[i2] <= h[(i2 + 1) % 16];
            else if (hrow_g[i2 / 4] || p_we || qe_row) begin
                if (i2 < 12)
                    h[i2] <= h[i2 + 4];
                else if (p_we)
                    h[i2] <= h[i2 - 12];
                else
                    h[i2] <= {{2{qe_val[18*(i2 - 12) + 17]}}, qe_val[18*(i2 - 12) +: 18]};
            end
    end
endmodule

// N registered copies of one bit, for fanout: each copy drives one group of
// loads. Xilinx FDRE primitives in synthesis, because yosys merges identical
// inferred flip-flops (keep does not stop opt_merge; as p_refwin_rep); plain
// registers in simulation. Bench self-test (sim/h264/s2_broken.py):
// -DS2_BROKEN_LDCREP=k holds copy number k (BASE + index: 0-3 hcol_g, 4-7
// hrow_g, 8-10 hrow_b, 11-14 rnd_g) at 0.
module s2_ldc_rep #(
    parameter N = 2,
    parameter BASE = 0              // number of copy 0, for the self-test only
) (
    input              clk,
    input              d,
    output [N-1:0]     q
);
`ifdef SYNTHESIS
    genvar i;
    generate
        for (i = 0; i < N; i = i + 1) begin : f
            FDRE #(.INIT(1'b0)) r (.C(clk), .CE(1'b1), .R(1'b0), .D(d), .Q(q[i]));
        end
    endgenerate
`else
    reg  [N-1:0] r;
    integer k;
    always @(posedge clk) begin
        r <= {N{d}};
`ifdef S2_BROKEN_LDCREP
        for (k = 0; k < N; k = k + 1)
            if (BASE + k == `S2_BROKEN_LDCREP) r[k] <= 1'b0;
`endif
    end
    assign q = r;
`endif
endmodule
