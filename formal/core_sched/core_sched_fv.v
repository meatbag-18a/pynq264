// Formal harness for the core scheduler: the glue of rtl/h264/h264_core.v
// (frame control, pixel-input framing and broadcast to S1 / S2, the S1 row
// adapter FIFO, the MB-record join S1 -> S2 + S3, the frame-end condition
// and the watchdog). F2 (PLAN.md "Later TODOs (verification)";
// docs/h264-core.md section 5: "MB tokens S1 -> S2 -> S3 ... the
// scheduler's MB counters (no MB skipped or repeated)").
//
// h264_core.v is read unchanged. The .sby script reads its blocks as
// blackboxes and runs `expose -evert -sep __` on the u_* instances: each
// block instance disappears and its ports become ports of h264_core
// (u_ip__mb_ready is s2_ipred's mb_ready output, now an input driven here;
// u_ip__mb_valid the glue's output to it). The blocks are therefore
// abstract: their outputs are free except for the protocol assumptions
// below. The glue wire in_run is exposed too (for the watchdog's stall
// rule). Unconnected block outputs are free (setundef -anyseq).
//
// Environment (assumptions):
//   frame control  start free; mb_width, mb_height >= 1 at a start.
//   pixel input    valid/ready: pix_valid held until pix_ready, data and
//                  flags stable; pix_sof / pix_eol free (framing errors
//                  and aborts are part of the state space). Data: the k-th
//                  beat accepted by S2 since the last pipeline reset
//                  carries the token k (16 bits), so the S1 rows can be
//                  checked (no row skipped, repeated or reordered).
//   S1 / P records valid held until taken, fields stable.
//   S2 (s2_ipred)  mb_ready / sp_ready stay up until a transfer (it is in
//                  IDLE / has a free source slot); mb_done only for an MB
//                  whose record and all 96 source beats it has.
//   S3 (coefbuf)   mi_ready stays up until a transfer (FIFO room).
//   everything else (S3 records, busy flags, written, NAL, reference
//   store) free.
//
// Assertions:
//   record join ("one token to all"): S1's record, P's record, S2's
//     record and the S3 record FIFO push happen in the same cycle or not
//     at all; S2's record input obeys valid/ready (held, stable);
//   pixel broadcast: a beat goes to S2 exactly when the input accepts it in
//     RUN, with the same data; S2's source input obeys valid/ready;
//   S1 rows (F_NO_DATA unset): every row S1 takes is the right 4 beats of
//     the right MB, in order (the adapter FIFO neither drops, repeats nor
//     overflows); S1's row input obeys valid/ready;
//   frame: done only for a started frame, busy from start until done, done
//     one cycle; a frame that ends without being dropped had exactly
//     W x H MBs input and done by S2 and its last NAL word sent;
//   bounded liveness (watchdog): with wd_limit != 0, a started frame ends
//     (done) within wd_limit + 2 cycles of no progress that are not
//     stalled by the NAL sink, the pixel source or the reference store.
`default_nettype none
`timescale 1ps / 1ps
module core_sched_fv (
    input  wire         clk,
    input  wire         rst,
    input  wire         start,
    input  wire [6:0]   mb_width,
    input  wire [6:0]   mb_height,
    input  wire [23:0]  wd_limit,
    input  wire         slice_type,
    input  wire         pix_valid,
    input  wire [31:0]  pix_data,
    input  wire         pix_sof,
    input  wire         pix_eol,
    input  wire         nal_ready,
    input  wire         rd_req_ready,
    input  wire         rd_valid,
    input  wire         wr_req_ready,
    input  wire         wr_ready,
    // abstract blocks: their outputs
    input  wire         s1_frm_ready,
    input  wire         s1_sp_ready,
    input  wire         s1_mb_valid,
    input  wire [6:0]   s1_mb_x,
    input  wire [6:0]   s1_mb_y,
    input  wire         s1_mb_i16,
    input  wire [31:0]  s1_mb_i4modes,
    input  wire         p_d_valid,
    input  wire         p_d_inter,
    input  wire         ip_mb_ready,
    input  wire         ip_sp_ready,
    input  wire         ip_mb_done,
    input  wire         cb_mi_ready,
    input  wire         cb_r_valid,
    input  wire         mbw_rec_ready,
    input  wire         pk_nal_valid,
    input  wire         pk_nal_last,
    input  wire         win_rd_req_valid,
    input  wire         wr_wr_req_valid,
    input  wire         wr_wr_valid
);
    wire        busy, done, st_dropped, err_framing, err_watchdog;
    wire        pix_ready, nal_valid, nal_last, rd_ready, rd_req_valid, wr_req_valid, wr_valid;
    wire        in_run;
    // glue outputs to the blocks
    wire        s1_rst, s1_sp_valid, s1_mb_ready, p_d_ready, ip_rst, ip_mb_valid, ip_sp_valid;
    wire        cb_mi_valid;
    wire [127:0] s1_sp_data;
    wire [31:0] ip_sp_data;
    wire [6:0]  ip_mb_x, ip_mb_y;
    wire        ip_mb_i16;
    wire [31:0] ip_mb_i4modes;

    h264_core dut (
        .clk(clk), .rst(rst),
        .start(start), .busy(busy), .done(done), .mb_width(mb_width), .mb_height(mb_height),
        .qp(6'd26), .slice_type(slice_type), .idr(1'b1), .frame_num(4'd0), .idr_pic_id(16'd0),
        .wd_limit(wd_limit), .ref_base(32'd0), .rec_base(32'd0),
        .st_bits(), .st_mb_count(), .st_skip_count(), .st_intra_count(), .st_cycles(),
        .st_max_mb_cycles(), .st_dropped(st_dropped), .err_framing(err_framing),
        .err_watchdog(err_watchdog), .err_overflow(), .err_unsupported(),
        .pix_valid(pix_valid), .pix_ready(pix_ready), .pix_data(pix_data), .pix_sof(pix_sof),
        .pix_eol(pix_eol),
        .nal_valid(nal_valid), .nal_ready(nal_ready), .nal_data(), .nal_keep(), .nal_last(nal_last),
        .rd_req_valid(rd_req_valid), .rd_req_ready(rd_req_ready), .rd_req_addr(), .rd_req_len(),
        .rd_valid(rd_valid), .rd_ready(rd_ready), .rd_data(64'd0), .rd_last(1'b0),
        .wr_req_valid(wr_req_valid), .wr_req_ready(wr_req_ready), .wr_req_addr(), .wr_req_len(),
        .wr_valid(wr_valid), .wr_ready(wr_ready), .wr_data(), .wr_last(),
        .rec_valid(), .rec_data(), .rec_blk(), .rec_mbx(), .rec_mby(), .sim_n_err(),
        // exposed glue wire
        .in_run(in_run),
        // everted blocks: S1
        .u_s1__rst(s1_rst), .u_s1__frm_ready(s1_frm_ready),
        .u_s1__sp_valid(s1_sp_valid), .u_s1__sp_ready(s1_sp_ready), .u_s1__sp_data(s1_sp_data),
        .u_s1__mb_valid(s1_mb_valid), .u_s1__mb_ready(s1_mb_ready), .u_s1__mb_x(s1_mb_x),
        .u_s1__mb_y(s1_mb_y), .u_s1__mb_i16(s1_mb_i16), .u_s1__mb_i4modes(s1_mb_i4modes),
        .u_p__d_valid(p_d_valid), .u_p__d_ready(p_d_ready), .u_p__d_inter(p_d_inter),
        // S2
        .u_ip__rst(ip_rst), .u_ip__mb_valid(ip_mb_valid), .u_ip__mb_ready(ip_mb_ready),
        .u_ip__mb_x(ip_mb_x), .u_ip__mb_y(ip_mb_y), .u_ip__mb_i16(ip_mb_i16),
        .u_ip__mb_i4modes(ip_mb_i4modes),
        .u_ip__sp_valid(ip_sp_valid), .u_ip__sp_ready(ip_sp_ready), .u_ip__sp_data(ip_sp_data),
        .u_ip__mb_done(ip_mb_done),
        // S3
        .u_cb__mi_valid(cb_mi_valid), .u_cb__mi_ready(cb_mi_ready), .u_cb__r_valid(cb_r_valid),
        .u_mbw__rec_ready(mbw_rec_ready),
        .u_pk__nal_valid(pk_nal_valid), .u_pk__nal_last(pk_nal_last),
        // reference store
        .u_win__rd_req_valid(win_rd_req_valid), .u_wr__wr_req_valid(wr_wr_req_valid),
        .u_wr__wr_valid(wr_wr_valid));

    // ------------------------------------------------------------ shadow
    wire        go = start && !busy;
    wire        t_s1 = s1_mb_valid && s1_mb_ready;
    wire        t_p = p_d_valid && p_d_ready;
    wire        t_ip = ip_mb_valid && ip_mb_ready;
    wire        t_cb = cb_mi_valid && cb_mi_ready;
    wire        t_sp2 = ip_sp_valid && ip_sp_ready;
    wire        pop = s1_sp_valid && s1_sp_ready;
    wire        nal_x = nal_valid && nal_ready;

    reg         f_frm;                  // a frame is started and its done not yet seen
    reg  [13:0] f_nmb;
    reg  [23:0] f_wd;
    reg  [15:0] f_fdn;                  // S2 MBs done in this frame
    reg  [20:0] f_frx;                  // beats to S2 in this frame
    reg         f_nal;                  // last NAL word of the frame sent
    reg  [24:0] f_wdc;                  // watchdog shadow: unstalled cycles without progress
    // since the last pipeline reset (prst = u_ip__rst = u_s1__rst)
    reg  [15:0] f_tok;                  // beats to S2
    reg  [6:0]  f_spb;                  // beat in MB (S2 side)
    reg  [15:0] f_rxm;                  // MBs whose 96 beats S2 has
    reg  [15:0] f_rec;                  // records taken by S2
    reg  [15:0] f_dn;                   // mb_done pulses
    reg  [15:0] f_pq;                   // S1 rows taken: MB, row in MB
    reg  [4:0]  f_pj;

    wire        progress = (cb_r_valid && mbw_rec_ready) || ip_mb_done || t_sp2 || nal_x
                           || (rd_valid && rd_ready) || (wr_valid && wr_ready);
    wire        stalled = (nal_valid && !nal_ready) || (in_run && !pix_valid)
                          || (rd_req_valid && !rd_req_ready) || (wr_req_valid && !wr_req_ready)
                          || (wr_valid && !wr_ready);

    always @(posedge clk)
        if (rst) begin
            f_frm <= 1'b0;
        end else begin
            if (go) begin
                f_frm <= 1'b1;
                f_nmb <= mb_width * mb_height;
                f_wd <= wd_limit;
                f_fdn <= 16'd0;
                f_frx <= 21'd0;
                f_nal <= 1'b0;
                f_wdc <= 25'd0;
            end else if (f_frm) begin
                if (done) f_frm <= 1'b0;
                if (ip_mb_done) f_fdn <= f_fdn + 1'b1;
                if (t_sp2) f_frx <= f_frx + 1'b1;
                if (nal_x && nal_last) f_nal <= 1'b1;
                if (progress) f_wdc <= 25'd0;
                else if (!stalled && f_wdc != 25'h1ffffff) f_wdc <= f_wdc + 1'b1;
            end
        end
    always @(posedge clk)
        if (rst || ip_rst) begin
            f_tok <= 16'd0; f_spb <= 7'd0; f_rxm <= 16'd0; f_rec <= 16'd0; f_dn <= 16'd0;
            f_pq <= 16'd0; f_pj <= 5'd0;
        end else begin
            if (t_sp2) begin
                f_tok <= f_tok + 1'b1;
                f_spb <= (f_spb == 7'd95) ? 7'd0 : f_spb + 1'b1;
                if (f_spb == 7'd95) f_rxm <= f_rxm + 1'b1;
            end
            if (t_ip) f_rec <= f_rec + 1'b1;
            if (ip_mb_done) f_dn <= f_dn + 1'b1;
            if (pop) begin
                f_pj <= (f_pj == 5'd23) ? 5'd0 : f_pj + 1'b1;
                if (f_pj == 5'd23) f_pq <= f_pq + 1'b1;
            end
        end

    // expected S1 row: luma row j = beats 4j..4j+3; chroma row 16 + c =
    // {Cr 80 + 2c + 1, Cr 80 + 2c, Cb 64 + 2c + 1, Cb 64 + 2c} (beats of MB f_pq)
    wire [15:0] f_t = f_pq * 16'd96;
    wire [3:0]  f_c = f_pj[3:0];
    wire [15:0] e0 = f_pj < 5'd16 ? f_t + {f_pj, 2'd0}        : f_t + 16'd64 + {f_c, 1'b0};
    wire [15:0] e1 = f_pj < 5'd16 ? f_t + {f_pj, 2'd0} + 16'd1 : f_t + 16'd65 + {f_c, 1'b0};
    wire [15:0] e2 = f_pj < 5'd16 ? f_t + {f_pj, 2'd0} + 16'd2 : f_t + 16'd80 + {f_c, 1'b0};
    wire [15:0] e3 = f_pj < 5'd16 ? f_t + {f_pj, 2'd0} + 16'd3 : f_t + 16'd81 + {f_c, 1'b0};

`ifdef FORMAL
    reg f_past_valid = 1'b0;
    always @(posedge clk)
        f_past_valid <= 1'b1;
    always @(*)
        assume (rst == !f_past_valid);

    // ------------------------------------------------------------ environment
    always @(*) begin
        if (start) assume (mb_width != 7'd0 && mb_height != 7'd0);
        if (t_sp2) assume (pix_data == {16'd0, f_tok});
        if (ip_mb_done) assume (f_dn != f_rxm && f_dn != f_rec);
    end
    always @(posedge clk)
        if (f_past_valid && !$past(rst)) begin
            if ($past(pix_valid && !pix_ready))
                assume (pix_valid && $stable(pix_data) && $stable(pix_sof) && $stable(pix_eol));
            if (!$past(ip_rst)) begin
                if ($past(s1_mb_valid && !s1_mb_ready))
                    assume (s1_mb_valid && $stable(s1_mb_x) && $stable(s1_mb_y) && $stable(s1_mb_i16)
                            && $stable(s1_mb_i4modes));
                if ($past(p_d_valid && !p_d_ready))
                    assume (p_d_valid && $stable(p_d_inter));
                if ($past(ip_mb_ready && !ip_mb_valid)) assume (ip_mb_ready);
                if ($past(ip_sp_ready && !ip_sp_valid)) assume (ip_sp_ready);
                if ($past(cb_mi_ready && !cb_mi_valid)) assume (cb_mi_ready);
            end
        end

    // ------------------------------------------------------------ safety
    always @(*)
        if (f_past_valid && !rst) begin
            // record join
            assert (t_s1 == t_p && t_s1 == t_ip && t_s1 == t_cb);
            if (t_ip) assert (ip_mb_x == s1_mb_x && ip_mb_y == s1_mb_y && ip_mb_i4modes == s1_mb_i4modes
                              && ip_mb_i16 == (s1_mb_i16 && !p_d_inter));
            // pixel broadcast
            if (t_sp2) assert (pix_valid && pix_ready && in_run && ip_sp_data == pix_data);
            if (pix_valid && pix_ready && in_run) assert (t_sp2);
            assert (s1_rst == ip_rst);
`ifndef F_NO_DATA
            // S1 rows: the right beats, in order
            if (pop) assert (s1_sp_data == {16'd0, e3, 16'd0, e2, 16'd0, e1, 16'd0, e0});
`endif
            // frame
            if (done) assert (f_frm);
            if (f_frm && !done) assert (busy);
        end
    always @(posedge clk)
        if (f_past_valid && !$past(rst) && !rst) begin
            if (done) assert (!$past(done));
            if (!$past(ip_rst) && !ip_rst) begin
                if ($past(ip_mb_valid && !ip_mb_ready))
                    assert (ip_mb_valid && $stable(ip_mb_x) && $stable(ip_mb_y) && $stable(ip_mb_i4modes)
                            && $stable(ip_mb_i16));
                if ($past(ip_sp_valid && !ip_sp_ready))
                    assert (ip_sp_valid && $stable(ip_sp_data));
                if ($past(s1_sp_valid && !s1_sp_ready))
                    assert (s1_sp_valid && $stable(s1_sp_data));
            end
            // a frame that ends normally: W x H MBs in and done, NAL closed
            if (done && !st_dropped)
                assert ($past(f_fdn) == {2'd0, f_nmb} && $past(f_frx) == f_nmb * 21'd96 && $past(f_nal));
        end

    // ------------------------------------------------------------ bounded liveness (watchdog)
    always @(*)
        if (f_past_valid && !rst && f_frm && f_wd != 24'd0)
            assert (f_wdc <= {1'b0, f_wd} + 25'd1);

    // ------------------------------------------------------------ covers
    always @(posedge clk)
        if (f_past_valid && !rst) begin
            // S1 takes the second row of the first MB (FIFO path)
            cover (pop && f_pj == 5'd1 && f_pq == 16'd0);
            // a watchdog abort
            cover (done && err_watchdog);
            // a framing abort
            cover (done && err_framing);
`ifdef F_COVER_DEEP
            // a frame ends normally (one MB)
            cover (done && !st_dropped);
            // S1 takes the first chroma row of an MB
            cover (pop && f_pj == 5'd16);
`endif
        end
`endif
endmodule
`default_nettype wire
