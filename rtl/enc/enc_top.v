// Encoder half of the mode A capture front end (docs/frontend-interface.md): the H.264
// core with everything between it, DDR and the PS:
//   enc_regs    registers on M_AXI_GP0 (0x43C10000, docs/encoder-interface.md), the frame
//               slot towards the video half, FCLK0 (`aclk`)
//   enc_seq     frame sequencer, index writer, soft reset (core clock `clk`)
//   enc_feeder  input frame (MB-tiled in DDR) -> the core's pixel input
//   enc_axird   the core's reference refill channel -> AXI reads
//   enc_axiwr   the core's reconstruction channel -> AXI writes
//   enc_nalwr   the core's NAL stream -> the DDR ring
//   enc_idxram  index entries (written in clk, read in aclk)
//   h264_core   rtl/h264 (default parameters)
//
// AXI masters (AXI3, 64-bit, all in `clk`; S_AXI_HP ports have their own clock inputs):
//   ref_ar* / ref_r*   reference refill reads     S_AXI_HP2 read channels
//   nal_aw* / w / b    NAL ring writes            S_AXI_HP2 write channels
//   in_ar*  / in_r*    input-frame reads          S_AXI_HP3 read channels
//   rec_aw* / w / b    reconstruction writes      S_AXI_HP3 write channels
// Every stream has its own channel set: no arbitration and no AXI IDs (all 0). AxSIZE = 8
// bytes, AxBURST = INCR and full write strobes are fixed in the PS7 wrapper, except
// rec_wstrb (0 while a soft reset completes an open burst). AxCACHE / AxPROT of all of
// them, and of the video half's writer, are `axi_cache` / `axi_prot` from CTRL (quasi-
// static, written while disabled).
//
// `rst` (core clock, synchronous) is the hard reset from the clock's lock; it must not be
// used while AXI bursts are open (the soft reset drains them: enc_seq.v).
`default_nettype none
module enc_top (
    // ---- FCLK0 domain
    input  wire        aclk,
    input  wire        aresetn,
    input  wire [11:0] awid,   input  wire [31:0] awaddr, input  wire [3:0] awlen,
    input  wire        awvalid, output wire       awready,
    input  wire [31:0] wdata,  input  wire [3:0]  wstrb,  input  wire       wlast,
    input  wire        wvalid,  output wire       wready,
    output wire [11:0] bid,    output wire [1:0]  bresp,  output wire       bvalid,
    input  wire        bready,
    input  wire [11:0] arid,   input  wire [31:0] araddr, input  wire [3:0] arlen,
    input  wire        arvalid, output wire       arready,
    output wire [11:0] rid,    output wire [31:0] rdata,  output wire [1:0] rresp,
    output wire        rlast,  output wire        rvalid, input  wire       rready,
    output wire        irq,             // level: index not empty (IRQF2P[1])
    input  wire [32:0] pts_now,         // 90 kHz PTS in aclk (pts_sync)
    input  wire [12:0] src_w,           // displayed size (vid_mode h_active / v_active; slow
    input  wire [11:0] src_h,           // levels from the pixel clock)
    // video half (docs/frontend-interface.md), aclk
    output wire        fe_enable,
    output wire [31:0] fe_cfg,
    output wire [31:0] in_base,
    output wire [3:0]  axi_cache,
    output wire [2:0]  axi_prot,
    output wire        rel_valid,
    output wire [1:0]  rel_buf,
    input  wire        frm_valid,
    output wire        frm_ready,
    input  wire [1:0]  frm_buf,
    input  wire [32:0] frm_pts,
    input  wire [7:0]  frm_mbw,
    input  wire [7:0]  frm_mbh,
    input  wire [7:0]  frm_flags,
    input  wire        drop_pulse,
    input  wire [3:0]  fe_err,
    // ---- core clock domain
    input  wire        clk,
    input  wire        rst,
    // reference refill reads
    output wire [31:0] ref_araddr, output wire [3:0] ref_arlen, output wire ref_arvalid,
    input  wire        ref_arready,
    input  wire [63:0] ref_rdata,  input  wire [1:0] ref_rresp, input  wire ref_rlast,
    input  wire        ref_rvalid, output wire       ref_rready,
    // NAL ring writes
    output wire [31:0] nal_awaddr, output wire [3:0] nal_awlen, output wire nal_awvalid,
    input  wire        nal_awready,
    output wire [63:0] nal_wdata,  output wire       nal_wlast, output wire nal_wvalid,
    input  wire        nal_wready,
    input  wire [1:0]  nal_bresp,  input  wire       nal_bvalid, output wire nal_bready,
    // input-frame reads
    output wire [31:0] in_araddr,  output wire [3:0] in_arlen,  output wire in_arvalid,
    input  wire        in_arready,
    input  wire [63:0] in_rdata,   input  wire [1:0] in_rresp,  input  wire in_rlast,
    input  wire        in_rvalid,  output wire       in_rready,
    // reconstruction writes
    output wire [31:0] rec_awaddr, output wire [3:0] rec_awlen, output wire rec_awvalid,
    input  wire        rec_awready,
    output wire [63:0] rec_wdata,  output wire [7:0] rec_wstrb, output wire rec_wlast,
    output wire        rec_wvalid, input  wire       rec_wready,
    input  wire [1:0]  rec_bresp,  input  wire       rec_bvalid, output wire rec_bready,
    // simulation: the core's protocol-checker error count (0 when built without SIM)
    output wire [31:0] sim_n_err
);
    // ---------------------------------------------------------------- crossings
    // the hard reset registered once here (timing: the core clock's reset synchroniser sits in
    // the top, unlabelled, and floorplanning put it in the capture rectangle; cp31 E8's routed
    // limit went from it through LUTs to S1. Now its only load is this register, and every
    // block below sees the same reset one clock later)
    reg         rst_q = 1'b1;
    always @(posedge clk) rst_q <= rst;
    wire        x_srst_req, x_f_req, x_f_idr, x_srst_ack, x_f_ack, x_ev_commit, x_ev_err, x_ev_axi;
    wire        x_busy, x_ring_wait, x_axi_sticky, x_force_done;
    wire [1:0]  x_f_buf;
    wire [32:0] x_f_pts;
    wire [7:0]  x_f_mbw, x_f_mbh, x_f_dropped;
    wire [31:12] x_ring_base, x_in_base;
    wire [31:0] x_ring_size, x_wr_ptr;
    wire [31:23] x_ref_base;
    wire [15:0] x_idr_interval;
    wire [23:0] x_wd_limit;
    wire [5:0]  x_idx_rgray, x_idx_wgray;
    wire [35:0] nx_d, nx_q;
    wire [8:0]  ir_addr, iw_addr;
    wire [31:0] ir_data, iw_data;
    wire        iw_en;
    wire        nw_clr;

    enc_regs regs (.aclk(aclk), .aresetn(aresetn),
        .awid(awid), .awaddr(awaddr), .awlen(awlen), .awvalid(awvalid), .awready(awready),
        .wdata(wdata), .wstrb(wstrb), .wlast(wlast), .wvalid(wvalid), .wready(wready),
        .bid(bid), .bresp(bresp), .bvalid(bvalid), .bready(bready),
        .arid(arid), .araddr(araddr), .arlen(arlen), .arvalid(arvalid), .arready(arready),
        .rid(rid), .rdata(rdata), .rresp(rresp), .rlast(rlast), .rvalid(rvalid), .rready(rready),
        .irq(irq), .pts_now(pts_now), .src_w(src_w), .src_h(src_h),
        .fe_enable(fe_enable), .fe_cfg(fe_cfg), .in_base(in_base), .axi_cache(axi_cache),
        .axi_prot(axi_prot), .rel_valid(rel_valid), .rel_buf(rel_buf), .frm_valid(frm_valid),
        .frm_ready(frm_ready), .frm_buf(frm_buf), .frm_pts(frm_pts), .frm_mbw(frm_mbw),
        .frm_mbh(frm_mbh), .frm_flags(frm_flags), .drop_pulse(drop_pulse), .fe_err(fe_err),
        .x_srst_req(x_srst_req), .x_f_req(x_f_req), .x_f_buf(x_f_buf), .x_f_pts(x_f_pts),
        .x_f_mbw(x_f_mbw), .x_f_mbh(x_f_mbh), .x_f_idr(x_f_idr), .x_f_dropped(x_f_dropped),
        .x_ring_base(x_ring_base), .x_ring_size(x_ring_size), .x_ref_base(x_ref_base),
        .x_in_base(x_in_base), .x_idr_interval(x_idr_interval), .x_wd_limit(x_wd_limit),
        .x_idx_rgray(x_idx_rgray), .nx_d(nx_d),
        .x_srst_ack(x_srst_ack), .x_f_ack(x_f_ack), .x_ev_commit(x_ev_commit), .x_ev_err(x_ev_err),
        .x_ev_axi(x_ev_axi), .x_wr_ptr(x_wr_ptr), .x_busy(x_busy), .x_ring_wait(x_ring_wait),
        .x_axi_sticky(x_axi_sticky), .x_force_done(x_force_done), .x_idx_wgray(x_idx_wgray),
        .ir_addr(ir_addr), .ir_data(ir_data));

    // NEXT (QP, FORCE_IDR request) and RD_PTR into the core clock
    // (not reset: RD_PTR returns to 0 by the register block clearing it at the soft reset)
    enc_cdc_bus #(.W(36), .RST({29'd0, 1'b0, 6'd26})) nxb (.sclk(aclk), .d(nx_d), .dclk(clk), .q(nx_q));
    wire [31:0] rd_ptr_c = {nx_q[35:7], 3'd0};

    enc_idxram idx (.wclk(clk), .we(iw_en), .waddr(iw_addr), .wdata(iw_data),
        .rclk(aclk), .raddr(ir_addr), .rdata(ir_data));

    // ---------------------------------------------------------------- core and sequencer
    wire        core_rst, core_start, core_busy, core_done, c_idr, st_dropped, err_overflow;
    wire [6:0]  mb_width, mb_height;
    wire [5:0]  c_qp;
    wire [3:0]  frame_num;
    wire [15:0] idr_pic_id, st_skip_count, st_intra_count;
    wire [23:0] wd_limit, st_max_mb_cycles;
    wire [31:0] ref_base, rec_base, st_bits, st_cycles;
    wire        fd_start, fd_abort, fd_busy, fd_err, flush, rr_idle, rr_err, rw_idle, rw_err, rw_flushing;
    wire [31:0] fd_base;
    wire        nw_axi_idle, nw_open, nw_close, nw_f_done, nw_f_axi_err, nw_f_ovf;
    wire [31:0] nw_f_start, nw_f_len, nw_alloc, ring_size;
    wire [31:12] ring_base;

    enc_seq seq (.clk(clk), .rst(rst_q),
        .x_srst_req(x_srst_req), .x_f_req(x_f_req), .x_f_buf(x_f_buf), .x_f_pts(x_f_pts),
        .x_f_mbw(x_f_mbw), .x_f_mbh(x_f_mbh), .x_f_idr(x_f_idr), .x_f_dropped(x_f_dropped),
        .x_ring_base(x_ring_base), .x_ring_size(x_ring_size), .x_ref_base(x_ref_base),
        .x_in_base(x_in_base), .x_idr_interval(x_idr_interval), .x_wd_limit(x_wd_limit),
        .x_idx_rgray(x_idx_rgray), .qp_next(nx_q[5:0]), .force_tog(nx_q[6]),
        .srst_ack(x_srst_ack), .f_ack(x_f_ack), .ev_commit(x_ev_commit), .ev_err(x_ev_err),
        .ev_axi(x_ev_axi), .wr_ptr(x_wr_ptr), .busy_lvl(x_busy), .axi_sticky(x_axi_sticky),
        .force_done(x_force_done), .idx_wgray(x_idx_wgray),
        .iw_en(iw_en), .iw_addr(iw_addr), .iw_data(iw_data),
        .core_rst(core_rst), .core_start(core_start), .core_busy(core_busy), .core_done(core_done),
        .mb_width(mb_width), .mb_height(mb_height), .qp(c_qp), .idr(c_idr), .frame_num(frame_num),
        .idr_pic_id(idr_pic_id), .wd_limit(wd_limit), .ref_base(ref_base), .rec_base(rec_base),
        .st_bits(st_bits), .st_cycles(st_cycles), .st_max_mb_cycles(st_max_mb_cycles),
        .st_skip_count(st_skip_count), .st_intra_count(st_intra_count), .st_dropped(st_dropped),
        .err_overflow(err_overflow),
        .fd_start(fd_start), .fd_base(fd_base), .fd_abort(fd_abort), .fd_busy(fd_busy), .fd_err(fd_err),
        .flush(flush), .rr_idle(rr_idle), .rr_err(rr_err), .rw_idle(rw_idle), .rw_flushing(rw_flushing), .rw_err(rw_err),
        .nw_clr(nw_clr), .nw_axi_idle(nw_axi_idle), .nw_open(nw_open), .nw_close(nw_close),
        .nw_f_done(nw_f_done), .nw_f_start(nw_f_start), .nw_f_len(nw_f_len),
        .nw_f_axi_err(nw_f_axi_err), .nw_f_ovf(nw_f_ovf), .nw_alloc(nw_alloc),
        .ring_base(ring_base), .ring_size(ring_size));

    wire        pix_valid, pix_ready, pix_sof, pix_eol;
    wire [31:0] pix_data, nal_data;
    wire        nal_valid, nal_ready, nal_last;
    wire [3:0]  nal_keep;
    wire        rd_req_valid, rd_req_ready, rd_valid, rd_ready, rd_last;
    wire [31:0] rd_req_addr, wr_req_addr;
    wire [5:0]  rd_req_len, wr_req_len;
    wire [63:0] rd_data, wr_data;
    wire        wr_req_valid, wr_req_ready, wr_valid, wr_ready, wr_last;

    h264_core core (.clk(clk), .rst(rst_q || core_rst),
        .start(core_start), .busy(core_busy), .done(core_done),
        .mb_width(mb_width), .mb_height(mb_height), .qp(c_qp), .slice_type(!c_idr), .idr(c_idr),
        .frame_num(frame_num), .idr_pic_id(idr_pic_id), .wd_limit(wd_limit),
        .ref_base(ref_base), .rec_base(rec_base),
        .st_bits(st_bits), .st_mb_count(), .st_skip_count(st_skip_count),
        .st_intra_count(st_intra_count), .st_cycles(st_cycles), .st_max_mb_cycles(st_max_mb_cycles),
        .st_dropped(st_dropped), .err_framing(), .err_watchdog(), .err_overflow(err_overflow),
        .err_unsupported(),
        .pix_valid(pix_valid), .pix_ready(pix_ready), .pix_data(pix_data), .pix_sof(pix_sof),
        .pix_eol(pix_eol),
        .nal_valid(nal_valid), .nal_ready(nal_ready), .nal_data(nal_data), .nal_keep(nal_keep),
        .nal_last(nal_last),
        .rd_req_valid(rd_req_valid), .rd_req_ready(rd_req_ready), .rd_req_addr(rd_req_addr),
        .rd_req_len(rd_req_len), .rd_valid(rd_valid), .rd_ready(rd_ready), .rd_data(rd_data),
        .rd_last(rd_last),
        .wr_req_valid(wr_req_valid), .wr_req_ready(wr_req_ready), .wr_req_addr(wr_req_addr),
        .wr_req_len(wr_req_len), .wr_valid(wr_valid), .wr_ready(wr_ready), .wr_data(wr_data),
        .wr_last(wr_last),
        .rec_valid(), .rec_data(), .rec_blk(), .rec_mbx(), .rec_mby(),
        .sim_n_err(sim_n_err));

    // ---------------------------------------------------------------- DDR side
    enc_feeder feeder (.clk(clk), .rst(rst_q), .start(fd_start), .base(fd_base), .mbw(mb_width),
        .mbh(mb_height), .abort(fd_abort), .busy(fd_busy), .err(fd_err),
        .pix_valid(pix_valid), .pix_ready(pix_ready), .pix_data(pix_data), .pix_sof(pix_sof),
        .pix_eol(pix_eol),
        .araddr(in_araddr), .arlen(in_arlen), .arvalid(in_arvalid), .arready(in_arready),
        .rdata(in_rdata), .rresp(in_rresp), .rlast(in_rlast), .rvalid(in_rvalid), .rready(in_rready));

    enc_axird refrd (.clk(clk), .rst(rst_q), .flush(flush), .idle(rr_idle), .err(rr_err),
        .req_valid(rd_req_valid), .req_ready(rd_req_ready), .req_addr(rd_req_addr), .req_len(rd_req_len),
        .dat_valid(rd_valid), .dat_ready(rd_ready), .dat_data(rd_data), .dat_last(rd_last),
        .araddr(ref_araddr), .arlen(ref_arlen), .arvalid(ref_arvalid), .arready(ref_arready),
        .rdata(ref_rdata), .rresp(ref_rresp), .rlast(ref_rlast), .rvalid(ref_rvalid), .rready(ref_rready));

    enc_axiwr recwr (.clk(clk), .rst(rst_q), .flush(flush), .idle(rw_idle), .flushing(rw_flushing),
        .err(rw_err),
        .req_valid(wr_req_valid), .req_ready(wr_req_ready), .req_addr(wr_req_addr), .req_len(wr_req_len),
        .dat_valid(wr_valid), .dat_ready(wr_ready), .dat_data(wr_data),
        .awaddr(rec_awaddr), .awlen(rec_awlen), .awvalid(rec_awvalid), .awready(rec_awready),
        .wdata(rec_wdata), .wstrb(rec_wstrb), .wlast(rec_wlast), .wvalid(rec_wvalid), .wready(rec_wready),
        .bresp(rec_bresp), .bvalid(rec_bvalid), .bready(rec_bready));

    enc_nalwr nalwr (.clk(clk), .clr(nw_clr || rst_q), .stop(flush), .axi_idle(nw_axi_idle),
        .ring_base(ring_base), .ring_size(ring_size), .rd_ptr(rd_ptr_c),
        .open(nw_open), .close(nw_close), .f_done(nw_f_done), .f_start(nw_f_start), .f_len(nw_f_len),
        .f_axi_err(nw_f_axi_err), .f_ovf(nw_f_ovf), .ring_wait(x_ring_wait), .alloc(nw_alloc),
        .nal_valid(nal_valid), .nal_ready(nal_ready), .nal_data(nal_data), .nal_keep(nal_keep),
        .nal_last(nal_last),
        .awaddr(nal_awaddr), .awlen(nal_awlen), .awvalid(nal_awvalid), .awready(nal_awready),
        .wdata(nal_wdata), .wlast(nal_wlast), .wvalid(nal_wvalid), .wready(nal_wready),
        .bresp(nal_bresp), .bvalid(nal_bvalid), .bready(nal_bready));
endmodule
`default_nettype wire
