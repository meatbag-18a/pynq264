// p_s1_tb: harness of the S1 P path (Phase 6b Track P, P2-P4): p_s1
// (p_mvpred, p_me, p_pdec, p_mc) with the real window cache p_refwin and
// its own s1_sad64. The bench (test_p_s1.py) plays the memory (refmem.py),
// S1's source load and s1_intra's costs (from the model), and S2 (record
// sink, prediction-buffer reads, pb_free).
`timescale 1ps / 1ps
module p_s1_tb #(
    parameter MVP_BUG = 0,
    parameter ME_BUG = 0,
    parameter DEC_BUG = 0,
    parameter MC_BUG = 0,
    parameter WIN_BUG = 0,
    parameter ODD = 1,              // the core's default (ODD_MV = 1, ME_RING = 2, ME_COARSE = 1)
    parameter RING = 2,
    parameter COARSE = 1,
    parameter CO_BUG = 0
) (
    input              clk,
    input              rst,
    input              frm_start,
    input              frm_p,
    input              win_start,
    input      [6:0]   mb_width,
    input      [6:0]   mb_height,
    input      [5:0]   qp,
    input      [31:0]  ref_base,
    input              cur_we,
    input      [3:0]   cur_row,
    input      [127:0] cur_data,
    input              mb_go,
    input      [6:0]   mb_x,
    input      [6:0]   mb_y,
    output             busy,
    input              ic_valid,
    input      [21:0]  ic_cost4,
    input      [21:0]  ic_cost16,
    input      [1:0]   ic_i16mode,
    output             d_valid,
    input              d_ready,
    output             d_inter,
    output             d_forced,
    output             d_skip,
    output     [11:0]  d_mvx,
    output     [11:0]  d_mvy,
    output     [11:0]  d_mvdx,
    output     [11:0]  d_mvdy,
    output             d_slot,
    input              pb_rd,
    input              pb_slot,
    input      [4:0]   pb_row,
    output     [127:0] pb_data,
    input              pb_free,
    output             win_busy,
    output             rd_req_valid,
    input              rd_req_ready,
    output     [31:0]  rd_req_addr,
    output     [5:0]   rd_req_len,
    input              rd_valid,
    output             rd_ready,
    input      [63:0]  rd_data,
    input              rd_last,
    output     [31:0]  n_err
);
    wire         win_ok, s1_done;
    wire         ly_req, ly_valid, c_req, c_comp, c_valid;
    wire [10:0]  ly_x, ly_y;
    wire [9:0]   c_x, c_y;
    wire [7:0]   ly_tag, ly_tag_out, ly_tag_rep, ly_rot_rep, c_tag, c_tag_out;
    wire [1:0]   ly_rot;
    wire [511:0] ly_data;
    wire [63+8*ODD:0] c_data;
    wire         sv, sov;
    wire [511:0] sa, sb;
    wire [7:0]   st, sot;
    wire [47:0]  sgrp;
    wire [13:0]  stot;

    p_s1 #(.NCOL(256), .ODD(ODD), .RING(RING), .COARSE(COARSE), .CO_BUG(CO_BUG), .MVP_BUG(MVP_BUG), .ME_BUG(ME_BUG), .DEC_BUG(DEC_BUG), .MC_BUG(MC_BUG)) u_s1 (
        .clk(clk), .rst(rst), .frm_start(frm_start), .frm_p(frm_p), .mb_width(mb_width), .mb_height(mb_height),
        .qp(qp), .cur_we(cur_we), .cur_row(cur_row), .cur_row_rep({4{cur_row[3:2]}}),
        .cur_row_lo_rep({4{cur_row[1:0]}}), .cur_data(cur_data),
        .mb_go(mb_go), .mb_x(mb_x), .mb_y(mb_y), .busy(busy),
        .ic_valid(ic_valid), .ic_cost4(ic_cost4), .ic_cost16(ic_cost16), .ic_i16mode(ic_i16mode),
        .d_valid(d_valid), .d_ready(d_ready), .d_inter(d_inter), .d_forced(d_forced), .d_skip(d_skip),
        .d_mvx(d_mvx), .d_mvy(d_mvy), .d_mvdx(d_mvdx), .d_mvdy(d_mvdy), .d_slot(d_slot),
        .win_ok(win_ok), .s1_done(s1_done),
        .ly_req(ly_req), .ly_x(ly_x), .ly_y(ly_y), .ly_tag(ly_tag),
        .ly_valid(ly_valid), .ly_data(ly_data), .ly_tag_out(ly_tag_out), .ly_tag_rep(ly_tag_rep),
        .ly_rot(ly_rot), .ly_rot_rep(ly_rot_rep),
        .c_req(c_req), .c_comp(c_comp), .c_x(c_x), .c_y(c_y), .c_tag(c_tag),
        .c_valid(c_valid), .c_data(c_data), .c_tag_out(c_tag_out),
        .sad_valid(sv), .sad_a(sa), .sad_b(sb), .sad_tag(st),
        .sad_out_valid(sov), .sad_total(stot), .sad_out_tag(sot),
        .pb_rd(pb_rd), .pb_slot(pb_slot), .pb_row(pb_row), .pb_data(pb_data), .pb_free(pb_free));

    p_refwin #(.ODDX(ODD), .BUG(WIN_BUG)) u_win (
        .clk(clk), .rst(rst), .start(win_start), .abort(1'b0), .mb_width(mb_width), .mb_height(mb_height),
        .ref_base(ref_base), .busy(win_busy), .win_ok(win_ok), .s1_done(s1_done),
        .rd_req_valid(rd_req_valid), .rd_req_ready(rd_req_ready), .rd_req_addr(rd_req_addr),
        .rd_req_len(rd_req_len), .rd_valid(rd_valid), .rd_ready(rd_ready), .rd_data(rd_data), .rd_last(rd_last),
        .ly_req(ly_req), .ly_x(ly_x), .ly_y(ly_y), .ly_tag(ly_tag), .ly_valid(ly_valid), .ly_data(ly_data),
        .ly_tag_out(ly_tag_out), .ly_tag_rep(ly_tag_rep), .ly_rot(ly_rot), .ly_rot_rep(ly_rot_rep),
        .c_req(c_req), .c_comp(c_comp), .c_x(c_x), .c_y(c_y), .c_tag(c_tag),
        .c_valid(c_valid), .c_data(c_data), .c_tag_out(c_tag_out));

    s1_sad64 u_sad (
        .clk(clk), .rst(rst), .in_valid(sv), .in_a(sa), .in_b(sb), .in_tag(st),
        .out_valid(sov), .out_grp(sgrp), .out_total(stot), .out_tag(sot));

    wire [31:0] e0, e1;
    vr_check #(.W(38), .NAME("rd_req")) c_rq (
        .clk(clk), .rst(rst), .valid(rd_req_valid), .ready(rd_req_ready), .data({rd_req_addr, rd_req_len}),
        .error(), .n_err(e0), .n_xfer());
    vr_check #(.W(52), .NAME("rec")) c_d (
        .clk(clk), .rst(rst), .valid(d_valid), .ready(d_ready),
        .data({d_inter, d_forced, d_skip, d_mvx, d_mvy, d_mvdx, d_mvdy, d_slot}), .error(), .n_err(e1), .n_xfer());
    assign n_err = e0 + e1 + u_win.n_err + u_s1.n_err + u_s1.u_mvp.n_err;
endmodule
