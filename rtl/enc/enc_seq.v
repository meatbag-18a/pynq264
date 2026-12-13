// Frame sequencer of the mode A encoder, in the core clock (docs/encoder-interface.md,
// docs/frontend-interface.md). It takes one input frame at a time from the register block
// (enc_regs.v, FCLK0; a toggle handshake, the frame's fields held stable there), runs the
// core on it and pushes the frame's index entry:
//   - IDR decision: the first frame after a (soft) reset, f_idr (first frame after an
//     enable, a mode change or a dropped input frame), a FORCE_IDR request, the frame
//     after one with an error, and every IDR_INTERVAL frames since the last IDR of any
//     cause (0 = no periodic IDR). frame_num (0 for an IDR, else + 1 mod 16), idr_pic_id
//     (0, 1, ... per IDR since the reset), slice type P unless IDR, QP = NEXT's at the
//     start, reference / reconstruction buffers ping-pong (REF_BASE and REF_BASE + 4 MiB).
//   - per frame: feeder and NAL writer started with the core; at the core's `done` the
//     NAL writer closes the frame and the feeder is stopped (a dropped frame); when the
//     frame's NAL bytes, reconstruction writes and reads have all completed and the index
//     has room, the entry (9 words) is written into the index RAM and the write pointer
//     moves; then the frame is acknowledged to the register block (buffer release,
//     WR_PTR, counters).
//   - errors: `e_err` = the core dropped the frame (watchdog or framing), err_overflow, or
//     the NAL did not fit the ring; `e_axi` = an error response on any of the four AXI
//     channels during the frame. Either makes the next frame an IDR.
//   - soft reset (and after the hard reset): the core is held in reset, the feeder and
//     the two reference-store masters flush, the NAL writer stops issuing bursts; when all
//     four are idle the pointers and the sequencing state are cleared and the static
//     configuration (ring, buffers, IDR interval, watchdog) is taken over from the
//     register block. Four-phase handshake srst_req / srst_ack.
// A frame of 0 MBs in either direction, or larger than 120 x 68 MBs, is acknowledged
// without being coded (no entry; the next frame is an IDR).
`default_nettype none
module enc_seq (
    input  wire        clk,
    input  wire        rst,
    // ---- from the register block (FCLK0): synchronised here, or stable when used
    input  wire        x_srst_req,
    input  wire        x_f_req,         // toggle: a frame is in the slot
    input  wire [1:0]  x_f_buf,
    input  wire [32:0] x_f_pts,
    input  wire [7:0]  x_f_mbw,
    input  wire [7:0]  x_f_mbh,
    input  wire        x_f_idr,
    input  wire [7:0]  x_f_dropped,
    input  wire [31:12] x_ring_base,
    input  wire [31:0] x_ring_size,
    input  wire [31:23] x_ref_base,
    input  wire [31:12] x_in_base,
    input  wire [15:0] x_idr_interval,
    input  wire [23:0] x_wd_limit,
    input  wire [5:0]  x_idx_rgray,     // index read pointer, Gray
    // NEXT, already in this clock (enc_cdc_bus)
    input  wire [5:0]  qp_next,
    input  wire        force_tog,
    // ---- to the register block
    output reg         srst_ack,
    output reg         f_ack,           // toggle: the frame in the slot is finished
    output reg         ev_commit,       // with f_ack: an index entry was pushed
    output reg         ev_err,
    output reg         ev_axi,
    output reg  [31:0] wr_ptr,
    output reg         busy_lvl,
    output reg         axi_sticky,
    output reg         force_done,      // toggle: follows force_tog when an IDR starts
    output wire [5:0]  idx_wgray,
    // ---- index RAM write port
    output reg         iw_en,
    output reg  [8:0]  iw_addr,
    output reg  [31:0] iw_data,
    // ---- core
    output wire        core_rst,
    output reg         core_start,
    input  wire        core_busy,
    input  wire        core_done,
    output reg  [6:0]  mb_width,
    output reg  [6:0]  mb_height,
    output reg  [5:0]  qp,
    output reg         idr,
    output reg  [3:0]  frame_num,
    output reg  [15:0] idr_pic_id,
    output reg  [23:0] wd_limit,
    output wire [31:0] ref_base,
    output wire [31:0] rec_base,
    input  wire [31:0] st_bits,
    input  wire [31:0] st_cycles,
    input  wire [23:0] st_max_mb_cycles,
    input  wire [15:0] st_skip_count,
    input  wire [15:0] st_intra_count,
    input  wire        st_dropped,
    input  wire        err_overflow,
    // ---- feeder
    output reg         fd_start,
    output wire [31:0] fd_base,
    output reg         fd_abort,
    input  wire        fd_busy,
    input  wire        fd_err,
    // ---- reference-store masters
    output wire        flush,
    input  wire        rr_idle,
    input  wire        rr_err,
    input  wire        rw_idle,
    input  wire        rw_flushing,
    input  wire        rw_err,
    // ---- NAL writer
    output reg         nw_clr,
    input  wire        nw_axi_idle,
    output reg         nw_open,
    output reg         nw_close,
    input  wire        nw_f_done,
    input  wire [31:0] nw_f_start,
    input  wire [31:0] nw_f_len,
    input  wire        nw_f_axi_err,
    input  wire        nw_f_ovf,
    input  wire [31:0] nw_alloc,
    output reg  [31:12] ring_base,
    output reg  [31:0] ring_size
);
    localparam [3:0] S_RST = 4'd0, S_CLR = 4'd1, S_RSTW = 4'd2, S_IDLE = 4'd3, S_PREP = 4'd4,
                     S_START = 4'd5, S_RUN = 4'd6, S_FIN = 4'd7, S_IDX = 4'd8, S_ACK = 4'd9,
                     S_GAP = 4'd10;
    reg  [3:0]  st;
    reg  [3:0]  cnt, rc;
    reg         ackp;                   // S_GAP acknowledges the frame in the slot

    wire        srst_req, f_req;
    wire        force_s = force_tog;
    wire [5:0]  rgray;
    enc_sync #(.W(2)) sy (.clk(clk), .d({x_srst_req, x_f_req}), .q({srst_req, f_req}));
    enc_sync #(.W(6)) sg (.clk(clk), .d(x_idx_rgray), .q(rgray));
    reg  [5:0]  rbin, wptr;
    integer     i;
    always @(*)
        for (i = 0; i < 6; i = i + 1)
            rbin[i] = ^(rgray >> i);
    reg  [5:0]  rbin_q;
    reg         idx_room;
    assign idx_wgray = wptr ^ (wptr >> 1);

    // static configuration, taken over in S_CLR
    reg  [31:23] refb;
    reg  [31:12] inb;
    reg  [15:0] idr_int;

    // sequencing state
    reg         first, need_idr, pp;
    reg  [15:0] since, idr_cnt;
    reg  [3:0]  fn_prev;
    reg         e_err, e_axi;

    // the core keeps a reconstruction beat that is on the W channel up until it is taken
    assign core_rst = (st == S_RST && rw_flushing) || st == S_CLR || st == S_RSTW;
    assign flush    = st == S_RST;
    assign rec_base = {refb, pp, 22'd0};
    assign ref_base = {refb, ~pp, 22'd0};
    assign fd_base  = {inb + {8'd0, x_f_buf, 10'd0}, 12'd0};

    wire        per     = idr_int != 16'd0 && since >= idr_int;
    wire        want_idr = first || need_idr || x_f_idr || force_s != force_done || per;
    wire        bad_size = x_f_mbw == 8'd0 || x_f_mbw > 8'd120 || x_f_mbh == 8'd0 || x_f_mbh > 8'd68;
    wire        all_idle = !fd_busy && rr_idle && rw_idle && nw_axi_idle;
    wire [15:0] mbcyc   = |st_max_mb_cycles[23:16] ? 16'hffff : st_max_mb_cycles[15:0];
    wire [31:0] mask    = ring_size - 32'd1;

    always @(posedge clk) begin
        core_start <= 1'b0; fd_start <= 1'b0; fd_abort <= 1'b0;
        nw_clr <= 1'b0; nw_open <= 1'b0; nw_close <= 1'b0; iw_en <= 1'b0;
        rbin_q   <= rbin;
        idx_room <= (wptr - rbin_q) != 6'd32;
        rc       <= (rst || st != S_RST) ? 4'd0 : rc != 4'd15 ? rc + 4'd1 : rc;
        if (rst) begin
            st <= S_RST; cnt <= 4'd0; srst_ack <= 1'b0; f_ack <= 1'b0; busy_lvl <= 1'b0;
            axi_sticky <= 1'b0; force_done <= 1'b0; wptr <= 6'd0;
            ev_commit <= 1'b0; ev_err <= 1'b0; ev_axi <= 1'b0; ackp <= 1'b0;
        end else begin
            if (fd_err || rr_err || rw_err) begin
                e_axi      <= 1'b1;
                axi_sticky <= 1'b1;
            end
            case (st)
                // ---------------- reset: drain, clear, take the configuration
                S_RST: begin
                    busy_lvl <= 1'b0;
                    fd_abort <= rc == 4'd0;
`ifdef ENC_BUG_RST_NODRAIN
                    if (rc == 4'd15) st <= S_CLR;       // broken variant: no drain
`else
                    if (rc == 4'd15 && all_idle) st <= S_CLR;
`endif
                end
                S_CLR: begin
                    nw_clr    <= 1'b1;
                    ring_base <= x_ring_base;
                    ring_size <= x_ring_size;
                    refb      <= x_ref_base;
                    inb       <= x_in_base;
                    idr_int   <= x_idr_interval;
                    wd_limit  <= x_wd_limit;
                    wptr      <= 6'd0;
                    first <= 1'b1; need_idr <= 1'b0; pp <= 1'b0;
                    since <= 16'd0; idr_cnt <= 16'd0; fn_prev <= 4'd0;
                    axi_sticky <= 1'b0;
                    f_ack      <= f_req;
                    ackp       <= 1'b0;
                    ev_commit <= 1'b0; ev_err <= 1'b0; ev_axi <= 1'b0;
                    srst_ack   <= srst_req;
                    st <= S_RSTW;
                end
                S_RSTW: if (!srst_req) begin
                    srst_ack <= 1'b0;
                    cnt <= 4'd0;
                    st <= S_GAP;            // a few clocks with the core out of reset
                end
                // ---------------- frames
                S_IDLE: begin
                    cnt <= 4'd0;
                    if (srst_req) st <= S_RST;
                    else if (f_req != f_ack) st <= S_PREP;
                end
                S_PREP: begin
                    mb_width  <= x_f_mbw[6:0];
                    mb_height <= x_f_mbh[6:0];
`ifndef ENC_BUG_SEQ_QP
                    qp        <= qp_next;
`endif
                    idr       <= want_idr;
`ifdef ENC_BUG_SEQ_FN
                    frame_num <= fn_prev + 4'd1;        // broken variant
`else
                    frame_num <= want_idr ? 4'd0 : fn_prev + 4'd1;
`endif
                    idr_pic_id <= idr_cnt;
                    if (want_idr) force_done <= force_s;
                    e_err <= 1'b0; e_axi <= 1'b0;
                    if (bad_size) begin
                        need_idr  <= 1'b1;
                        ev_commit <= 1'b0; ev_err <= 1'b0; ev_axi <= 1'b0;
                        ackp <= 1'b1;
                        cnt <= 4'd0;
                        st <= S_GAP;
                    end else begin
                        busy_lvl <= 1'b1;
                        st <= S_START;
                    end
                end
                S_START: if (srst_req) st <= S_RST;
                else if (!core_busy && !fd_busy && !core_start) begin
                    core_start <= 1'b1;
                    fd_start   <= 1'b1;
                    nw_open    <= 1'b1;
                    st <= S_RUN;
                end
                S_RUN: if (srst_req) st <= S_RST;
                else if (core_done) begin
                    nw_close <= 1'b1;
                    fd_abort <= 1'b1;
                    st <= S_FIN;
                end
                S_FIN: if (srst_req) st <= S_RST;
`ifdef ENC_BUG_IDX_FULL
                else if (nw_f_done && !fd_busy && rr_idle && rw_idle && !nw_close) begin     // broken variant
`else
                else if (nw_f_done && !fd_busy && rr_idle && rw_idle && idx_room && !nw_close) begin
`endif
                    e_err <= st_dropped || err_overflow || nw_f_ovf;
                    if (nw_f_axi_err) begin
                        e_axi      <= 1'b1;
                        axi_sticky <= 1'b1;
                    end
                    cnt <= 4'd0;
                    st  <= S_IDX;
                end
                S_IDX: begin
                    iw_en   <= cnt <= 4'd8;
                    iw_addr <= {wptr[4:0], cnt + 4'd12};
                    case (cnt)
                        4'd0: iw_data <= nw_f_start & mask;
                        4'd1: iw_data <= nw_f_len;
                        4'd2: iw_data <= x_f_pts[31:0];
                        4'd3: iw_data <= {x_f_dropped, 4'd0, frame_num, 2'd0, qp, 4'd0, e_axi, e_err, idr,
                                          x_f_pts[32]};
                        4'd4: iw_data <= {16'd0, idr_pic_id};
                        4'd5: iw_data <= st_bits;
                        4'd6: iw_data <= st_cycles;
                        4'd7: iw_data <= {16'd0, mbcyc};
                        default: iw_data <= {st_skip_count, st_intra_count};
                    endcase
                    cnt <= cnt + 4'd1;
                    if (cnt == 4'd10) begin     // the last word is in the RAM
                        wptr <= wptr + 6'd1;
                        st   <= S_ACK;
                    end
                end
                S_ACK: begin
`ifdef ENC_BUG_SEQ_NOIDR
                    need_idr <= 1'b0;           // broken variant (sim/enc/broken.py)
`else
                    need_idr <= e_err || e_axi;
`endif
                    first    <= 1'b0;
                    fn_prev  <= frame_num;
`ifndef ENC_BUG_SEQ_PP                  // broken variant: no ping-pong
                    pp       <= ~pp;
`endif
                    if (idr) begin
                        since   <= 16'd1;
                        idr_cnt <= idr_cnt + 16'd1;
                    end else if (since != 16'hffff)
                        since <= since + 16'd1;
`ifdef ENC_BUG_SEQ_QP
                    qp        <= qp_next;       // broken variant: QP taken at the previous frame's end
`endif
                    ev_commit <= 1'b1;
                    ev_err    <= e_err;
                    ev_axi    <= e_axi;
                    ackp      <= 1'b1;
                    cnt <= 4'd0;
                    st  <= S_GAP;
                end
                // the event fields are stable for two clocks before the toggle and at
                // least six after it (and until the next frame's S_ACK)
                S_GAP: begin
                    cnt <= cnt + 4'd1;
                    if (cnt == 4'd2) begin
                        if (ackp) f_ack <= ~f_ack;
                        ackp     <= 1'b0;
                        busy_lvl <= 1'b0;
                    end
                    if (cnt == 4'd9) st <= S_IDLE;
                end
                default: st <= S_RST;
            endcase
        end
    end
    // WR_PTR: one synchronous clear (hard reset or S_CLR), so it maps onto the reset pins
    always @(posedge clk)
        if (rst || st == S_CLR) wr_ptr <= 32'd0;
        else if (st == S_ACK) wr_ptr <= nw_alloc;
endmodule
`default_nettype wire
