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
//   take set -> forward 4x4 Hadamard, (v + 1) >> 1 (4 cycles, two butterflies)
//   -> Q transaction: 4 rows into the quantiser (M_LQ, blk 24); the level
//      rows also go to the coefficient output (needs 4 credits, the arbiter
//      checks that)
//   -> collect the 4 level rows -> inverse Hadamard f = H c H (4 cycles)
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
    assign p_x = {h[4*row+3][17:0], h[4*row+2][17:0], h[4*row+1][17:0], h[4*row][17:0]};
    assign p_tag = {st == S_RQ ? M_LQ : M_LD, 5'd24, row, u_m6, u_q6, u_inter, 1'b0, u_gen};

    // two 4-point butterflies, used twice per pass (columns, then rows)
    reg  [1:0] hc;                  // 0 or 2: first of the two columns/rows
    wire       hrow = st == S_H2 || st == S_I2;
    wire       rnd = st == S_H2;    // encoder forward: (v + 1) >> 1 after the row pass
    reg  [31:0] ix;                 // butterfly b, input k: index of h at ix[4(4b + k) +: 4]
    reg  [159:0] ov;                // outputs, same order, 20 bit each
    reg  signed [19:0] s01, s23, d01, d23, o;
    integer bf, k2;
    always @* begin
        for (bf = 0; bf < 2; bf = bf + 1) begin
            for (k2 = 0; k2 < 4; k2 = k2 + 1)
                ix[4*(4*bf + k2) +: 4] = hrow ? 4*(hc + bf) + k2 : 4*k2 + hc + bf;
            s01 = h[ix[4*(4*bf) +: 4]] + h[ix[4*(4*bf + 1) +: 4]];
            s23 = h[ix[4*(4*bf + 2) +: 4]] + h[ix[4*(4*bf + 3) +: 4]];
            d01 = h[ix[4*(4*bf) +: 4]] - h[ix[4*(4*bf + 1) +: 4]];
            d23 = h[ix[4*(4*bf + 2) +: 4]] - h[ix[4*(4*bf + 3) +: 4]];
            for (k2 = 0; k2 < 4; k2 = k2 + 1) begin
                o = k2 == 0 ? s01 + s23 : k2 == 1 ? s01 - s23 : k2 == 2 ? d01 - d23 : d01 + d23;
                ov[20*(4*bf + k2) +: 20] = rnd ? (o + 20'sd1) >>> 1 : o;
            end
        end
    end
    always @(posedge clk) begin
        if (rst) begin
            st <= S_IDLE; clr_tog <= 1'b0; dcy_set_tog <= 1'b0; dcy_gen <= 1'b0; row <= 2'd0; hc <= 2'd0;
        end else case (st)
            S_IDLE:
                if (coll_full) begin
                    for (i2 = 0; i2 < 16; i2 = i2 + 1) h[i2] <= c[i2];
                    clr_tog <= ~clr_tog;
                    u_m6 <= set_m6; u_q6 <= set_q6; u_inter <= set_inter; u_gen <= set_gen;
                    st <= S_H1;
                end
            S_H1, S_H2, S_I1, S_I2: begin   // H m H, H rows 1 1 1 1 / 1 1 -1 -1 / 1 -1 -1 1 / 1 -1 1 -1
                for (j2 = 0; j2 < 8; j2 = j2 + 1)
                    h[ix[4*j2 +: 4]] <= $signed(ov[20*j2 +: 20]);
                hc <= hc + 2'd2;
                if (hc == 2'd2)
                    st <= st == S_H1 ? S_H2 : st == S_H2 ? S_RQ : st == S_I1 ? S_I2 : S_RD;
            end
            S_RQ, S_RD:
                if (p_we) begin
                    row <= row + 1'b1;
                    if (row == 2'd3) st <= st == S_RQ ? S_WL : S_WD;
                end
            S_WL:
                if (qe_v && qe_tag[19:17] == M_LQ) begin
                    for (j2 = 0; j2 < 4; j2 = j2 + 1)
                        h[4*qe_tag[11:10] + j2] <= {{2{qe_val[18*j2 + 17]}}, qe_val[18*j2 +: 18]};
                    if (qe_tag[11:10] == 2'd3) st <= S_I1;
                end
            S_WD:
                if (dq_v && dq_tag[19:17] == M_LD) begin
                    for (j2 = 0; j2 < 4; j2 = j2 + 1)
                        dy[4*dq_tag[11:10] + j2] <= dq_d[20*j2 +: 20];
                    if (dq_tag[11:10] == 2'd3) begin
                        dcy_set_tog <= ~dcy_set_tog;
                        dcy_gen <= u_gen;
                        st <= S_IDLE;
                    end
                end
            default: st <= S_IDLE;
        endcase
    end
endmodule
