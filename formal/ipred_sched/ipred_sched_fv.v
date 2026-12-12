// Formal harness for the S2 I4x4 wavefront issue scheduler (the issue side
// of rtl/h264/s2/s2_ipred.v), F2 (PLAN.md "Later TODOs (verification)";
// docs/h264-core.md sections 3.2, 5; D1).
//
// The real s2_ipred is read unchanged; the harness drives its ports and
// checks the scheduler at the ports only (the data paths are cut off by
// `flatten; opt_clean`: out_src / out_pred / cxw_* / rec_data are not used).
//
// Grant = the issue of a block to s2_xform: 4 beats (rows) on out_*. The
// "requesters" are the 24 blocks of the (up to two) issuing MBs; a block may
// be granted only when its inputs are reconstructed and its s2_xform slot
// is free. MB numbers are recovered from per-index counters: the k-th issue
// (and the k-th recon) of block index b belongs to MB k (the per-index MB
// order is the s2_xform contract).
//
// Environment:
//   records  mb_valid held until mb_ready, fields stable; MBs in raster
//            order of a picture W MBs wide (W an arbitrary constant 1..4, so
//            narrow pictures where the MB above is the previous one are in);
//            kind I4x4 / I16 / inter free, modes free.
//   source   sp_valid free (data free); MB k's beats are the k-th 96.
//   s2_xform out_ready free; a recon (ro_valid, held with ro_blk until
//            rec_ready) only for a block whose 4 rows were taken and which
//            was not reconstructed yet, in any order and with any latency.
//            This over-approximates s2_xform (e.g. I16 luma is returned only
//            after the MB's DC set): sound for the safety checks.
//   context store / prediction buffer data free.
//   `define F_LIVE (bounded liveness): records, source, out_ready and
//   rec_ready always available, and every block reconstructed exactly L_RC
//   cycles after its last row was taken.
//
// Assertions:
//   held: the 4 beats of a block are consecutive transfers with the same
//     out_blk (no other block's row in between); out_valid/out_blk held
//     until out_ready;
//   one owner per slot: a block is issued only while its s2_xform slot is
//     free (its previous issue was reconstructed);
//   grant only to a ready requester: the block belongs to an accepted MB
//     whose source is complete, and its intra inputs are reconstructed:
//     I4x4 left (x - 1, y) / top (x, y - 1) in the MB, the left MB's
//     (3, y) for x = 0, the MB above's bottom row for y = 0; I16 luma the
//     left MB's right column and the MB above's bottom row; intra chroma
//     the left MB's right chroma column and the MB above's bottom chroma
//     row;
//   recon bookkeeping: rec_mbx / rec_mby name the MB the recon belongs to;
//     mb_done comes in MB order, once all 24 blocks of that MB are back;
//   bounded liveness (F_LIVE): while an accepted MB has blocks not yet
//     issued, a block is issued at least every N_ISS cycles.
// `define IP_BROKEN_DEP / IP_BROKEN_OVL are the RTL's own broken variants
// (left dependency inside the MB ignored / x = 0 block of the newer MB
// waits only for the older MB's (3, y) to be issued).
`default_nettype none
`timescale 1ps / 1ps
module ipred_sched_fv #(
    parameter N_ISS = 64,               // liveness bound (cycles between issues while work is pending)
    parameter L_RC  = 4                 // recon latency in the F_LIVE environment
) (
    input  wire         clk,
    input  wire         rst,
    input  wire         mb_valid,
    input  wire [1:0]   mb_kind,        // 0 I4x4, 1 I16, 2 inter
    input  wire [31:0]  mb_i4modes,
    input  wire [1:0]   mb_i16mode,
    input  wire [1:0]   mb_cmode,
    input  wire [5:0]   mb_qp,
    input  wire         mb_pslot,
    input  wire         sp_valid,
    input  wire [31:0]  sp_data,
    input  wire [63:0]  cxr_data,
    input  wire         out_ready,
    input  wire         ro_valid,
    input  wire [4:0]   ro_blk,
    input  wire [127:0] ro_data,
    input  wire         rec_ready,
    input  wire [127:0] pb_data
);
    // ------------------------------------------------------------ picture geometry
    (* anyconst *) reg [2:0] f_w;      // picture width in MBs
    reg  [6:0]  f_nx, f_ny;             // position of the next record

    wire        mb_ready, sp_ready, out_valid, rec_valid, mb_done;
    wire [4:0]  out_blk, rec_blk;
    wire [6:0]  rec_mbx, rec_mby;
    wire        ro_ready;

    s2_ipred dut (
        .clk(clk), .rst(rst),
        .mb_valid(mb_valid), .mb_ready(mb_ready), .mb_x(f_nx), .mb_y(f_ny),
        .mb_i16(mb_kind == 2'd1), .mb_i4modes(mb_i4modes), .mb_i16mode(mb_i16mode),
        .mb_cmode(mb_cmode), .mb_qp(mb_qp), .mb_inter(mb_kind == 2'd2), .mb_pslot(mb_pslot),
        .sp_valid(sp_valid), .sp_ready(sp_ready), .sp_data(sp_data),
        .cxr_en(), .cxr_addr(), .cxr_data(cxr_data),
        .cxw_en(), .cxw_addr(), .cxw_be(), .cxw_data(),
        .out_valid(out_valid), .out_ready(out_ready), .out_src(), .out_pred(), .out_blk(out_blk),
        .out_qp(), .out_i16(), .out_inter(),
        .ro_valid(ro_valid), .ro_ready(ro_ready), .ro_data(ro_data), .ro_blk(ro_blk),
        .rec_valid(rec_valid), .rec_ready(rec_ready), .rec_data(), .rec_blk(rec_blk),
        .rec_mbx(rec_mbx), .rec_mby(rec_mby), .mb_done(mb_done),
        .pb_rd(), .pb_slot(), .pb_row(), .pb_data(pb_data), .pb_free());

    function [3:0] blk;                 // (x, y) -> luma4x4BlkIdx
        input [1:0] x, y;
        blk = {y[1], x[1], y[0], x[0]};
    endfunction

    // ------------------------------------------------------------ shadow bookkeeping
    wire        mb_acc = mb_valid && mb_ready;
    wire        sp_acc = sp_valid && sp_ready;
    wire        o_x = out_valid && out_ready;
    wire        cap = ro_valid && rec_ready;
    reg  [1:0]  f_orow;                 // row of the block being transferred
    reg  [4:0]  f_oblk;
    wire        ob0 = o_x && f_orow == 2'd0;    // first row of a block
    wire        ob3 = o_x && f_orow == 2'd3;    // last row

    reg  [3:0]  f_mbn;                  // records accepted (mod 16)
    reg  [1:0]  f_kind [0:7];           // per MB (mod 8): kind, position
    reg  [6:0]  f_tx [0:7], f_ty [0:7];
    reg  [6:0]  f_spb;                  // source beat in MB
    reg  [3:0]  f_spm;                  // source MBs complete
    reg  [95:0] f_icnt, f_rcnt;         // per block index: issues / recons (4 bits each)
    reg  [23:0] f_pend;                 // 4 rows taken, recon not yet back
    reg  [3:0]  f_dn;                   // mb_done pulses

    always @(posedge clk)
        if (rst) begin
            f_nx <= 7'd0; f_ny <= 7'd0;
            f_orow <= 2'd0;
            f_mbn <= 4'd0;
            f_spb <= 7'd0; f_spm <= 4'd0;
            f_pend <= 24'd0;
            f_dn <= 4'd0;
        end else begin
            if (mb_acc) begin
                f_mbn <= f_mbn + 1'b1;
                f_kind[f_mbn[2:0]] <= mb_kind;
                f_tx[f_mbn[2:0]] <= f_nx;
                f_ty[f_mbn[2:0]] <= f_ny;
                f_nx <= (f_nx == f_w - 1'b1) ? 7'd0 : f_nx + 1'b1;
                if (f_nx == f_w - 1'b1) f_ny <= f_ny + 1'b1;
            end
            if (sp_acc) begin
                f_spb <= (f_spb == 7'd95) ? 7'd0 : f_spb + 1'b1;
                if (f_spb == 7'd95) f_spm <= f_spm + 1'b1;
            end
            if (o_x) f_orow <= f_orow + 1'b1;
            f_pend <= (f_pend | (ob3 ? 24'd1 << out_blk : 24'd0)) & ~(cap ? 24'd1 << ro_blk : 24'd0);
            if (mb_done) f_dn <= f_dn + 1'b1;
        end
    always @(posedge clk)
        if (ob0) f_oblk <= out_blk;

    genvar gb;
    generate
        for (gb = 0; gb < 24; gb = gb + 1) begin : g_cnt
            always @(posedge clk)
                if (rst) begin
                    f_icnt[4*gb +: 4] <= 4'd0;
                    f_rcnt[4*gb +: 4] <= 4'd0;
                end else begin
                    if (ob0 && out_blk == gb) f_icnt[4*gb +: 4] <= f_icnt[4*gb +: 4] + 1'b1;
                    if (cap && ro_blk == gb) f_rcnt[4*gb +: 4] <= f_rcnt[4*gb +: 4] + 1'b1;
                end
        end
    endgenerate

    // the issued block's MB and the MBs it depends on
    wire [3:0]  f_m = f_icnt[4*out_blk +: 4];       // MB of the block on out_* (valid at ob0)
    wire [3:0]  f_ml = f_m - 1'b1;                  // left MB (raster order)
    wire [3:0]  f_ma = f_m - {1'b0, f_w};           // MB above
    wire [1:0]  f_k = f_kind[f_m[2:0]];
    wire        f_x0 = f_tx[f_m[2:0]] == 7'd0, f_y0 = f_ty[f_m[2:0]] == 7'd0;
    wire [1:0]  bx = {out_blk[2], out_blk[0]}, by = {out_blk[3], out_blk[1]};
    // block b of MB q reconstructed: q < rcnt[b] (window of 7 MBs, 4-bit counters)
    reg  [23:0] rd_m, rd_ml, rd_ma;
    reg  [3:0]  d0, d1, d2;
    integer b;
    always @* begin
        for (b = 0; b < 24; b = b + 1) begin
            d0 = f_rcnt[4*b +: 4] - f_m;
            d1 = f_rcnt[4*b +: 4] - f_ml;
            d2 = f_rcnt[4*b +: 4] - f_ma;
            rd_m[b]  = d0 != 4'd0 && !d0[3];
            rd_ml[b] = d1 != 4'd0 && !d1[3];
            rd_ma[b] = d2 != 4'd0 && !d2[3];
        end
    end
    wire [3:0]  d_mb = f_mbn - f_m, d_sp = f_spm - f_m;
    // luma bottom row (x, 3), right column (3, y); chroma right column (blocks 17, 19, 21, 23), bottom row (18, 19, 22, 23)
    wire        top_luma_ok = rd_ma[10] && rd_ma[11] && rd_ma[14] && rd_ma[15];
    wire        left_luma_ok = rd_ml[5] && rd_ml[7] && rd_ml[13] && rd_ml[15];
    wire        left_chroma_ok = rd_ml[17] && rd_ml[19] && rd_ml[21] && rd_ml[23];
    wire        top_chroma_ok = rd_ma[18] && rd_ma[19] && rd_ma[22] && rd_ma[23];
    wire        left_ok = bx != 2'd0 ? rd_m[blk(bx - 1'b1, by)] : (f_x0 || rd_ml[blk(2'd3, by)]);
    wire        top_ok = by != 2'd0 ? rd_m[blk(bx, by - 1'b1)] : (f_y0 || rd_ma[blk(bx, 2'd3)]);

`ifdef FORMAL
    reg f_past_valid = 1'b0;
    always @(posedge clk)
        f_past_valid <= 1'b1;
    always @(*)
        assume (rst == !f_past_valid);

    // ------------------------------------------------------------ environment
    always @(*) begin
        assume (f_w >= 3'd1 && f_w <= 3'd4);
        assume (mb_kind != 2'd3);
        if (ro_valid) assume (ro_blk < 5'd24 && f_pend[ro_blk]);
    end
    always @(posedge clk)
        if (f_past_valid && !$past(rst)) begin
            if ($past(mb_valid && !mb_ready))
                assume (mb_valid && $stable(mb_kind) && $stable(mb_i4modes) && $stable(mb_i16mode)
                        && $stable(mb_cmode) && $stable(mb_qp) && $stable(mb_pslot));
            if ($past(ro_valid && !rec_ready))
                assume (ro_valid && $stable(ro_blk));
        end

`ifdef F_LIVE
    reg  [L_RC-1:0]   f_dl_v;           // recon delay line
    reg  [5*L_RC-1:0] f_dl_b;
    always @(posedge clk)
        if (rst) f_dl_v <= {L_RC{1'b0}};
        else begin
            f_dl_v <= {f_dl_v[L_RC-2:0], ob3};
            f_dl_b <= {f_dl_b[5*L_RC-6:0], out_blk};
        end
    always @(*) begin
        assume (mb_valid && sp_valid && out_ready && rec_ready);
        assume (ro_valid == f_dl_v[L_RC-1]);
        if (ro_valid) assume (ro_blk == f_dl_b[5*L_RC-1 -: 5]);
    end
`endif

    // ------------------------------------------------------------ safety
    always @(*)
        if (f_past_valid && !rst) begin
            // held: the block's rows are consecutive
            if (out_valid) assert (out_blk < 5'd24);
            if (out_valid && f_orow != 2'd0) assert (out_blk == f_oblk);
            if (ob0) begin
                // one owner per s2_xform slot
                assert (!f_pend[out_blk]);
                // the block belongs to an accepted MB with its source in
                assert (d_mb != 4'd0 && !d_mb[3]);
                assert (d_sp != 4'd0 && !d_sp[3]);
                // intra inputs reconstructed
                if (f_k == 2'd0 && out_blk < 5'd16)
                    assert (left_ok && top_ok);
                if (f_k == 2'd1 && out_blk < 5'd16)
                    assert ((f_x0 || left_luma_ok) && (f_y0 || top_luma_ok));
                if (f_k != 2'd2 && out_blk >= 5'd16)
                    assert ((f_x0 || left_chroma_ok) && (f_y0 || top_chroma_ok));
            end
            // recon: the MB it belongs to
            if (rec_valid)
                assert (rec_blk == ro_blk && rec_mbx == f_tx[f_rcnt[4*ro_blk +: 3]]
                        && rec_mby == f_ty[f_rcnt[4*ro_blk +: 3]]);
            assert (ro_ready == rec_ready && rec_valid == ro_valid);
        end
    // MB done in MB order, after all 24 recons of that MB
    reg  [23:0] rd_dn;
    reg  [3:0]  d3;
    integer b2;
    always @* begin
        for (b2 = 0; b2 < 24; b2 = b2 + 1) begin
            d3 = f_rcnt[4*b2 +: 4] - f_dn;
            rd_dn[b2] = d3 != 4'd0 && !d3[3];
        end
    end
    always @(*)
        if (f_past_valid && !rst && mb_done)
            assert (&rd_dn);
    // out_* valid/ready
    always @(posedge clk)
        if (f_past_valid && !$past(rst) && !rst && $past(out_valid && !out_ready))
            assert (out_valid && $stable(out_blk));

    // ------------------------------------------------------------ bounded liveness
`ifdef F_LIVE
    reg  [7:0]  f_idle;
    reg         f_work;
    integer b3;
    always @* begin
        f_work = 1'b0;
        for (b3 = 0; b3 < 24; b3 = b3 + 1)
            if (f_icnt[4*b3 +: 4] != f_mbn) f_work = 1'b1;
    end
    always @(posedge clk)
        if (rst) f_idle <= 8'd0;
        else f_idle <= (f_work && !ob0) ? f_idle + 1'b1 : 8'd0;
    always @(*)
        if (f_past_valid && !rst)
            assert (f_idle < N_ISS);
`endif

    // ------------------------------------------------------------ covers
    reg  [23:0] f_iss1;                 // blocks issued at least once
    integer b4;
    always @* begin
        for (b4 = 0; b4 < 24; b4 = b4 + 1)
            f_iss1[b4] = f_icnt[4*b4 +: 4] != 4'd0;
    end
    always @(posedge clk)
        if (f_past_valid && !rst) begin
            // an I4x4 block that needs its left neighbour's recon (block 1 after block 0)
            cover (ob0 && out_blk == 5'd1 && f_k == 2'd0 && f_m == 4'd0);
`ifdef F_COVER_DEEP
            // the first MB completely reconstructed
            cover (mb_done && f_dn == 4'd0);
            // two issuing MBs: MB 1 issues while MB 0 has blocks left
            cover (ob0 && f_m == 4'd1 && !(&f_iss1));
            // a one-MB-wide picture: MB 1 (below MB 0) issues, I4x4
            cover (ob0 && f_m == 4'd1 && f_w == 3'd1 && f_k == 2'd0);
            // MB 1 at x = 1 issues an x = 0 I4x4 block (left MB dependency)
            cover (ob0 && f_m == 4'd1 && f_w >= 3'd2 && f_k == 2'd0 && bx == 2'd0 && by == 2'd1);
`endif
        end
`endif
endmodule
`default_nettype wire
