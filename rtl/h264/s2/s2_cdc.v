// s2_cdc: chroma DC path of S2 for one component (Phase 6b R2).
//
// As s2_ldc, for the 2x2 chroma DC of one component (instantiated for Cb,
// DCBLK 25, and Cr, DCBLK 26): the collector takes W[0][0] of the
// component's 4 blocks (by chroma4x4BlkIdx, raster 2x2); the unit does the
// forward 2x2 transform, a 1-row Q transaction (M_CQ, 1 coefficient word),
// the inverse 2x2 on the levels and a 1-row D transaction (M_CD, 8.5.11)
// into the dcC regs (element = chroma4x4BlkIdx), released by the consumer
// after 4 blocks (dcc_free_tog).
`timescale 1ps / 1ps
module s2_cdc #(
    parameter [4:0] DCBLK = 5'd25
) (
    input              clk,
    input              rst,
    input              cap,
    input  [1:0]       cap_blk,         // chroma4x4BlkIdx
    input  [15:0]      cap_val,
    input  [2:0]       cap_m6,          // of QPc
    input  [3:0]       cap_q6,
    input              cap_inter,
    output             coll_full,
    output reg         coll_gen,
    output             req,
    output             req_q,
    input              gnt,
    output             p_we,
    output [71:0]      p_x,
    output [19:0]      p_tag,
    output             p_done,
    input              qe_v,
    input  [71:0]      qe_val,
    input  [19:0]      qe_tag,
    input              dq_v,
    input  [79:0]      dq_d,
    input  [19:0]      dq_tag,
    output [79:0]      dcc,             // 4 x s20
    output             dcc_valid,
    output reg         dcc_gen,
    input              dcc_free_tog
);
`include "s2/s2_func.vh"

    reg signed [15:0] c [0:3];
    reg [1:0]  cnt;
    reg        set_tog, clr_tog, set_gen;
    reg [2:0]  set_m6;
    reg [3:0]  set_q6;
    reg        set_inter;
    assign coll_full = set_tog ^ clr_tog;
    always @(posedge clk)
        if (rst) begin
            cnt <= 2'd0; set_tog <= 1'b0; coll_gen <= 1'b0; set_gen <= 1'b0;
        end else if (cap) begin
            c[cap_blk] <= cap_val;
            cnt <= cnt + 1'b1;
            if (cnt == 2'd3) begin
                set_tog <= ~set_tog;
                set_gen <= coll_gen;
                coll_gen <= ~coll_gen;
                set_m6 <= cap_m6; set_q6 <= cap_q6; set_inter <= cap_inter;
            end
        end

    localparam S_IDLE = 3'd0, S_H = 3'd1, S_RQ = 3'd2, S_WL = 3'd3, S_I = 3'd4,
               S_RD = 3'd5, S_WD = 3'd6;
    reg [2:0]  st;
    reg signed [17:0] h0, h1, h2, h3;
    reg [2:0]  u_m6;
    reg [3:0]  u_q6;
    reg        u_inter, u_gen;
    reg [79:0] dc_r;
    reg        dcc_set_tog;
    assign dcc = dc_r;
    assign dcc_valid = dcc_set_tog ^ dcc_free_tog;

    assign req   = (st == S_RQ) || (st == S_RD && !dcc_valid);
    assign req_q = st == S_RQ;
    assign p_we  = gnt && (st == S_RQ || st == S_RD);
    assign p_done = p_we;
    assign p_x   = {h3, h2, h1, h0};
    assign p_tag = {st == S_RQ ? M_CQ : M_CD, DCBLK, 2'd0, u_m6, u_q6, u_inter, 1'b0, u_gen};

    always @(posedge clk) begin
        if (rst) begin
            st <= S_IDLE; clr_tog <= 1'b0; dcc_set_tog <= 1'b0; dcc_gen <= 1'b0;
        end else case (st)
            S_IDLE:
                if (coll_full) begin
                    h0 <= c[0]; h1 <= c[1]; h2 <= c[2]; h3 <= c[3];
                    clr_tog <= ~clr_tog;
                    u_m6 <= set_m6; u_q6 <= set_q6; u_inter <= set_inter; u_gen <= set_gen;
                    st <= S_H;
                end
            S_H, S_I: begin                 // [1 1;1 -1] c [1 1;1 -1], raster
                h0 <= h0 + h1 + h2 + h3;
                h1 <= h0 - h1 + h2 - h3;
                h2 <= h0 + h1 - h2 - h3;
                h3 <= h0 - h1 - h2 + h3;
                st <= st == S_H ? S_RQ : S_RD;
            end
            S_RQ, S_RD:
                if (p_we) st <= st == S_RQ ? S_WL : S_WD;
            S_WL:
                if (qe_v && qe_tag[19:17] == M_CQ && qe_tag[16:12] == DCBLK) begin
                    h0 <= qe_val[17:0]; h1 <= qe_val[35:18]; h2 <= qe_val[53:36]; h3 <= qe_val[71:54];
                    st <= S_I;
                end
            S_WD:
                if (dq_v && dq_tag[19:17] == M_CD && dq_tag[16:12] == DCBLK) begin
                    dc_r <= dq_d;
                    dcc_set_tog <= ~dcc_set_tog;
                    dcc_gen <= u_gen;
                    st <= S_IDLE;
                end
            default: st <= S_IDLE;
        endcase
    end
endmodule
