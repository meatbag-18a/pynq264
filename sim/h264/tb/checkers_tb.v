// Harness for the Phase 6b simulation checkers (rtl/h264/sim/): every
// input is driven by test_checkers.py; one instance of each checker.
`timescale 1ps / 1ps
module checkers_tb;
    reg        clk = 1'b0;
    reg        rst = 1'b1;

    // vr_check
    reg        valid = 1'b0, ready = 1'b0;
    reg [15:0] data = 16'd0;
    wire       vr_error;
    wire [31:0] vr_n_err, vr_n_xfer;
    vr_check #(.W(16), .NAME("tb.vr")) u_vr (
        .clk(clk), .rst(rst), .valid(valid), .ready(ready), .data(data),
        .error(vr_error), .n_err(vr_n_err), .n_xfer(vr_n_xfer));

    // port_owner_check, 4 writers, arbiter checks on
    reg [3:0]  we = 4'd0, req = 4'd0, gnt = 4'd0, done = 4'd0;
    wire       po_error;
    wire [31:0] po_n_err, po_n_txn;
    port_owner_check #(.N(4), .NAME("tb.port"), .CHECK_GRANT(1)) u_po (
        .clk(clk), .rst(rst), .we(we), .req(req), .gnt(gnt), .done(done),
        .error(po_error), .n_err(po_n_err), .n_txn(po_n_txn));
    // same write enables, one-writer rule only
    wire       wo_error;
    wire [31:0] wo_n_err, wo_n_txn;
    port_owner_check #(.N(4), .NAME("tb.writers")) u_wo (
        .clk(clk), .rst(rst), .we(we), .req(4'd0), .gnt(4'd0), .done(4'd0),
        .error(wo_error), .n_err(wo_n_err), .n_txn(wo_n_txn));

    // liveness_check, start/done with N=20 and up to 4 open; busy/progress N=20
    reg        start = 1'b0, fin = 1'b0, busy = 1'b0, progress = 1'b0;
    wire       lv_error;
    wire [31:0] lv_n_err, lv_open, lv_n_done, lv_max_lat;
    liveness_check #(.N(20), .DEPTH(4), .NAME("tb.live")) u_lv (
        .clk(clk), .rst(rst), .start(start), .done(fin), .busy(busy), .progress(progress),
        .error(lv_error), .n_err(lv_n_err), .outstanding(lv_open), .n_done(lv_n_done),
        .max_lat(lv_max_lat));
endmodule
