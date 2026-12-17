// Bench harness: the S3 bitstream stage (Phase 6b R1): slice-header writer,
// MB-layer writer/sequencer, coefficient feeder, CAVLC, arbiter, packer,
// plus a coefficient-buffer BRAM model (write port driven by the bench,
// read port with output register: 2-cycle latency).
`timescale 1ps / 1ps
module s3_tb #(
    // bench self-test only (broken variants, sim/h264/run_variant.py)
    parameter CAVLC_BUG = 0,
    parameter FEED_BUG = 0,
    parameter MBW_BUG = 0
) (
    input          clk,
    input          rst,
    // frame
    input          start,
    output         mbw_busy,
    output         sh_busy,
    input  [6:0]   mb_width,
    input  [6:0]   mb_height,
    input          slice_p,
    input          idr,
    input  [3:0]   frame_num,
    input  [15:0]  idr_pic_id,
    input  [5:0]   qp,
    // MB records
    input          rec_valid,
    output         rec_ready,
    input  [1:0]   rec_kind,
    input          rec_skip,
    input  [63:0]  rec_i4modes,
    input  [1:0]   rec_i16mode,
    input  [1:0]   rec_cmode,
    input  [11:0]  rec_mvdx,
    input  [11:0]  rec_mvdy,
    input  [6:0]   rec_qpd,
    input  [5:0]   rec_cbp,
    input  [119:0] rec_tc,
    input  [1:0]   rec_slot,
    // coefficient buffer write (S2 stand-in)
    input          cb_we,
    input  [8:0]   cb_waddr,
    input  [63:0]  cb_wdata,
    output         slot_free,
    // NAL out
    output         nal_valid,
    input          nal_ready,
    output [31:0]  nal_data,
    output [3:0]   nal_keep,
    output         nal_last
);
    wire        sh_v, sh_r, sh_l, h_v, h_r, h_l, c_v, c_r, c_l;
    wire [1:0]  sh_c, h_c;
    wire [31:0] sh_b, h_b, c_b;
    wire [5:0]  sh_n, h_n, c_n;
    wire [2:0]  allow;
    wire        m_valid, m_ready, m_last;
    wire [1:0]  m_cmd;
    wire [31:0] m_bits;
    wire [5:0]  m_len;
    wire        d_v, d_r, d_ml;
    wire [1:0]  d_slot, d_kind;
    wire [4:0]  d_id, d_nc;
    wire        cb_rd;
    wire [8:0]  cb_raddr;
    reg  [63:0] cb_q0, cb_q1;
    wire        f_v, f_r;
    wire [63:0] f_d;
    wire [1:0]  f_k;
    wire [4:0]  f_nc;

    h264_slicehdr u_sh (
        .clk(clk), .rst(rst), .start(start), .busy(sh_busy), .idr(idr), .slice_p(slice_p),
        .frame_num(frame_num), .idr_pic_id(idr_pic_id), .qp(qp), .deblock_off(1'b1),
        .s_valid(sh_v), .s_ready(sh_r), .s_cmd(sh_c), .s_bits(sh_b), .s_len(sh_n), .s_last(sh_l));
    h264_mbwriter #(.BUG(MBW_BUG)) u_mbw (
        .clk(clk), .rst(rst), .start(start), .busy(mbw_busy), .mb_width(mb_width),
        .mb_height(mb_height), .slice_p(slice_p),
        .rec_valid(rec_valid), .rec_ready(rec_ready), .rec_kind(rec_kind), .rec_skip(rec_skip),
        .rec_i4modes(rec_i4modes), .rec_i16mode(rec_i16mode), .rec_cmode(rec_cmode),
        .rec_mvdx(rec_mvdx), .rec_mvdy(rec_mvdy), .rec_qpd(rec_qpd), .rec_cbp(rec_cbp),
        .rec_tc(rec_tc), .rec_slot(rec_slot),
        .h_valid(h_v), .h_ready(h_r), .h_cmd(h_c), .h_bits(h_b), .h_len(h_n), .h_last(h_l),
        .d_valid(d_v), .d_ready(d_r), .d_slot(d_slot), .d_id(d_id), .d_kind(d_kind), .d_nc(d_nc),
        .d_mblast(d_ml), .allow(allow), .txn_done(m_valid && m_ready && m_last));
    h264_coef_feed #(.RD_LAT(2), .BUG(FEED_BUG)) u_feed (
        .clk(clk), .rst(rst), .d_valid(d_v), .d_ready(d_r), .d_slot(d_slot), .d_id(d_id),
        .d_kind(d_kind), .d_nc(d_nc), .d_mblast(d_ml), .cb_rd(cb_rd), .cb_addr(cb_raddr),
        .cb_data(cb_q1), .c_valid(f_v), .c_ready(f_r), .c_data(f_d), .c_kind(f_k), .c_nc(f_nc),
        .slot_free(slot_free));
    // coefficient buffer: 4 slots x 128 words
    reg [63:0] cbm [0:511];
    always @(posedge clk) begin
        if (cb_we) cbm[cb_waddr] <= cb_wdata;
        if (cb_rd) cb_q0 <= cbm[cb_raddr];
        cb_q1 <= cb_q0;
    end
    h264_cavlc #(.BUG(CAVLC_BUG)) u_cavlc (
        .clk(clk), .rst(rst), .in_valid(f_v), .in_ready(f_r), .in_data(f_d), .in_kind(f_k),
        .in_nc(f_nc), .out_valid(c_v), .out_ready(c_r), .out_bits(c_b), .out_len(c_n),
        .out_last(c_l));
    h264_pack_arb #(.N(3)) u_arb (
        .clk(clk), .rst(rst), .allow(allow),
        .s_valid({c_v, h_v, sh_v}), .s_ready({c_r, h_r, sh_r}),
        .s_cmd({2'd0, h_c, sh_c}), .s_bits({c_b, h_b, sh_b}), .s_len({c_n, h_n, sh_n}),
        .s_last({c_l, h_l, sh_l}),
        .m_valid(m_valid), .m_ready(m_ready), .m_cmd(m_cmd), .m_bits(m_bits), .m_len(m_len),
        .m_last(m_last));
    h264_packer u_pk (
        .clk(clk), .rst(rst), .in_valid(m_valid), .in_ready(m_ready), .in_cmd(m_cmd),
        .in_bits(m_bits), .in_len(m_len), .nal_valid(nal_valid), .nal_ready(nal_ready),
        .nal_data(nal_data), .nal_keep(nal_keep), .nal_last(nal_last));
endmodule
