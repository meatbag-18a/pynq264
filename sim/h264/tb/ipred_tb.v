// ipred_tb: bench harness for the S2 intra predictor / wavefront scheduler
// (rtl/h264/s2/s2_ipred.v) driving the S2 transform loop (s2_xform), with
// a memory model of the neighbour context store (512 x 64 bit, byte write
// enables, registered read: CX_LAT = 2). Bench: sim/h264/test_s2_ipred.py.
`timescale 1ps / 1ps
module ipred_tb (
    input             clk,
    input             rst,
    input             mb_valid,
    output            mb_ready,
    input  [6:0]      mb_x,
    input  [6:0]      mb_y,
    input             mb_i16,
    input  [31:0]     mb_i4modes,
    input  [1:0]      mb_i16mode,
    input  [1:0]      mb_cmode,
    input  [5:0]      mb_qp,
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
    // monitor of the s2_xform input (bench checks prediction rows)
    output            mon_xfer,
    output [31:0]     mon_src,
    output [31:0]     mon_pred,
    output [4:0]      mon_blk,
    output [31:0]     sim_n_err
);
    wire        cxr_en, cxw_en;
    wire [8:0]  cxr_addr, cxw_addr;
    wire [7:0]  cxw_be;
    wire [63:0] cxw_data;
    reg  [63:0] cxr_data;
    wire        x_valid, x_ready, x_i16, x_inter;
    wire [31:0] x_src, x_pred;
    wire [4:0]  x_blk;
    wire [5:0]  x_qp;
    wire        ro_valid, ro_ready;
    wire [127:0] ro_data;
    wire [4:0]  ro_blk;

    s2_ipred u_ip (
        .clk(clk), .rst(rst),
        .mb_valid(mb_valid), .mb_ready(mb_ready), .mb_x(mb_x), .mb_y(mb_y), .mb_i16(mb_i16),
        .mb_i4modes(mb_i4modes), .mb_i16mode(mb_i16mode), .mb_cmode(mb_cmode), .mb_qp(mb_qp),
        .sp_valid(sp_valid), .sp_ready(sp_ready), .sp_data(sp_data),
        .cxr_en(cxr_en), .cxr_addr(cxr_addr), .cxr_data(cxr_data),
        .cxw_en(cxw_en), .cxw_addr(cxw_addr), .cxw_be(cxw_be), .cxw_data(cxw_data),
        .out_valid(x_valid), .out_ready(x_ready), .out_src(x_src), .out_pred(x_pred), .out_blk(x_blk),
        .out_qp(x_qp), .out_i16(x_i16), .out_inter(x_inter),
        .ro_valid(ro_valid), .ro_ready(ro_ready), .ro_data(ro_data), .ro_blk(ro_blk),
        .rec_valid(rec_valid), .rec_ready(rec_ready), .rec_data(rec_data), .rec_blk(rec_blk),
        .rec_mbx(rec_mbx), .rec_mby(rec_mby), .mb_done(),
        .mb_inter(1'b0), .mb_pslot(1'b0), .pb_rd(), .pb_slot(), .pb_row(), .pb_data(128'd0), .pb_free());

    s2_xform u_x (
        .clk(clk), .rst(rst),
        .in_valid(x_valid), .in_ready(x_ready), .in_src(x_src), .in_pred(x_pred), .in_blk(x_blk),
        .in_qp(x_qp), .in_i16(x_i16), .in_inter(x_inter),
        .co_valid(co_valid), .co_ready(co_ready), .co_data(co_data), .co_blk(co_blk), .co_row(co_row),
        .co_last(co_last), .co_tc(co_tc),
        .ro_valid(ro_valid), .ro_ready(ro_ready), .ro_data(ro_data), .ro_blk(ro_blk));

    assign mon_xfer = x_valid && x_ready;
    assign mon_src = x_src;
    assign mon_pred = x_pred;
    assign mon_blk = x_blk;

    // context store model: registered address, registered output (2 cycles)
    reg  [63:0] cx [0:511];
    reg  [8:0]  cx_ra;
    integer i;
    initial for (i = 0; i < 512; i = i + 1) cx[i] = 64'd0;
    always @(posedge clk) begin
        if (cxw_en)
            for (i = 0; i < 8; i = i + 1)
                if (cxw_be[i]) cx[cxw_addr][8*i +: 8] <= cxw_data[8*i +: 8];
        if (cxr_en) cx_ra <= cxr_addr;
        cxr_data <= cx[cx_ra];
    end

    assign sim_n_err = u_ip.sim_n_err + u_x.sim_n_err;
endmodule
