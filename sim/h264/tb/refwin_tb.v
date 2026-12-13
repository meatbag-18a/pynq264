// refwin_tb: harness of the reference store blocks (Phase 6b Track P, P1):
// p_refwin (window cache, refill, aligner) on the §4.2 read channel and
// p_recwr (S2 recon -> MB-tiled tiles) on the write channel, with
// valid/ready checkers on every channel. The bench (test_p_refwin.py)
// plays the memory (refmem.py: random latency, gaps, poison), S1 (window
// reads, s1_done) and S2's recon port.
`timescale 1ps / 1ps
module refwin_tb #(
    parameter BUG = 0,
    parameter EVEN = 1,
    parameter ODDX = 1,             // the core's default (ODD_MV = 1)
    parameter ROWBANK = 1,
    parameter RECWR_BUG = 0
) (
    input              clk,
    input              rst,
    input              start,
    input              wstart,
    input      [6:0]   mb_width,
    input      [6:0]   mb_height,
    input      [31:0]  ref_base,
    input      [31:0]  rec_base,
    output             busy,
    output             win_ok,
    input              s1_done,
    output             rd_req_valid,
    input              rd_req_ready,
    output     [31:0]  rd_req_addr,
    output     [5:0]   rd_req_len,
    input              rd_valid,
    output             rd_ready,
    input      [63:0]  rd_data,
    input              rd_last,
    input              ly_req,
    input      [10:0]  ly_x,
    input      [10:0]  ly_y,
    input      [7:0]   ly_tag,
    output             ly_valid,
    output     [511:0] ly_data,
    output     [7:0]   ly_tag_out,
    output     [1:0]   ly_rot,
    output     [7:0]   ly_rot_rep,
    input              c_req,
    input              c_comp,
    input      [9:0]   c_x,
    input      [9:0]   c_y,
    input      [7:0]   c_tag,
    output             c_valid,
    output     [71:0]  c_data,
    output     [7:0]   c_tag_out,
    input              rec_valid,
    output             rec_ready,
    input      [127:0] rec_data,
    input      [4:0]   rec_blk,
    input      [6:0]   rec_mbx,
    input      [6:0]   rec_mby,
    output     [13:0]  written,
    output             wr_req_valid,
    input              wr_req_ready,
    output     [31:0]  wr_req_addr,
    output     [5:0]   wr_req_len,
    output             wr_valid,
    input              wr_ready,
    output     [63:0]  wr_data,
    output             wr_last,
    output     [31:0]  n_err
);
    wire [63+8*ODDX:0] c_d;
    assign c_data = c_d;
    p_refwin #(.BUG(BUG), .EVEN(EVEN), .ODDX(ODDX), .ROWBANK(ROWBANK)) u_win (
        .clk(clk), .rst(rst), .start(start), .abort(1'b0), .mb_width(mb_width), .mb_height(mb_height), .ref_base(ref_base),
        .busy(busy), .win_ok(win_ok), .s1_done(s1_done),
        .rd_req_valid(rd_req_valid), .rd_req_ready(rd_req_ready), .rd_req_addr(rd_req_addr),
        .rd_req_len(rd_req_len), .rd_valid(rd_valid), .rd_ready(rd_ready), .rd_data(rd_data), .rd_last(rd_last),
        .ly_req(ly_req), .ly_x(ly_x), .ly_y(ly_y), .ly_tag(ly_tag), .ly_valid(ly_valid), .ly_data(ly_data),
        .ly_tag_out(ly_tag_out), .ly_rot(ly_rot), .ly_rot_rep(ly_rot_rep), .c_req(c_req), .c_comp(c_comp), .c_x(c_x), .c_y(c_y), .c_tag(c_tag),
        .c_valid(c_valid), .c_data(c_d), .c_tag_out(c_tag_out));

    p_recwr #(.BUG(RECWR_BUG)) u_wr (
        .clk(clk), .rst(rst), .start(wstart), .abort(1'b0), .busy(), .mb_width(mb_width), .rec_base(rec_base), .written(written),
        .rec_valid(rec_valid), .rec_ready(rec_ready), .rec_data(rec_data), .rec_blk(rec_blk),
        .rec_mbx(rec_mbx), .rec_mby(rec_mby),
        .wr_req_valid(wr_req_valid), .wr_req_ready(wr_req_ready), .wr_req_addr(wr_req_addr),
        .wr_req_len(wr_req_len), .wr_valid(wr_valid), .wr_ready(wr_ready), .wr_data(wr_data), .wr_last(wr_last));

    wire [31:0] e0, e1, e2, e3;
    vr_check #(.W(38), .NAME("rd_req")) c_rq (
        .clk(clk), .rst(rst), .valid(rd_req_valid), .ready(rd_req_ready), .data({rd_req_addr, rd_req_len}),
        .error(), .n_err(e0), .n_xfer());
    vr_check #(.W(38), .NAME("wr_req")) c_wq (
        .clk(clk), .rst(rst), .valid(wr_req_valid), .ready(wr_req_ready), .data({wr_req_addr, wr_req_len}),
        .error(), .n_err(e1), .n_xfer());
    vr_check #(.W(65), .NAME("wr")) c_w (
        .clk(clk), .rst(rst), .valid(wr_valid), .ready(wr_ready), .data({wr_data, wr_last}),
        .error(), .n_err(e2), .n_xfer());
    vr_check #(.W(147), .NAME("rec")) c_r (
        .clk(clk), .rst(rst), .valid(rec_valid), .ready(rec_ready),
        .data({rec_data, rec_blk, rec_mbx, rec_mby}), .error(), .n_err(e3), .n_xfer());
    assign n_err = e0 + e1 + e2 + e3 + u_win.n_err + u_wr.n_err;
endmodule
