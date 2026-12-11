// s2_xform: the S2 transform / quantise / reconstruct loop of the mode A
// core (Phase 6b R2; docs/h264-core.md sections 2, 3.2, 5).
//
// In: one 4-sample row of a 4x4 block per beat (src and prediction; rows
// 0..3 in order; block index, QPy, I16 and inter flags from the row-0
// beat). Out: quantised levels (one 4-level row per beat, by block index)
// with TotalCoeff, and the reconstructed block (all 16 samples in one beat).
//
//   in -> s2_fwd (residual, forward 4x4) -> coefficient-row FIFO
//      -> quantiser port (arbiter, whole transactions) -> s2_quant
//         -> levels -> coefficient FIFO -> co_*
//         -> dequantised rows -> s2_inv (block store / bypass, inverse,
//            recon) -> recon FIFO -> ro_*
//   s2_ldc (I16 luma DC 4x4 Hadamard) and 2 x s2_cdc (chroma 2x2 DC) share
//   the port; deferred AC blocks wait in s2_inv's block store for their DC.
//
// Block index (in_blk, co_blk, ro_blk): 0-15 luma4x4BlkIdx, 16-19 Cb
// chroma4x4BlkIdx, 20-23 Cr; co_blk 24 = I16 luma DC (4 rows, raster by
// block position x + 4y), 25/26 = Cb/Cr DC (1 row, raster 2x2). Levels and
// samples: element x of a row at [16x +: 16] / [8x +: 8]; ro_data sample
// (x, y) at [8(x + 4y) +: 8]. Level rows are raster rows (row y = vertical
// frequency); S3 applies the zig-zag scan.
//
// Input contract: an I16 MB's 16 luma blocks come before the next I16
// MB's luma blocks, and the 4 blocks of a chroma component of an MB before
// the next MB's blocks of that component (any interleaving otherwise).
// QP must be the same for the blocks of one DC set.
//
// Flow control: every receiver has room reserved before data is sent
// (credits from pointer differences, each pointer owned by one side), so
// the quantiser and inverse pipelines never stall. A block slot (0..23) is
// owned from its row-0 input until its reconstruction enters the recon
// FIFO (toggle pair: in_tog input side, out_tog output side).
`timescale 1ps / 1ps
module s2_xform (
    input             clk,
    input             rst,
    input             in_valid,
    output            in_ready,
    input  [31:0]     in_src,
    input  [31:0]     in_pred,
    input  [4:0]      in_blk,
    input  [5:0]      in_qp,
    input             in_i16,
    input             in_inter,
    output            co_valid,
    input             co_ready,
    output [63:0]     co_data,
    output [4:0]      co_blk,
    output [1:0]      co_row,
    output            co_last,
    output [4:0]      co_tc,
    output            ro_valid,
    input             ro_ready,
    output [127:0]    ro_data,
    output [4:0]      ro_blk
);
`include "s2/s2_func.vh"
    localparam CO_AW = 4;               // coefficient FIFO: 16 words

    // ---------------------------------------------------------------- slots
    reg  [23:0] in_tog, out_tog;
    wire [23:0] slot_busy = in_tog ^ out_tog;
    wire        claim, free;
    wire [4:0]  claim_blk, free_blk;
    always @(posedge clk)
        if (rst) in_tog <= 24'd0;
        else if (claim) in_tog[claim_blk] <= ~in_tog[claim_blk];
    always @(posedge clk)
        if (rst) out_tog <= 24'd0;
        else if (free) out_tog[free_blk] <= ~out_tog[free_blk];

    // ---------------------------------------------------------------- forward
    wire        pw_en;
    wire [4:0]  pw_blk;
    wire [1:0]  pw_row;
    wire [31:0] pw_data;
    wire        cf_valid, cf_rd;
    wire [63:0] cf_x;
    wire [19:0] cf_tag;
    s2_fwd u_fwd (
        .clk(clk), .rst(rst), .in_valid(in_valid), .in_ready(in_ready), .in_src(in_src),
        .in_pred(in_pred), .in_blk(in_blk), .in_qp(in_qp), .in_i16(in_i16), .in_inter(in_inter),
        .slot_busy(slot_busy), .claim(claim), .claim_blk(claim_blk),
        .pw_en(pw_en), .pw_blk(pw_blk), .pw_row(pw_row), .pw_data(pw_data),
        .cf_valid(cf_valid), .cf_x(cf_x), .cf_tag(cf_tag), .cf_rd(cf_rd));

    // ---------------------------------------------------------------- quantiser outputs
    wire        qe_v, qe_last, dq_v;
    wire [71:0] qe_val;
    wire [19:0] qe_tag, dq_tag;
    wire [4:0]  qe_tc;
    wire [79:0] dq_d;

    // ---------------------------------------------------------------- DC units
    wire [4:0]  cf_blk = cf_tag[16:12];
    wire [1:0]  cf_row = cf_tag[11:10];
    wire        cf_dcsep = cf_tag[1];
    wire        cf_luma = cf_blk < 5'd16, cf_cb = cf_blk >= 5'd16 && cf_blk < 5'd20, cf_cr = cf_blk >= 5'd20;
    wire        ac_we;
    wire        cap = ac_we && cf_row == 2'd0 && cf_dcsep;

    wire        l_full, l_gen, l_req, l_reqq, l_we, l_done, dcy_valid, dcy_gen, dcy_free_tog;
    wire [71:0] l_x;
    wire [19:0] l_tag;
    wire [319:0] dcy;
    wire [3:0]  gnt;
    s2_ldc u_ldc (
        .clk(clk), .rst(rst), .cap(cap && cf_luma), .cap_blk(cf_blk[3:0]), .cap_val(cf_x[15:0]),
        .cap_m6(cf_tag[9:7]), .cap_q6(cf_tag[6:3]), .cap_inter(cf_tag[2]),
        .coll_full(l_full), .coll_gen(l_gen),
        .req(l_req), .req_q(l_reqq), .gnt(gnt[1]), .p_we(l_we), .p_x(l_x), .p_tag(l_tag), .p_done(l_done),
        .qe_v(qe_v), .qe_val(qe_val), .qe_tag(qe_tag), .dq_v(dq_v), .dq_d(dq_d), .dq_tag(dq_tag),
        .dcy(dcy), .dcy_valid(dcy_valid), .dcy_gen(dcy_gen), .dcy_free_tog(dcy_free_tog));

    wire        b_full, b_gen, b_req, b_reqq, b_we, b_done, dcb_valid, dcb_gen, dcb_free_tog;
    wire        r_full, r_gen, r_req, r_reqq, r_we, r_done, dcr_valid, dcr_gen, dcr_free_tog;
    wire [71:0] b_x, r_x;
    wire [19:0] b_tag, r_tag;
    wire [79:0] dcb, dcr;
    s2_cdc #(.DCBLK(5'd25)) u_cdc_b (
        .clk(clk), .rst(rst), .cap(cap && cf_cb), .cap_blk(cf_blk[1:0]), .cap_val(cf_x[15:0]),
        .cap_m6(cf_tag[9:7]), .cap_q6(cf_tag[6:3]), .cap_inter(cf_tag[2]),
        .coll_full(b_full), .coll_gen(b_gen),
        .req(b_req), .req_q(b_reqq), .gnt(gnt[2]), .p_we(b_we), .p_x(b_x), .p_tag(b_tag), .p_done(b_done),
        .qe_v(qe_v), .qe_val(qe_val), .qe_tag(qe_tag), .dq_v(dq_v), .dq_d(dq_d), .dq_tag(dq_tag),
        .dcc(dcb), .dcc_valid(dcb_valid), .dcc_gen(dcb_gen), .dcc_free_tog(dcb_free_tog));
    s2_cdc #(.DCBLK(5'd26)) u_cdc_r (
        .clk(clk), .rst(rst), .cap(cap && cf_cr), .cap_blk(cf_blk[1:0]), .cap_val(cf_x[15:0]),
        .cap_m6(cf_tag[9:7]), .cap_q6(cf_tag[6:3]), .cap_inter(cf_tag[2]),
        .coll_full(r_full), .coll_gen(r_gen),
        .req(r_req), .req_q(r_reqq), .gnt(gnt[3]), .p_we(r_we), .p_x(r_x), .p_tag(r_tag), .p_done(r_done),
        .qe_v(qe_v), .qe_val(qe_val), .qe_tag(qe_tag), .dq_v(dq_v), .dq_d(dq_d), .dq_tag(dq_tag),
        .dcc(dcr), .dcc_valid(dcr_valid), .dcc_gen(dcr_gen), .dcc_free_tog(dcr_free_tog));

    // ---------------------------------------------------------------- quantiser port arbiter
    // Requesters: 0 AC block (4 rows), 1 luma DC, 2 Cb DC, 3 Cr DC (one Q
    // or D transaction each). Fixed priority 1 > 2 > 3 > 0 (DC first, it
    // gates reconstruction); a grant is held until the owner's done.
    // A Q transaction is requested only with room in the coefficient FIFO
    // for all its words, counting words already sent into the quantiser.
    reg  [5:0]  co_issued;              // level rows sent into the port (port side)
    reg  [5:0]  co_rd_cnt;              // coefficient words read (output side)
    wire [CO_AW:0] co_count;
`ifdef S2_BROKEN_CREDIT
    // deliberately broken: counts only words already in the FIFO, not those in flight
    wire [5:0]  co_occ = co_count;
`else
    wire [5:0]  co_occ = co_issued - co_rd_cnt;
`endif
    wire        room4 = co_occ <= 6'd12, room1 = co_occ <= 6'd15;
`ifdef S2_BROKEN_ARB
    // deliberately broken: AC requests at any row (with the unheld grant below,
    // a DC transaction can cut into an AC block)
    wire        ac_req = cf_valid && room4;
`else
    wire        ac_req = cf_valid && cf_row == 2'd0 && room4 &&
                         !(cf_dcsep && (cf_luma ? l_full : cf_cb ? b_full : r_full));
`endif
    wire [3:0]  rq = {r_req && (!r_reqq || room1), b_req && (!b_reqq || room1),
                      l_req && (!l_reqq || room4), ac_req};
    wire [3:0]  pick = rq[1] ? 4'b0010 : rq[2] ? 4'b0100 : rq[3] ? 4'b1000 : rq[0] ? 4'b0001 : 4'b0000;
    reg         busy;
    reg  [3:0]  owner;
`ifdef S2_BROKEN_ARB
    assign gnt = pick;
`else
    assign gnt = busy ? owner : pick;
`endif
    assign ac_we = gnt[0] && cf_valid;
    assign cf_rd = ac_we;
    wire        ac_done = ac_we && cf_row == 2'd3;
    wire [3:0]  done = {r_done, b_done, l_done, ac_done};
    always @(posedge clk)
        if (rst)
            busy <= 1'b0;
        else if (!busy) begin
            if (|pick && !(|(pick & done))) begin
                busy <= 1'b1;
                owner <= pick;
            end
        end else if (|(owner & done))
            busy <= 1'b0;

    // port mux
    wire [71:0] ac_x = {{2{cf_x[63]}}, cf_x[63:48], {2{cf_x[47]}}, cf_x[47:32],
                        {2{cf_x[31]}}, cf_x[31:16], {2{cf_x[15]}}, cf_x[15:0]};
    // generation of the DC set a DC-path block belongs to: the collector's
    // at the block's row 0 (the capture flips it after the last block of a set)
    wire        ac_gen0 = cf_luma ? l_gen : cf_cb ? b_gen : r_gen;
    reg         ac_gen_q;
    always @(posedge clk)
        if (ac_we && cf_row == 2'd0) ac_gen_q <= ac_gen0;
    wire        ac_gen = cf_row == 2'd0 ? ac_gen0 : ac_gen_q;
    wire [19:0] ac_tag = {cf_tag[19:1], cf_dcsep ? ac_gen : 1'b0};
    wire        q_we = ac_we || l_we || b_we || r_we;
    wire [71:0] q_x = l_we ? l_x : b_we ? b_x : r_we ? r_x : ac_x;
    wire [19:0] q_tag = l_we ? l_tag : b_we ? b_tag : r_we ? r_tag : ac_tag;
    wire [2:0]  q_mode = q_tag[19:17];
    wire        q_lvl = q_mode == M_AC || q_mode == M_LQ || q_mode == M_CQ;
    always @(posedge clk)
        if (rst) co_issued <= 6'd0;
        else if (q_we && q_lvl) co_issued <= co_issued + 1'b1;

    s2_quant u_q (
        .clk(clk), .rst(rst), .q_we(q_we), .q_x(q_x), .q_tag(q_tag),
        .qe_v(qe_v), .qe_val(qe_val), .qe_tag(qe_tag), .qe_last(qe_last), .qe_tc(qe_tc),
        .dq_v(dq_v), .dq_d(dq_d), .dq_tag(dq_tag));

    // ---------------------------------------------------------------- coefficient FIFO
    wire [2:0]  qe_mode = qe_tag[19:17];
    wire        co_wr = qe_v && (qe_mode == M_AC || qe_mode == M_LQ || qe_mode == M_CQ);
    wire [76:0] co_q;
    wire        co_empty;
    s2_fifo #(.W(77), .AW(CO_AW), .NAME("s2.co_fifo")) u_co (
        .clk(clk), .rst(rst), .wr(co_wr),
        .wdata({qe_val[69:54], qe_val[51:36], qe_val[33:18], qe_val[15:0],
                qe_tag[16:12], qe_tag[11:10], qe_last, qe_tc}),
        .rd(co_valid && co_ready), .rdata(co_q), .empty(co_empty), .count(co_count));
    assign co_valid = !co_empty;
    assign {co_data, co_blk, co_row, co_last, co_tc} = co_q;
    always @(posedge clk)
        if (rst) co_rd_cnt <= 6'd0;
        else if (co_valid && co_ready) co_rd_cnt <= co_rd_cnt + 1'b1;

    // ---------------------------------------------------------------- inverse + recon
    wire        rf_wr;
    wire [127:0] rf_data;
    wire [4:0]  rf_blk;
    reg  [2:0]  ro_rd_cnt;
    s2_inv u_inv (
        .clk(clk), .rst(rst), .pw_en(pw_en), .pw_blk(pw_blk), .pw_row(pw_row), .pw_data(pw_data),
        .dq_v(dq_v), .dq_d(dq_d), .dq_tag(dq_tag),
        .dcy(dcy), .dcy_valid(dcy_valid), .dcy_gen(dcy_gen), .dcy_free_tog(dcy_free_tog),
        .dcb(dcb), .dcb_valid(dcb_valid), .dcb_gen(dcb_gen), .dcb_free_tog(dcb_free_tog),
        .dcr(dcr), .dcr_valid(dcr_valid), .dcr_gen(dcr_gen), .dcr_free_tog(dcr_free_tog),
        .ro_rd_cnt(ro_rd_cnt), .rf_wr(rf_wr), .rf_data(rf_data), .rf_blk(rf_blk),
        .free(free), .free_blk(free_blk));

    wire [132:0] ro_q;
    wire         ro_empty;
    s2_fifo #(.W(133), .AW(2), .NAME("s2.ro_fifo")) u_ro (
        .clk(clk), .rst(rst), .wr(rf_wr), .wdata({rf_blk, rf_data}),
        .rd(ro_valid && ro_ready), .rdata(ro_q), .empty(ro_empty), .count());
    assign ro_valid = !ro_empty;
    assign {ro_blk, ro_data} = ro_q;
    always @(posedge clk)
        if (rst) ro_rd_cnt <= 3'd0;
        else if (ro_valid && ro_ready) ro_rd_cnt <= ro_rd_cnt + 1'b1;

    // ---------------------------------------------------------------- simulation checkers
`ifdef SIM
    wire [31:0] e_in, e_co, e_ro, e_port, e_live;
    vr_check #(.W(77), .NAME("s2.in")) u_chk_in (
        .clk(clk), .rst(rst), .valid(in_valid), .ready(in_ready),
        .data({in_src, in_pred, in_blk, in_qp, in_i16, in_inter}),
        .error(), .n_err(e_in), .n_xfer());
    vr_check #(.W(77), .NAME("s2.co")) u_chk_co (
        .clk(clk), .rst(rst), .valid(co_valid), .ready(co_ready),
        .data({co_data, co_blk, co_row, co_last, co_tc}), .error(), .n_err(e_co), .n_xfer());
    vr_check #(.W(133), .NAME("s2.ro")) u_chk_ro (
        .clk(clk), .rst(rst), .valid(ro_valid), .ready(ro_ready),
        .data({ro_blk, ro_data}), .error(), .n_err(e_ro), .n_xfer());
    port_owner_check #(.N(4), .NAME("s2.qport"), .CHECK_GRANT(1)) u_chk_port (
        .clk(clk), .rst(rst), .we({r_we, b_we, l_we, ac_we}), .req(rq), .gnt(gnt), .done(done),
        .error(), .n_err(e_port), .n_txn());
    // whole loop: no 300 cycles without progress while blocks are in flight
    // and the outputs are not back-pressured
    liveness_check #(.N(300), .NAME("s2.progress")) u_chk_prog (
        .clk(clk), .rst(rst), .start(1'b0), .done(1'b0),
        .busy(|slot_busy && co_ready && ro_ready),
        .progress((in_valid && in_ready) || (co_valid && co_ready) || (ro_valid && ro_ready)),
        .error(), .n_err(e_live), .outstanding(), .n_done(), .max_lat());
    // per block slot: claimed -> reconstructed within 5000 cycles
    wire [31:0] e_slot [0:23];
    wire [31:0] lat_slot [0:23];
    genvar s;
    generate
        for (s = 0; s < 24; s = s + 1) begin : g_slot
            liveness_check #(.N(5000), .DEPTH(1), .NAME("s2.slot")) u_chk_slot (
                .clk(clk), .rst(rst), .start(claim && claim_blk == s), .done(free && free_blk == s),
                .busy(1'b0), .progress(1'b0),
                .error(), .n_err(e_slot[s]), .outstanding(), .n_done(), .max_lat(lat_slot[s]));
        end
    endgenerate
    reg [31:0] sim_n_err, sim_max_lat;
    integer k;
    always @* begin
        sim_n_err = e_in + e_co + e_ro + e_port + e_live + u_fwd.u_cf.n_err + u_co.n_err + u_ro.n_err
                    + u_q.n_err + u_inv.n_err;
        sim_max_lat = 0;
        for (k = 0; k < 24; k = k + 1) begin
            sim_n_err = sim_n_err + e_slot[k];
            if (lat_slot[k] > sim_max_lat) sim_max_lat = lat_slot[k];
        end
    end
`endif
endmodule
