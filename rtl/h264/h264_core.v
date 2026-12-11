// h264_core: top level of the new mode A H.264 core, intra-only version
// (Phase 6b R4 preparation; docs/h264-core.md sections 1, 2, 4, 5, 8).
// R4: built and conformance-tested (see docs/phases/06b-results.md, R4).
//
// Glue only; all work is in the blocks:
//   S1  s1_intra (+ s1_sad64)        intra analysis / mode decision
//   S2  s2_ipred -> s2_xform          prediction, transform loop, recon
//   S2->S3 h264_coefbuf               coefficient buffer + MB-record FIFO
//   S3  h264_slicehdr, h264_mbwriter, h264_coef_feed, h264_cavlc,
//       h264_pack_arb, h264_packer    bitstream, NAL out
//
// Every frame is coded as an I slice (IDR or not, as `idr` says); P slices
// are not supported by this core: `slice_type` = P sets err_unsupported and
// the frame is still coded as I.
//
// ---------------------------------------------------------------- buffering
// Pixel input (spec 4.1): 96 beats of 4 samples per MB (64 luma, 16 Cb,
// 16 Cr), MB order. Every beat goes to S1 and S2 in the same cycle (it is
// accepted only when both can take it):
//   * S2: s2_ipred's own 4-MB source buffer (LUT-RAM, slot released when
//     the MB has issued all its blocks). This is the spec's "MB input
//     buffer"; the core adds none.
//   * S1: a small adapter here (s1a_*) packs the beats into s1_intra's 24
//     x 128-bit rows: luma 4 beats -> 1 row; the 8 Cb rows are held
//     (8 x 64 bit) until the matching Cr row arrives, then {Cr, Cb} go out
//     as one chroma row, through a 32-row FIFO (s1f, LUT-RAM): s1_intra
//     takes rows only in its LOAD phase, and the FIFO lets the next MB
//     arrive while S1 analyses the current one.
// Deadlock-free: S1 loads MB n only after S2 took record n - 1 (S1 is
// MB-serial), and S2 holds at most 3 records (2 issuing contexts + 1 in
// setup) whose sources it already has, plus MB n arriving = 4 slots; S2
// frees source slots without needing anything from the input or from S1
// beyond records it can always get. The S1 FIFO only lets the input run
// further ahead, still bounded by S2's 4 slots. No block of an older MB
// waits for a newer one.
//
// MB record S1 -> S2 is also pushed into h264_coefbuf's record FIFO (the
// transfer waits for room there). S2's levels (co_*) go into the
// coefficient buffer by block index (4 slots, D5); h264_coefbuf completes
// each record with CBP and TotalCoeff and hands it to h264_mbwriter in MB
// order. h264_coef_feed reads the buffer (RD_LAT 2) and releases the slot.
//
// Context store (spec 2, "neighbour context store", pixel part): 512 x 64
// bit, address {mbx, word} (word 0/1 luma x 0..7 / 8..15 of the bottom
// reconstructed row, 2 Cb, 3 Cr), written by s2_ipred (byte enables), read
// by s2_ipred (MB setup) and by s1_intra (its top row; R3's second read
// port). Built as two copies with one write port each (both written by
// S2), one per reader: no read arbitration, each read 2 cycles (BRAM +
// output register, CX_LAT = 2). Ownership: S1 reads column x of row y - 1
// only after s2_mbdone has counted that MB, and S2 overwrites the column
// only with MB (x, y), which comes after S1's decision for it, so a read
// never meets a write to the same word.
// The other context parts live in the blocks: S1's mode context (s1_intra),
// S2's edge registers (s2_ipred), S3's row-above TotalCoeff/modes
// (h264_mbwriter).
//
// ---------------------------------------------------------------- control
// Per frame (spec 4.4): the fields are sampled when `start` is accepted
// (start && !busy). busy stays high until `done` (one-cycle pulse: the last
// NAL word has been accepted AND S2 has reconstructed every MB of the
// frame, so rec_* is complete too). Status is valid from `done` until the
// next start. Frames do not overlap in v1 (the pipeline drains at each
// frame end, ~1-3k cycles; spec 3.6 models 2,000).
//
// Errors (sticky for the frame, cleared at start):
//   err_framing    pix_sof / pix_eol disagree with the core's MB count, or
//                  a beat other than sof arrived first;
//   err_watchdog   wd_limit (!= 0) cycles without progress (an MB record
//                  into S3, an MB finished by S2, a pixel beat or a NAL
//                  word), not counting cycles stalled on nal_ready or on
//                  pix_valid;
//   err_overflow   an impossible internal condition (h264_coefbuf);
//   err_unsupported slice_type P.
// err_framing and err_watchdog abort the frame: the pipeline (not the
// control/status registers) is reset for one cycle, `done` pulses with
// `dropped` = 1, the NAL of that frame is left unterminated (the consumer
// discards it), and the input drops beats up to the next pix_sof. The next
// frame must be an IDR (the reference/context state is gone); the core
// does not enforce it.
//
// ---------------------------------------------------------------- not here yet
// Reference store interface (spec 4.2: ref_base / rec_base, burst
// channels): intra only, so recon leaves on rec_* (s2_ipred's recon port:
// one 4x4 block per beat with its MB position) for the bench / a later
// tiler; lambda_sel / me_ref_pts: S1 has no such inputs yet. NAL output
// FIFO (8 KB): only the packer's 4-word FIFO for now.
`timescale 1ps / 1ps
module h264_core #(
    parameter CX_LAT = 2            // context store read latency (fixed: BRAM + output register)
) (
    input              clk,
    input              rst,
    // ---- per-frame control (spec 4.4), sampled at start && !busy
    input              start,
    output             busy,
    output reg         done,
    input      [6:0]   mb_width,
    input      [6:0]   mb_height,
    input      [5:0]   qp,
    input              slice_type,  // 0 I, 1 P (unsupported here)
    input              idr,
    input      [3:0]   frame_num,
    input      [15:0]  idr_pic_id,
    input      [23:0]  wd_limit,    // 0: watchdog off
    // ---- status (valid after done)
    output reg [31:0]  st_bits,
    output reg [15:0]  st_mb_count,
    output reg [15:0]  st_skip_count,
    output reg [15:0]  st_intra_count,
    output reg [31:0]  st_cycles,
    output reg [23:0]  st_max_mb_cycles,   // max cycles between consecutive MB records into S3
    output reg         st_dropped,
    output reg         err_framing,
    output reg         err_watchdog,
    output reg         err_overflow,
    output reg         err_unsupported,
    // ---- pixel input (spec 4.1)
    input              pix_valid,
    output             pix_ready,
    input      [31:0]  pix_data,
    input              pix_sof,
    input              pix_eol,
    // ---- NAL out (spec 4.3)
    output             nal_valid,
    input              nal_ready,
    output     [31:0]  nal_data,
    output     [3:0]   nal_keep,
    output             nal_last,
    // ---- reconstruction (s2_ipred rec_*; reference-store stand-in)
    output             rec_valid,
    input              rec_ready,
    output     [127:0] rec_data,    // sample (x, y) of the 4x4 block at [8(x + 4y) +: 8]
    output     [4:0]   rec_blk,     // 0-15 luma4x4BlkIdx, 16-19 Cb, 20-23 Cr chroma4x4BlkIdx
    output     [6:0]   rec_mbx,
    output     [6:0]   rec_mby,
    // ---- simulation: protocol-checker errors (0 when built without SIM)
    output     [31:0]  sim_n_err
);
    // ================================================================ frame control
    reg         f_busy;             // start accepted, done not yet
    reg  [6:0]  r_w, r_h;
    reg  [5:0]  r_qp;
    reg         r_idr;
    reg  [3:0]  r_fn;
    reg  [15:0] r_id;
    reg  [23:0] r_wd;
    reg  [13:0] r_nmb;              // MBs in the frame
    reg         frm_pend;           // s1_intra frame command not yet taken
    reg         prst_r;             // pipeline abort (one cycle)
    wire        prst = rst || prst_r;

    wire        s1_frm_ready, mbw_busy, sh_busy;
    assign busy = f_busy || frm_pend || !s1_frm_ready || mbw_busy || sh_busy;
    wire        go = start && !busy;

    // ================================================================ pixel input, framing
    localparam [1:0] I_IDLE = 2'd0, I_SYNC = 2'd1, I_RUN = 2'd2;
    reg  [1:0]  ist;
    reg         resync;             // SYNC after an abort: dropped beats are expected
    reg  [6:0]  bt, bx, by;         // beat in MB, MB position
    wire        s2_sp_ready, s1a_ok;
    wire        in_run = ist == I_RUN;
    wire        sync_drop = ist == I_SYNC && pix_valid && !pix_sof;
    assign pix_ready = in_run ? (s2_sp_ready && s1a_ok) : sync_drop;
    wire        pix_acc = in_run && pix_valid && pix_ready;
    wire        last_x = bx == r_w - 1'b1, last_y = by == r_h - 1'b1;
    wire        beat_last = bt == 7'd95;
    wire        sof_exp = bt == 7'd0 && bx == 7'd0 && by == 7'd0;
    wire        eol_exp = beat_last && last_x;
    wire        frame_err = (pix_acc && (pix_sof != sof_exp || pix_eol != eol_exp))
                            || (sync_drop && !resync && f_busy);
    always @(posedge clk) begin
        if (rst) begin
            ist <= I_IDLE;
            resync <= 1'b0;
        end else if (prst_r) begin
            ist <= I_SYNC;              // drop the rest of the aborted frame
            resync <= 1'b1;
        end else begin
            if (go) ist <= I_SYNC;
            if (ist == I_SYNC && pix_valid && pix_sof) begin
                resync <= 1'b0;
                if (f_busy) ist <= I_RUN;
            end
            if (pix_acc && beat_last && last_x && last_y) ist <= I_IDLE;
        end
        if (go || ist != I_RUN) begin
            bt <= 7'd0; bx <= 7'd0; by <= 7'd0;
        end else if (pix_acc) begin
            bt <= beat_last ? 7'd0 : bt + 1'b1;
            if (beat_last) begin
                bx <= last_x ? 7'd0 : bx + 1'b1;
                if (last_x) by <= by + 1'b1;
            end
        end
    end

    // ---------------------------------------------------------------- S1 row adapter
    // beats 0..63 luma (row bt/4, part bt%4), 64..79 Cb (row (bt-64)/2),
    // 80..95 Cr; bt[3:0] is the beat within the Cb / Cr group. Finished rows
    // go into a 32-row FIFO (LUT-RAM; more than one MB of 24 rows), so the
    // input keeps flowing while S1 analyses the previous MB, and S1's LOAD
    // takes its 24 rows at one per cycle instead of at the input rate of one
    // row per 4 beats (R4: S1 period ~90 instead of ~96 + 66 cycles/MB).
    reg  [95:0] s1a_lw;
    reg  [31:0] s1a_cbl [0:7], s1a_cbh [0:7];
    reg  [31:0] s1a_crl;
    reg  [127:0] s1f [0:31];
    reg  [5:0]  s1f_wp, s1f_rp;
    wire        s1_sp_ready;
    wire        b_luma = bt < 7'd64, b_cb = !b_luma && bt < 7'd80;
    wire        s1a_fin = b_luma ? (bt[1:0] == 2'd3) : (!b_cb && bt[0]);
    wire [127:0] s1a_row = b_luma ? {pix_data, s1a_lw}
                                  : {pix_data, s1a_crl, s1a_cbh[bt[3:1]], s1a_cbl[bt[3:1]]};
    wire        s1a_v = s1f_wp != s1f_rp;
    wire [127:0] s1a_data = s1f[s1f_rp[4:0]];
    // once high, stays high until a beat is accepted (only S1 reads change
    // it otherwise, and those make room), so s2_sp_valid never drops early
    assign s1a_ok = !s1a_fin || (s1f_wp - s1f_rp) != 6'd32;
    always @(posedge clk) begin
        if (prst) begin
            s1f_wp <= 6'd0;
            s1f_rp <= 6'd0;
        end else begin
            if (pix_acc && s1a_fin) s1f_wp <= s1f_wp + 1'b1;
            if (s1a_v && s1_sp_ready) s1f_rp <= s1f_rp + 1'b1;
        end
        if (pix_acc && s1a_fin) s1f[s1f_wp[4:0]] <= s1a_row;
        if (pix_acc) begin
            if (b_luma)
                case (bt[1:0])
                    2'd0: s1a_lw[31:0] <= pix_data;
                    2'd1: s1a_lw[63:32] <= pix_data;
                    2'd2: s1a_lw[95:64] <= pix_data;
                    default: ;
                endcase
            else if (b_cb) begin
                if (bt[0]) s1a_cbh[bt[3:1]] <= pix_data;
                else s1a_cbl[bt[3:1]] <= pix_data;
            end else if (!bt[0])
                s1a_crl <= pix_data;
        end
    end

    // ================================================================ context store (2 copies)
    wire        cxr1_en, cxr2_en, cxw_en;
    wire [8:0]  cxr1_addr, cxr2_addr, cxw_addr;
    wire [7:0]  cxw_be;
    wire [63:0] cxw_data;
    reg  [63:0] cx1 [0:511], cx2 [0:511];
    reg  [63:0] cx1_q0, cx1_q1, cx2_q0, cx2_q1;
    integer     ci;
    // BRAM init (bitstream): defined contents before the first frame. Later
    // frames start on the previous frame's last row; S1 / S2 never use the
    // top row of MB row 0 (availability), which the multi-frame benches check.
    initial
        for (ci = 0; ci < 512; ci = ci + 1) begin
            cx1[ci] = 64'd0;
            cx2[ci] = 64'd0;
        end
    always @(posedge clk) begin
        if (cxw_en)
            for (ci = 0; ci < 8; ci = ci + 1)
                if (cxw_be[ci]) begin
                    cx1[cxw_addr][8 * ci +: 8] <= cxw_data[8 * ci +: 8];
                    cx2[cxw_addr][8 * ci +: 8] <= cxw_data[8 * ci +: 8];
                end
        if (cxr1_en) cx1_q0 <= cx1[cxr1_addr];
        if (cxr2_en) cx2_q0 <= cx2[cxr2_addr];
        cx1_q1 <= cx1_q0;
        cx2_q1 <= cx2_q0;
    end

    // ================================================================ S1
    wire        m_valid, m_ready, m_i16;
    wire [6:0]  m_x, m_y;
    wire [31:0] m_modes;
    wire [1:0]  m_i16m, m_cm;
    wire [5:0]  m_qp;
    wire        s2_mbdone;
    s1_intra #(.CX_LAT(CX_LAT)) u_s1 (
        .clk(clk), .rst(prst),
        .frm_valid(frm_pend), .frm_ready(s1_frm_ready), .frm_mbw(r_w), .frm_mbh(r_h), .frm_qp(r_qp),
        .sp_valid(s1a_v), .sp_ready(s1_sp_ready), .sp_data(s1a_data),
        .cxr_en(cxr1_en), .cxr_addr(cxr1_addr), .cxr_data(cx1_q1), .s2_mbdone(s2_mbdone),
        .mb_valid(m_valid), .mb_ready(m_ready), .mb_x(m_x), .mb_y(m_y), .mb_i16(m_i16),
        .mb_i4modes(m_modes), .mb_i16mode(m_i16m), .mb_cmode(m_cm), .mb_qp(m_qp));

    // record S1 -> S2, pushed into the S3 record FIFO in the same transfer
    wire        mi_ready, ip_mb_ready;
    wire        ip_mb_valid = m_valid && mi_ready;
    assign m_ready = ip_mb_ready && mi_ready;
    wire        mb_xfer = m_valid && m_ready;

    // ================================================================ S2
    wire        x_valid, x_ready, x_i16, x_inter;
    wire [31:0] x_src, x_pred;
    wire [4:0]  x_blk;
    wire [5:0]  x_qp;
    wire        ro_valid, ro_ready;
    wire [127:0] ro_data;
    wire [4:0]  ro_blk;
    wire        s2_sp_valid = in_run && pix_valid && s1a_ok;
    s2_ipred #(.CX_LAT(CX_LAT)) u_ip (
        .clk(clk), .rst(prst),
        .mb_valid(ip_mb_valid), .mb_ready(ip_mb_ready), .mb_x(m_x), .mb_y(m_y), .mb_i16(m_i16),
        .mb_i4modes(m_modes), .mb_i16mode(m_i16m), .mb_cmode(m_cm), .mb_qp(m_qp),
        .sp_valid(s2_sp_valid), .sp_ready(s2_sp_ready), .sp_data(pix_data),
        .cxr_en(cxr2_en), .cxr_addr(cxr2_addr), .cxr_data(cx2_q1),
        .cxw_en(cxw_en), .cxw_addr(cxw_addr), .cxw_be(cxw_be), .cxw_data(cxw_data),
        .out_valid(x_valid), .out_ready(x_ready), .out_src(x_src), .out_pred(x_pred), .out_blk(x_blk),
        .out_qp(x_qp), .out_i16(x_i16), .out_inter(x_inter),
        .ro_valid(ro_valid), .ro_ready(ro_ready), .ro_data(ro_data), .ro_blk(ro_blk),
        .rec_valid(rec_valid), .rec_ready(rec_ready), .rec_data(rec_data), .rec_blk(rec_blk),
        .rec_mbx(rec_mbx), .rec_mby(rec_mby), .mb_done(s2_mbdone));

    wire        co_valid, co_ready, co_last;
    wire [63:0] co_data;
    wire [4:0]  co_blk, co_tc;
    wire [1:0]  co_row;
    s2_xform u_x (
        .clk(clk), .rst(prst),
        .in_valid(x_valid), .in_ready(x_ready), .in_src(x_src), .in_pred(x_pred), .in_blk(x_blk),
        .in_qp(x_qp), .in_i16(x_i16), .in_inter(x_inter),
        .co_valid(co_valid), .co_ready(co_ready), .co_data(co_data), .co_blk(co_blk), .co_row(co_row),
        .co_last(co_last), .co_tc(co_tc),
        .ro_valid(ro_valid), .ro_ready(ro_ready), .ro_data(ro_data), .ro_blk(ro_blk));

    // ================================================================ S2 -> S3
    wire        r_valid, r_ready, cb_rd, slot_free, cbuf_err;
    wire [1:0]  r_kind, r_i16m, r_cm, r_slot;
    wire [63:0] r_modes, cb_rdata;
    wire [5:0]  r_cbp;
    wire [119:0] r_tc;
    wire [8:0]  cb_raddr;
    h264_coefbuf u_cb (
        .clk(clk), .rst(prst),
        .mi_valid(mb_xfer), .mi_ready(mi_ready), .mi_i16(m_i16), .mi_i4modes(m_modes),
        .mi_i16mode(m_i16m), .mi_cmode(m_cm),
        .co_valid(co_valid), .co_ready(co_ready), .co_data(co_data), .co_blk(co_blk), .co_row(co_row),
        .co_last(co_last), .co_tc(co_tc),
        .r_valid(r_valid), .r_ready(r_ready), .r_kind(r_kind), .r_i4modes(r_modes),
        .r_i16mode(r_i16m), .r_cmode(r_cm), .r_cbp(r_cbp), .r_tc(r_tc), .r_slot(r_slot),
        .cb_rd(cb_rd), .cb_raddr(cb_raddr), .cb_rdata(cb_rdata), .slot_free(slot_free),
        .err(cbuf_err));
    wire        rec_xfer3 = r_valid && r_ready;

    // ================================================================ S3
    wire        sh_v, sh_r, sh_l, h_v, h_r, h_l, c_v, c_r, c_l;
    wire [1:0]  sh_c, h_c;
    wire [31:0] sh_b, h_b, c_b;
    wire [5:0]  sh_n, h_n, c_n;
    wire [2:0]  allow;
    wire        pk_valid, pk_ready, pk_last;
    wire [1:0]  pk_cmd;
    wire [31:0] pk_bits;
    wire [5:0]  pk_len;
    wire        d_v, d_r, d_ml;
    wire [1:0]  d_slot, d_kind;
    wire [4:0]  d_id, d_nc;
    wire        f_v, f_r;
    wire [63:0] f_d;
    wire [1:0]  f_k;
    wire [4:0]  f_nc;
    reg         s3_start;           // go, registered (the fields are latched by then)
    wire [31:0] e_mbw, e_feed, e_cavlc, e_arb, e_pkr;   // block checker totals (SIM)

    h264_slicehdr u_sh (
        .clk(clk), .rst(prst), .start(s3_start), .busy(sh_busy), .idr(r_idr), .slice_p(1'b0),
        .frame_num(r_fn), .idr_pic_id(r_id), .qp(r_qp), .deblock_off(1'b1),
        .s_valid(sh_v), .s_ready(sh_r), .s_cmd(sh_c), .s_bits(sh_b), .s_len(sh_n), .s_last(sh_l));
    h264_mbwriter u_mbw (
        .clk(clk), .rst(prst), .start(s3_start), .busy(mbw_busy), .mb_width(r_w),
        .mb_height(r_h), .slice_p(1'b0),
        .rec_valid(r_valid), .rec_ready(r_ready), .rec_kind(r_kind), .rec_skip(1'b0),
        .rec_i4modes(r_modes), .rec_i16mode(r_i16m), .rec_cmode(r_cm),
        .rec_mvdx(12'd0), .rec_mvdy(12'd0), .rec_qpd(7'd0), .rec_cbp(r_cbp),
        .rec_tc(r_tc), .rec_slot(r_slot),
        .h_valid(h_v), .h_ready(h_r), .h_cmd(h_c), .h_bits(h_b), .h_len(h_n), .h_last(h_l),
        .d_valid(d_v), .d_ready(d_r), .d_slot(d_slot), .d_id(d_id), .d_kind(d_kind), .d_nc(d_nc),
        .d_mblast(d_ml), .allow(allow), .txn_done(pk_valid && pk_ready && pk_last),
        .sim_n_err(e_mbw));
    h264_coef_feed #(.RD_LAT(2)) u_feed (
        .clk(clk), .rst(prst), .d_valid(d_v), .d_ready(d_r), .d_slot(d_slot), .d_id(d_id),
        .d_kind(d_kind), .d_nc(d_nc), .d_mblast(d_ml), .cb_rd(cb_rd), .cb_addr(cb_raddr),
        .cb_data(cb_rdata), .c_valid(f_v), .c_ready(f_r), .c_data(f_d), .c_kind(f_k), .c_nc(f_nc),
        .slot_free(slot_free), .sim_n_err(e_feed));
    h264_cavlc u_cavlc (
        .clk(clk), .rst(prst), .in_valid(f_v), .in_ready(f_r), .in_data(f_d), .in_kind(f_k),
        .in_nc(f_nc), .out_valid(c_v), .out_ready(c_r), .out_bits(c_b), .out_len(c_n),
        .out_last(c_l), .sim_n_err(e_cavlc));
    h264_pack_arb #(.N(3)) u_arb (
        .clk(clk), .rst(prst), .allow(allow),
        .s_valid({c_v, h_v, sh_v}), .s_ready({c_r, h_r, sh_r}),
        .s_cmd({2'd0, h_c, sh_c}), .s_bits({c_b, h_b, sh_b}), .s_len({c_n, h_n, sh_n}),
        .s_last({c_l, h_l, sh_l}),
        .m_valid(pk_valid), .m_ready(pk_ready), .m_cmd(pk_cmd), .m_bits(pk_bits), .m_len(pk_len),
        .m_last(pk_last), .sim_n_err(e_arb));
    h264_packer u_pk (
        .clk(clk), .rst(prst), .in_valid(pk_valid), .in_ready(pk_ready), .in_cmd(pk_cmd),
        .in_bits(pk_bits), .in_len(pk_len), .nal_valid(nal_valid), .nal_ready(nal_ready),
        .nal_data(nal_data), .nal_keep(nal_keep), .nal_last(nal_last), .sim_n_err(e_pkr));

    // ================================================================ frame sequencing, status, watchdog
    wire        nal_xfer = nal_valid && nal_ready;
    reg         nal_done;           // the slice's last word went out
    reg  [13:0] rec_cnt;            // MBs reconstructed by S2 in this frame
    wire        frame_end = f_busy && !prst_r && nal_done && rec_cnt == r_nmb;
    reg  [23:0] wd_cnt, mb_gap;
    wire        progress = rec_xfer3 || s2_mbdone || pix_acc || nal_xfer;
    wire        stalled = (nal_valid && !nal_ready) || (in_run && !pix_valid);
    wire        wd_fire = f_busy && r_wd != 24'd0 && wd_cnt >= r_wd;
    wire        abort = f_busy && !prst_r && (frame_err || wd_fire);
    wire [2:0]  keep_n = {2'd0, nal_keep[0]} + nal_keep[1] + nal_keep[2] + nal_keep[3];

    always @(posedge clk) begin
        s3_start <= !rst && go;
        prst_r <= !rst && abort;
        done <= !rst && (frame_end || abort);
        if (go) begin
            r_w <= mb_width; r_h <= mb_height; r_qp <= qp;
            r_idr <= idr; r_fn <= frame_num; r_id <= idr_pic_id; r_wd <= wd_limit;
            r_nmb <= mb_width * mb_height;
        end
        if (rst) begin
            f_busy <= 1'b0;
            frm_pend <= 1'b0;
            err_framing <= 1'b0; err_watchdog <= 1'b0; err_overflow <= 1'b0; err_unsupported <= 1'b0;
            st_dropped <= 1'b0;
        end else if (go) begin
            f_busy <= 1'b1;
            frm_pend <= 1'b1;
            err_framing <= 1'b0; err_watchdog <= 1'b0; err_overflow <= 1'b0;
            err_unsupported <= slice_type;
            st_dropped <= 1'b0;
        end else begin
            if (frm_pend && s1_frm_ready) frm_pend <= 1'b0;
            if (frame_end || abort) f_busy <= 1'b0;
            if (abort) begin
                frm_pend <= 1'b0;
                st_dropped <= 1'b1;
            end
            if (abort && frame_err) err_framing <= 1'b1;
            if (abort && !frame_err) err_watchdog <= 1'b1;
            if (cbuf_err) err_overflow <= 1'b1;
        end
        // per-frame counters
        if (go) begin
            nal_done <= 1'b0;
            rec_cnt <= 14'd0;
            st_bits <= 32'd0; st_mb_count <= 16'd0; st_skip_count <= 16'd0; st_intra_count <= 16'd0;
            st_cycles <= 32'd0; st_max_mb_cycles <= 24'd0;
            wd_cnt <= 24'd0; mb_gap <= 24'd0;
        end else if (f_busy) begin
            st_cycles <= st_cycles + 1'b1;
            if (nal_xfer) st_bits <= st_bits + {keep_n, 3'd0};
            if (nal_xfer && nal_last) nal_done <= 1'b1;
            if (s2_mbdone) rec_cnt <= rec_cnt + 1'b1;
            if (rec_xfer3) begin
                st_mb_count <= st_mb_count + 1'b1;
                st_intra_count <= st_intra_count + 1'b1;
                mb_gap <= 24'd0;
                // record-to-record interval; the first record's latency from
                // start (pipeline fill, ~350 cycles) is not an MB period
                if (st_mb_count != 16'd0 && mb_gap + 1'b1 > st_max_mb_cycles) st_max_mb_cycles <= mb_gap + 1'b1;
            end else if (mb_gap != 24'hffffff)
                mb_gap <= mb_gap + 1'b1;
            if (progress) wd_cnt <= 24'd0;
            else if (!stalled && wd_cnt != 24'hffffff) wd_cnt <= wd_cnt + 1'b1;
        end
    end

    // ================================================================ simulation checkers
`ifdef SIM
    wire [31:0] e_pix, e_s1sp, e_s2sp, e_mb, e_rec3, e_d, e_pk, e_nal, e_rec, e_cbw, e_cxw;
    wire [31:0] e_lv_mb, e_lv_s3, e_lv_prog, e_lv_frm;
    reg  [31:0] e_int;
    vr_check #(.W(34), .NAME("core.pix")) u_chk_pix (
        .clk(clk), .rst(prst), .valid(pix_valid && in_run), .ready(pix_ready),
        .data({pix_sof, pix_eol, pix_data}), .error(), .n_err(e_pix), .n_xfer());
    vr_check #(.W(128), .NAME("core.s1_sp")) u_chk_s1sp (
        .clk(clk), .rst(prst), .valid(s1a_v), .ready(s1_sp_ready), .data(s1a_data),
        .error(), .n_err(e_s1sp), .n_xfer());
    vr_check #(.W(32), .NAME("core.s2_sp")) u_chk_s2sp (
        .clk(clk), .rst(prst), .valid(s2_sp_valid), .ready(s2_sp_ready), .data(pix_data),
        .error(), .n_err(e_s2sp), .n_xfer());
    vr_check #(.W(57), .NAME("core.mb_s1s2")) u_chk_mb (
        .clk(clk), .rst(prst), .valid(m_valid), .ready(m_ready),
        .data({m_x, m_y, m_i16, m_modes, m_i16m, m_cm, m_qp}), .error(), .n_err(e_mb), .n_xfer());
    vr_check #(.W(198), .NAME("core.mb_s2s3")) u_chk_rec3 (
        .clk(clk), .rst(prst), .valid(r_valid), .ready(r_ready),
        .data({r_kind, r_modes, r_i16m, r_cm, r_cbp, r_tc, r_slot}), .error(), .n_err(e_rec3), .n_xfer());
    vr_check #(.W(15), .NAME("core.desc")) u_chk_d (
        .clk(clk), .rst(prst), .valid(d_v), .ready(d_r),
        .data({d_slot, d_id, d_kind, d_nc, d_ml}), .error(), .n_err(e_d), .n_xfer());
    vr_check #(.W(41), .NAME("core.packer_in")) u_chk_pk (
        .clk(clk), .rst(prst), .valid(pk_valid), .ready(pk_ready),
        .data({pk_cmd, pk_bits, pk_len, pk_last}), .error(), .n_err(e_pk), .n_xfer());
    vr_check #(.W(37), .NAME("core.nal")) u_chk_nal (
        .clk(clk), .rst(prst), .valid(nal_valid), .ready(nal_ready),
        .data({nal_data, nal_keep, nal_last}), .error(), .n_err(e_nal), .n_xfer());
    vr_check #(.W(147), .NAME("core.rec")) u_chk_rec (
        .clk(clk), .rst(prst), .valid(rec_valid), .ready(rec_ready),
        .data({rec_data, rec_blk, rec_mbx, rec_mby}), .error(), .n_err(e_rec), .n_xfer());
    // one writer per buffer write port
    port_owner_check #(.N(1), .NAME("core.cbuf_wr")) u_chk_cbw (
        .clk(clk), .rst(prst), .we(u_cb.w_we), .req(1'b0), .gnt(1'b0), .done(1'b0),
        .error(), .n_err(e_cbw), .n_txn());
    port_owner_check #(.N(1), .NAME("core.cx_wr")) u_chk_cxw (
        .clk(clk), .rst(prst), .we(cxw_en), .req(1'b0), .gnt(1'b0), .done(1'b0),
        .error(), .n_err(e_cxw), .n_txn());
    // per MB: S1 hand-off -> S2 done (up to 4 MBs in S2); S1 hand-off -> S3
    // slot release (up to 8 + 4 in flight; bound holds with a ready NAL sink)
    liveness_check #(.N(4000), .DEPTH(4), .NAME("core.mb_s2")) u_lv_mb (
        .clk(clk), .rst(prst), .start(mb_xfer), .done(s2_mbdone), .busy(1'b0), .progress(1'b0),
        .error(), .n_err(e_lv_mb), .outstanding(), .n_done(), .max_lat());
    liveness_check #(.N(20000), .DEPTH(16), .NAME("core.mb_s3")) u_lv_s3 (
        .clk(clk), .rst(prst), .start(mb_xfer), .done(slot_free), .busy(1'b0), .progress(1'b0),
        .error(), .n_err(e_lv_s3), .outstanding(), .n_done(), .max_lat());
    // no 2,000 busy cycles without MB-level progress unless stalled from outside
    liveness_check #(.N(2000), .NAME("core.progress")) u_lv_prog (
        .clk(clk), .rst(prst), .start(1'b0), .done(1'b0),
        .busy(f_busy && !stalled), .progress(progress), .error(), .n_err(e_lv_prog),
        .outstanding(), .n_done(), .max_lat());
    // a frame within 4 M cycles (spec 5; 2x the 1080p30 budget)
    liveness_check #(.N(4000000), .NAME("core.frame")) u_lv_frm (
        .clk(clk), .rst(rst), .start(go), .done(frame_end || abort), .busy(1'b0), .progress(1'b0),
        .error(), .n_err(e_lv_frm), .outstanding(), .n_done(), .max_lat());
    always @(posedge clk)
        if (rst)
            e_int <= 0;
        else if (cbuf_err && !err_overflow) begin
            $display("%0t ps: core: ERROR: coefficient buffer / record FIFO overflow", $time);
            e_int <= e_int + 1;
        end
    assign sim_n_err = e_pix + e_s1sp + e_s2sp + e_mb + e_rec3 + e_d + e_pk + e_nal + e_rec + e_cbw + e_cxw
                       + e_lv_mb + e_lv_s3 + e_lv_prog + e_lv_frm + e_int
                       + u_s1.sim_n_err + u_ip.sim_n_err + u_x.sim_n_err
                       + e_mbw + e_feed + e_cavlc + e_arb + e_pkr;
`else
    assign sim_n_err = 32'd0;
`endif
endmodule
