// intra_tb: integration harness S1 intra analysis/decision (s1_intra) ->
// S2 intra predictor / wavefront scheduler (s2_ipred) -> S2 transform loop
// (s2_xform), with a memory model of the pixel context store (written by
// S2, read by S1 and S2: two read ports, 2-cycle registered reads; in
// hardware two BRAM copies or one true-dual-port BRAM). The bench supplies
// the frame command and each MB's source twice (S1: 24 x 128 bit, S2:
// 96 x 32 bit), as the MB input buffer would. Bench: sim/h264/test_intra.py.
`timescale 1ps / 1ps
module intra_tb (
    input             clk,
    input             rst,
    input             frm_valid,
    output            frm_ready,
    input  [6:0]      frm_mbw,
    input  [6:0]      frm_mbh,
    input  [5:0]      frm_qp,
    input             sp1_valid,
    output            sp1_ready,
    input  [127:0]    sp1_data,
    input             sp_valid,
    output            sp_ready,
    input  [31:0]     sp_data,
    output            co_valid,
    input             co_ready,
    output [63:0]     co_data,
    output [4:0]      co_blk,
    output [1:0]      co_row,
    output            co_last,
    output [4:0]      co_tc,
    output            rec_valid,
    input             rec_ready,
    output [127:0]    rec_data,
    output [4:0]      rec_blk,
    output [6:0]      rec_mbx,
    output [6:0]      rec_mby,
    // monitors
    output            mon_mb,       // MB record transfer S1 -> S2
    output [6:0]      mon_mbx,
    output [6:0]      mon_mby,
    output            mon_i16,
    output [31:0]     mon_modes,
    output [1:0]      mon_i16m,
    output [1:0]      mon_cm,
    output [21:0]     mon_cost4,
    output [21:0]     mon_cost16,
    output [21:0]     mon_costc,
    output            mon_xfer,
    output [31:0]     mon_src,
    output [31:0]     mon_pred,
    output [4:0]      mon_blk,
    output [31:0]     sim_n_err
);
    wire        m_valid, m_ready, m_i16, mb_done;
    wire [6:0]  m_x, m_y;
    wire [31:0] m_modes;
    wire [1:0]  m_i16m, m_cm;
    wire [5:0]  m_qp;
    wire        cxr_en, cxr1_en, cxw_en;
    wire [8:0]  cxr_addr, cxr1_addr, cxw_addr;
    wire [7:0]  cxw_be;
    wire [63:0] cxw_data;
    reg  [63:0] cxr_data, cxr1_data;
    wire        x_valid, x_ready, x_i16, x_inter;
    wire [31:0] x_src, x_pred;
    wire [4:0]  x_blk;
    wire [5:0]  x_qp;
    wire        ro_valid, ro_ready;
    wire [127:0] ro_data;
    wire [4:0]  ro_blk;

    s1_intra u_s1 (
        .clk(clk), .rst(rst), .frm_valid(frm_valid), .frm_ready(frm_ready), .frm_mbw(frm_mbw),
        .frm_mbh(frm_mbh), .frm_qp(frm_qp), .sp_valid(sp1_valid), .sp_ready(sp1_ready), .sp_data(sp1_data),
        .cxr_en(cxr1_en), .cxr_addr(cxr1_addr), .cxr_data(cxr1_data), .s2_mbdone(mb_done),
        .mb_valid(m_valid), .mb_ready(m_ready), .mb_x(m_x), .mb_y(m_y), .mb_i16(m_i16),
        .mb_i4modes(m_modes), .mb_i16mode(m_i16m), .mb_cmode(m_cm), .mb_qp(m_qp), .mb_cost4(), .mb_cost16(), .mb_inter(1'b0));

    s2_ipred u_ip (
        .clk(clk), .rst(rst),
        .mb_valid(m_valid), .mb_ready(m_ready), .mb_x(m_x), .mb_y(m_y), .mb_i16(m_i16),
        .mb_i4modes(m_modes), .mb_i16mode(m_i16m), .mb_cmode(m_cm), .mb_qp(m_qp),
        .sp_valid(sp_valid), .sp_ready(sp_ready), .sp_data(sp_data),
        .cxr_en(cxr_en), .cxr_addr(cxr_addr), .cxr_data(cxr_data),
        .cxw_en(cxw_en), .cxw_addr(cxw_addr), .cxw_be(cxw_be), .cxw_data(cxw_data),
        .out_valid(x_valid), .out_ready(x_ready), .out_src(x_src), .out_pred(x_pred), .out_blk(x_blk),
        .out_qp(x_qp), .out_i16(x_i16), .out_inter(x_inter),
        .ro_valid(ro_valid), .ro_ready(ro_ready), .ro_data(ro_data), .ro_blk(ro_blk),
        .rec_valid(rec_valid), .rec_ready(rec_ready), .rec_data(rec_data), .rec_blk(rec_blk),
        .rec_mbx(rec_mbx), .rec_mby(rec_mby), .mb_done(mb_done),
        .mb_inter(1'b0), .mb_pslot(1'b0), .pb_rd(), .pb_slot(), .pb_row(), .pb_data(128'd0), .pb_free());

    s2_xform u_x (
        .clk(clk), .rst(rst),
        .in_valid(x_valid), .in_ready(x_ready), .in_src(x_src), .in_pred(x_pred), .in_blk(x_blk),
        .in_qp(x_qp), .in_i16(x_i16), .in_inter(x_inter),
        .co_valid(co_valid), .co_ready(co_ready), .co_data(co_data), .co_blk(co_blk), .co_row(co_row),
        .co_last(co_last), .co_tc(co_tc),
        .ro_valid(ro_valid), .ro_ready(ro_ready), .ro_data(ro_data), .ro_blk(ro_blk));

    assign mon_mb = m_valid && m_ready;
    assign mon_mbx = m_x;
    assign mon_mby = m_y;
    assign mon_i16 = m_i16;
    assign mon_modes = m_modes;
    assign mon_i16m = m_i16m;
    assign mon_cm = m_cm;
    assign mon_cost4 = u_s1.cost4;
    assign mon_cost16 = u_s1.cost16;
    assign mon_costc = u_s1.costc;
    assign mon_xfer = x_valid && x_ready;
    assign mon_src = x_src;
    assign mon_pred = x_pred;
    assign mon_blk = x_blk;

    // context store model
    reg  [63:0] cx [0:511];
    reg  [8:0]  cx_ra, cx_ra1;
    integer i;
    initial for (i = 0; i < 512; i = i + 1) cx[i] = 64'd0;
    always @(posedge clk) begin
        if (cxw_en)
            for (i = 0; i < 8; i = i + 1)
                if (cxw_be[i]) cx[cxw_addr][8*i +: 8] <= cxw_data[8*i +: 8];
        if (cxr_en) cx_ra <= cxr_addr;
        if (cxr1_en) cx_ra1 <= cxr1_addr;
        cxr_data <= cx[cx_ra];
        cxr1_data <= cx[cx_ra1];
    end

    assign sim_n_err = u_s1.sim_n_err + u_ip.sim_n_err + u_x.sim_n_err;
endmodule
