// me_tb: harness of the ME unit (Phase 6b Track P, P3): p_me with its own
// s1_sad64 (in S1 the SAD unit is shared with s1_intra, Phase 2). The
// bench (test_p_me.py) plays the window cache's luma port (fixed latency,
// as p_refwin) and drives the p_mvpred outputs from the model.
`timescale 1ps / 1ps
module me_tb #(
    parameter BUG = 0,
    parameter ODD = 1,              // the core's default (ODD_MV = 1, ME_RING = 2, ME_COARSE = 1)
    parameter RING = 2,
    parameter COARSE = 1
) (
    input              clk,
    input              rst,
    input      [6:0]   mb_width,
    input      [6:0]   mb_height,
    input      [5:0]   qp,
    input              cur_we,
    input      [3:0]   cur_row,
    input      [127:0] cur_data,
    input              go,
    output             busy,
    input      [6:0]   mb_x,
    input      [6:0]   mb_y,
    input      [11:0]  mvp_x,
    input      [11:0]  mvp_y,
    input      [11:0]  skip_x,
    input      [11:0]  skip_y,
    input      [2:0]   nb_inter,
    input      [35:0]  nb_mvx,
    input      [35:0]  nb_mvy,
    input              col_inter,
    input      [11:0]  col_mvx,
    input      [11:0]  col_mvy,
    input              gmv_valid,
    input      [7:0]   gmv_x,
    input      [7:0]   gmv_y,
    input      [7:0]   prb_x,
    input      [7:0]   prb_y,
    input              prb_alt,
    output             ly_req,
    output     [10:0]  ly_x,
    output     [10:0]  ly_y,
    output     [7:0]   ly_tag,
    input              ly_valid,
    input      [511:0] ly_data,
    input      [7:0]   ly_tag_out,
    input      [1:0]   ly_rot,         // ODD: y mod 4 of the read (rows of ly_data in row-bank order, as p_refwin ODDX)
    output             done,
    output     [11:0]  best_mvx,
    output     [11:0]  best_mvy,
    output     [21:0]  best_cost,
    output     [15:0]  skip_sad,
    output             skip_ok,
    output     [4:0]   n_evals,
    output             ev_valid,
    output     [7:0]   ev_mvx,
    output     [7:0]   ev_mvy,
    output     [15:0]  ev_sad,
    output     [21:0]  ev_cost
);
    wire         sv, sov;
    wire [511:0] sa, sb;
    wire [7:0]   st, sot;
    wire [47:0]  sgrp;
    wire [13:0]  stot;

    p_me #(.ODD(ODD), .RING(RING), .COARSE(COARSE), .BUG(BUG)) u_me (
        .clk(clk), .rst(rst), .mb_width(mb_width), .mb_height(mb_height), .qp(qp),
        .cur_we(cur_we), .cur_row(cur_row), .cur_row_rep({4{cur_row[3:2]}}),
        .cur_row_lo_rep({4{cur_row[1:0]}}), .cur_data(cur_data),
        .go(go), .busy(busy), .mb_x(mb_x), .mb_y(mb_y), .mvp_x(mvp_x), .mvp_y(mvp_y),
        .skip_x(skip_x), .skip_y(skip_y), .nb_inter(nb_inter), .nb_mvx(nb_mvx), .nb_mvy(nb_mvy),
        .col_inter(col_inter), .col_mvx(col_mvx), .col_mvy(col_mvy),
        .gmv_valid(gmv_valid), .gmv_x(gmv_x), .gmv_y(gmv_y), .prb_x(prb_x), .prb_y(prb_y), .prb_alt(prb_alt),
        .ly_req(ly_req), .ly_x(ly_x), .ly_y(ly_y), .ly_tag(ly_tag),
        .ly_valid(ly_valid), .ly_data(ly_data), .ly_tag_out(ly_tag_out), .ly_tag_rep({4{ly_tag_out[1:0]}}),
        .ly_rot_rep({2'd3 - ly_rot, 2'd2 - ly_rot, 2'd1 - ly_rot, 2'd0 - ly_rot}),
        .sad_valid(sv), .sad_a(sa), .sad_b(sb), .sad_tag(st),
        .sad_out_valid(sov), .sad_total(stot), .sad_out_tag(sot),
        .done(done), .best_mvx(best_mvx), .best_mvy(best_mvy), .best_cost(best_cost),
        .skip_sad(skip_sad), .skip_ok(skip_ok), .n_evals(n_evals), .lambda(),
        .ev_valid(ev_valid), .ev_mvx(ev_mvx), .ev_mvy(ev_mvy), .ev_sad(ev_sad), .ev_cost(ev_cost));

    s1_sad64 u_sad (
        .clk(clk), .rst(rst), .in_valid(sv), .in_a(sa), .in_b(sb), .in_tag(st),
        .out_valid(sov), .out_grp(sgrp), .out_total(stot), .out_tag(sot));
endmodule
