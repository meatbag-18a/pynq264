// h264_mbwriter: MB-layer writer and S3 sequencer for the new mode A core
// (Phase 6b R1, docs/h264-core.md §2 "S3 sequencer + nC", §5).
//
// Per frame (`start`, accepted when idle): mb_width x mb_height MBs, slice
// type I or P. Per MB one record (valid/ready, spec §2 MB record):
//   rec_kind    0 I4x4, 1 I16x16, 2 P_L0_16x16
//   rec_skip    P: the MV equals the P_Skip MV (S1); with CBP 0 the MB is
//               coded as P_Skip (spec §1)
//   rec_i4modes Intra4x4PredMode per luma4x4BlkIdx, 4 bits each (blk 0 in 3:0)
//   rec_i16mode, rec_cmode  Intra16x16 / intra chroma pred mode
//   rec_mvdx/y  mvd_l0 (S1 computes mv - mvp)
//   rec_qpd     mb_qp_delta (must be 0 where the syntax has none)
//   rec_cbp     coded_block_pattern {chroma[1:0], luma[3:0]}
//   rec_tc      TotalCoeff, 5 bits each: luma blkIdx 0..15 (I16: the AC
//               blocks), then Cb 0..3, Cr 0..3
//   rec_slot    coefficient-buffer slot of the MB
// Outputs:
//   * the MB header transactions for the packer (mb_skip_run .. mb_qp_delta):
//     the syntax elements (Intra4x4 modes: 4 blocks per element) are joined
//     into words of <= 32 bits, greedily in syntax order, by a merger behind
//     the element registers (one element per clock, ahead of the packer's
//     grant: an I4x4 MB is ~3-4 words instead of 8), and queued in an
//     8-word FIFO; after the last MB a final transaction (trailing
//     mb_skip_run, END);
//   * block descriptors in bitstream order (coded blocks only) for the
//     coefficient feeder: {slot, id, kind, nC, last of MB}; id 0..15 luma,
//     16 I16 DC, 17/18 chroma DC Cb/Cr, 19..26 chroma AC Cb 0..3, Cr 0..3;
//     kind as h264_cavlc; an MB without blocks sends one id-31 descriptor
//     (kind 3) so the feeder frees its slot in order;
//   * `allow` for h264_pack_arb (0 slice header, 1 MB header, 2 CAVLC): a
//     plan FIFO holds the source of every transaction in syntax order
//     (pushed here, popped on each completed packer transaction, txn_done).
// Neighbour context: left MB in registers, the MB row above in a 120-entry
// memory (bottom-row TotalCoeff and Intra4x4 modes), read at MB start.
// nC (9.2.1) and predIntra4x4PredMode (8.3.1.1) are derived here.
`timescale 1ns / 1ps
module h264_mbwriter #(
    // bench self-test only: 1 = the header merger's fit limit is 34 bits
    //     (a joined word of 33/34 bits loses its first bits)
    parameter BUG = 0
) (
    input              clk,
    input              rst,
    // frame
    input              start,
    output reg         busy,
    input      [6:0]   mb_width,
    input      [6:0]   mb_height,
    input              slice_p,
    // MB records
    input              rec_valid,
    output             rec_ready,
    input      [1:0]   rec_kind,
    input              rec_skip,
    input      [63:0]  rec_i4modes,
    input      [1:0]   rec_i16mode,
    input      [1:0]   rec_cmode,
    input      [11:0]  rec_mvdx,
    input      [11:0]  rec_mvdy,
    input      [6:0]   rec_qpd,
    input      [5:0]   rec_cbp,
    input      [119:0] rec_tc,
    input      [1:0]   rec_slot,
    // MB header words (packer source 1)
    output             h_valid,
    input              h_ready,
    output     [1:0]   h_cmd,
    output     [31:0]  h_bits,
    output     [5:0]   h_len,
    output             h_last,
    // block descriptors
    output             d_valid,
    input              d_ready,
    output     [1:0]   d_slot,
    output     [4:0]   d_id,
    output     [1:0]   d_kind,
    output     [4:0]   d_nc,
    output             d_mblast,
    // arbiter sequencing
    output     [2:0]   allow,
    input              txn_done,
    // simulation: total errors of the in-module checkers (0 without SIM)
    output     [31:0]  sim_n_err
);
    localparam [1:0] MB_I4 = 2'd0, MB_I16 = 2'd1, MB_P = 2'd2;

    function [37:0] ue;             // {len[5:0], bits[31:0]} of ue(v), v < 2^16
        input [15:0] v;
        reg [16:0] x;
        integer j;
        reg [4:0] m;
        begin
            x = {1'b0, v} + 17'd1;
            m = 5'd0;
            for (j = 0; j < 17; j = j + 1)
                if (x[j]) m = j[4:0];
            ue = {m, 1'b1, 15'd0, x};
        end
    endfunction
    function [37:0] se;
        input [11:0] v;             // signed
        begin
            se = ue(v[11] ? {3'd0, -v, 1'b0} : (v == 12'd0) ? 16'd0 : {3'd0, v, 1'b0} - 16'd1);
        end
    endfunction
    function [5:0] cbp_code;        // Table 9-4: coded_block_pattern -> codeNum
        input [5:0] cbp;
        input       inter;
        integer i;
        reg [5:0] t;
        begin
            cbp_code = 6'd0;
            for (i = 0; i < 48; i = i + 1) begin
                t = inter ? CBP_INTER[6 * i +: 6] : CBP_INTRA[6 * i +: 6];
                if (t == cbp) cbp_code = i[5:0];
            end
        end
    endfunction
    // codeNum -> cbp, 6 bits each, codeNum 0 in bits 5:0
    localparam [287:0] CBP_INTRA = {
        6'd41, 6'd38, 6'd40, 6'd36, 6'd34, 6'd33, 6'd32, 6'd25, 6'd22, 6'd9, 6'd6, 6'd24,
        6'd20, 6'd18, 6'd17, 6'd8, 6'd4, 6'd2, 6'd1, 6'd44, 6'd42, 6'd37, 6'd35, 6'd28,
        6'd26, 6'd21, 6'd19, 6'd12, 6'd10, 6'd5, 6'd3, 6'd16, 6'd46, 6'd45, 6'd43, 6'd39,
        6'd14, 6'd13, 6'd11, 6'd7, 6'd30, 6'd29, 6'd27, 6'd23, 6'd0, 6'd15, 6'd31, 6'd47};
    localparam [287:0] CBP_INTER = {
        6'd41, 6'd38, 6'd25, 6'd22, 6'd30, 6'd29, 6'd27, 6'd23, 6'd28, 6'd26, 6'd21, 6'd19,
        6'd24, 6'd20, 6'd18, 6'd17, 6'd46, 6'd45, 6'd43, 6'd39, 6'd40, 6'd36, 6'd34, 6'd33,
        6'd44, 6'd42, 6'd37, 6'd35, 6'd31, 6'd9, 6'd6, 6'd14, 6'd13, 6'd11, 6'd7, 6'd47,
        6'd15, 6'd12, 6'd10, 6'd5, 6'd3, 6'd32, 6'd8, 6'd4, 6'd2, 6'd1, 6'd16, 6'd0};

    function [3:0] bidx;            // (x, y) in 4x4 units -> luma4x4BlkIdx
        input [1:0] x, y;
        begin
            bidx = {y[1], x[1], y[0], x[0]};
        end
    endfunction
    function [4:0] ncavg;           // 9.2.1 nC from nA/nB and availability
        input [4:0] a, b;
        input       av_a, av_b;
        reg [4:0] x, y;
        reg [5:0] s;
        begin
            // (x + y + 1) >> 1 with x = y = the one available value (or 0)
            // when not both are: the selects fold into the adder's S LUTs
            // instead of a 5-bit mux behind the carry chain (Phase 7).
            x = av_a ? a : av_b ? b : 5'd0;
            y = av_b ? b : av_a ? a : 5'd0;
            s = {1'b0, x} + {1'b0, y} + 6'd1;
            ncavg = s[5:1];
        end
    endfunction

    // ---------------------------------------------------------------- state
    localparam [2:0] S_IDLE = 3'd0, S_REC = 3'd1, S_CTX = 3'd2, S_PREP = 3'd3,
                     S_EMIT = 3'd4, S_END = 3'd5, S_ENDW = 3'd6;
    reg  [2:0]  st;
    reg  [6:0]  mbx, mby, r_w, r_h;
    reg         r_p;
    reg  [13:0] skip_run;
    // record
    reg  [1:0]  k_kind, k_i16, k_cm, k_slot;
    reg         k_skip;
    reg  [63:0] k_modes;
    reg  [11:0] k_mx, k_my;
    reg  [6:0]  k_qpd;
    reg  [5:0]  k_cbp;
    reg  [4:0]  k_tc [0:23];
    // left context
    reg  [4:0]  l_tc [0:3];         // luma right column, y = 0..3
    reg  [4:0]  l_ctc [0:3];        // Cb y0, y1, Cr y0, y1
    reg  [3:0]  l_md [0:3];
    // top context memory: {modes x3..x0 (16), Cr x1,x0 Cb x1,x0 (20), luma x3..x0 (20)}
    // Block RAM (area: it was 65 RAM128X1S + 16 RAM256X1S). Read one state ahead: in S_REC,
    // where mbx is already this MB's and topmem is not written (only S_PREP writes it), so the
    // RAM's output register holds topmem[mbx] in S_CTX and t_ctx takes it there as before
    // (same contents, same clock; t_ctx stays a flip-flop for the nC logic behind it).
    (* ram_style = "block" *) reg [55:0] topmem [0:127];
    reg  [55:0] tm_q;
    reg  [55:0] t_ctx;
    wire        av_l = (mbx != 7'd0);
    wire        av_t = (mby != 7'd0);
    wire        last_mb = (mbx == r_w - 7'd1) && (mby == r_h - 7'd1);

    assign rec_ready = (st == S_REC);
    wire   rec_fire = rec_valid && rec_ready;

    // effective TotalCoeff (0 for blocks not coded by CBP)
    wire        is_skip = (k_kind == MB_P) && k_skip && (k_cbp == 6'd0);
    reg  [4:0]  etc [0:23];
    integer     i;
    always @* begin
        for (i = 0; i < 16; i = i + 1)
            etc[i] = (!is_skip && k_cbp[i >> 2]) ? k_tc[i] : 5'd0;
        for (i = 16; i < 24; i = i + 1)
            etc[i] = (!is_skip && k_cbp[5:4] == 2'd2) ? k_tc[i] : 5'd0;
    end

    // ------------------------------------------------ PREP: nC, pred modes
    reg  [4:0]  nc_l [0:15];
    reg  [4:0]  nc_c [0:7];
    reg  [3:0]  pm [0:15];
    reg  [3:0]  ma, mb_;
    reg  [4:0]  na, nb;
    reg         ua, ub;
    integer     bx, by, c;
    always @* begin
        for (i = 0; i < 16; i = i + 1) begin
            bx = {i[2], i[0]};
            by = {i[3], i[1]};
            // nC
            if (bx > 0) begin na = etc[bidx(bx - 1, by)]; ua = 1'b1; end
            else begin na = l_tc[by]; ua = av_l; end
            if (by > 0) begin nb = etc[bidx(bx, by - 1)]; ub = 1'b1; end
            else begin nb = t_ctx[5 * bx +: 5]; ub = av_t; end
            nc_l[i] = ncavg(na, nb, ua, ub);
            // predIntra4x4PredMode
            if (bx > 0) ma = k_modes[4 * bidx(bx - 1, by) +: 4];
            else ma = l_md[by];
            if (by > 0) mb_ = k_modes[4 * bidx(bx, by - 1) +: 4];
            else mb_ = t_ctx[40 + 4 * bx +: 4];
            pm[i] = (!ua || !ub) ? 4'd2 : (ma < mb_) ? ma : mb_;
        end
        for (c = 0; c < 2; c = c + 1)
            for (i = 0; i < 4; i = i + 1) begin
                bx = i & 1;
                by = i >> 1;
                if (bx > 0) begin na = etc[16 + 4 * c + i - 1]; ua = 1'b1; end
                else begin na = l_ctc[2 * c + by]; ua = av_l; end
                if (by > 0) begin nb = etc[16 + 4 * c + i - 2]; ub = 1'b1; end
                else begin nb = t_ctx[20 + 10 * c + 5 * bx +: 5]; ub = av_t; end
                nc_c[4 * c + i] = ncavg(na, nb, ua, ub);
            end
    end

    // Intra4x4 mode fields: 1 bit (flag 1) or 4 bits (0, rem)
    reg  [3:0]  mf [0:15];
    reg         ml [0:15];          // 1: 4-bit field
    reg  [3:0]  mm;
    always @* begin
        for (i = 0; i < 16; i = i + 1) begin
            mm = k_modes[4 * i +: 4];
            ml[i] = (mm != pm[i]);
            mf[i] = (mm == pm[i]) ? 4'd1 : {1'b0, (mm < pm[i]) ? mm[2:0] : mm[2:0] - 3'd1};
        end
    end
    function [21:0] mword;          // 4 fields -> {len[5:0], bits[15:0]}
        input [3:0] f0, f1, f2, f3;
        input       l0, l1, l2, l3;
        reg [15:0] w;
        reg [5:0] n;
        begin
            w = {12'd0, f0}; n = l0 ? 6'd4 : 6'd1;
            w = (w << (l1 ? 4 : 1)) | f1; n = n + (l1 ? 6'd4 : 6'd1);
            w = (w << (l2 ? 4 : 1)) | f2; n = n + (l2 ? 6'd4 : 6'd1);
            w = (w << (l3 ? 4 : 1)) | f3; n = n + (l3 ? 6'd4 : 6'd1);
            mword = {n, w};
        end
    endfunction

    // header elements: 0 skip_run, 1 mb_type, 2..5 I4 modes, 6 chroma mode,
    // 7/8 mvd, 9 cbp, 10 qp delta, 11 END (final transaction only)
    wire [1:0]  cbpc = k_cbp[5:4];
    wire        cbpl = (k_cbp[3:0] != 4'd0);
    wire [4:0]  i16t = 5'd1 + {3'd0, k_i16} + {1'b0, cbpc, 2'd0} + (cbpl ? 5'd12 : 5'd0);
    wire [4:0]  mbt = (k_kind == MB_P) ? 5'd0 : ((k_kind == MB_I16) ? i16t : 5'd0) + (r_p ? 5'd5 : 5'd0);
    reg  [37:0] e_w [0:11];
    reg  [11:0] e_pres;
    reg  [21:0] mwd;
    always @* begin
        e_w[0] = ue({2'd0, skip_run});
        e_w[1] = ue({11'd0, mbt});
        for (i = 0; i < 4; i = i + 1) begin
            mwd = mword(mf[4 * i], mf[4 * i + 1], mf[4 * i + 2], mf[4 * i + 3],
                        ml[4 * i], ml[4 * i + 1], ml[4 * i + 2], ml[4 * i + 3]);
            e_w[2 + i] = {mwd[21:16], 16'd0, mwd[15:0]};
        end
        e_w[6] = ue({14'd0, k_cm});
        e_w[7] = se(k_mx);
        e_w[8] = se(k_my);
        e_w[9] = ue({10'd0, cbp_code(k_cbp, k_kind == MB_P)});
        e_w[10] = se({{5{k_qpd[6]}}, k_qpd});
        e_w[11] = {6'd1, 32'd0};
        e_pres = 12'd0;
        e_pres[0] = r_p;
        e_pres[1] = 1'b1;
        e_pres[5:2] = (k_kind == MB_I4) ? 4'hF : 4'h0;
        e_pres[6] = (k_kind != MB_P);
        e_pres[8:7] = (k_kind == MB_P) ? 2'b11 : 2'b00;
        e_pres[9] = (k_kind != MB_I16);
        e_pres[10] = (k_cbp != 6'd0) || (k_kind == MB_I16);
    end

    // coded blocks: bit 0 I16 DC, 1..16 luma, 17/18 chroma DC, 19..26 chroma AC
    wire [26:0] bmask = is_skip ? 27'd0 :
        {(cbpc == 2'd2) ? 8'hFF : 8'h00, (cbpc != 2'd0) ? 2'b11 : 2'b00,
         {{4{k_cbp[3]}}, {4{k_cbp[2]}}, {4{k_cbp[1]}}, {4{k_cbp[0]}}},
         (k_kind == MB_I16)};

    // registered per-MB plan
    reg  [37:0] h_w [0:11];
    reg  [11:0] h_rem;              // header elements still to send
    reg  [26:0] d_rem;              // blocks still to describe
    reg  [4:0]  dnc [0:26];
    reg         d_dummy;            // MB without blocks: one free-only descriptor
    reg         r_i16;

    // plan FIFO (sources of transactions in syntax order), 64 entries;
    // write pointer here, read pointer on txn_done
    reg  [1:0]  pf [0:63];
    reg  [6:0]  pf_wp, pf_rp;
    wire        pf_empty = (pf_wp == pf_rp);
    wire [6:0]  pf_used = pf_wp - pf_rp;
    assign allow = pf_empty ? 3'd0 : (3'd1 << pf[pf_rp[5:0]]);
    always @(posedge clk)
        if (rst)
            pf_rp <= 6'd0;
        else if (txn_done)
            pf_rp <= pf_rp + 7'd1;

    // header elements: h_rem -> E (the next element, registered) -> merger
    // (joins elements into words of <= 32 bits) -> header word FIFO -> port
    wire [3:0]  h_sel = (h_rem[0]) ? 4'd0 : h_rem[1] ? 4'd1 : h_rem[2] ? 4'd2 : h_rem[3] ? 4'd3 :
                        h_rem[4] ? 4'd4 : h_rem[5] ? 4'd5 : h_rem[6] ? 4'd6 : h_rem[7] ? 4'd7 :
                        h_rem[8] ? 4'd8 : h_rem[9] ? 4'd9 : h_rem[10] ? 4'd10 : 4'd11;
    wire [11:0] h_rest = h_rem & ~(12'd1 << h_sel);
    wire        e_take;             // E loads the next element (E empty or the merger takes E)
    wire   h_fire = (h_rem != 12'd0) && e_take;     // an element leaves h_rem

    reg         e_v, e_last, e_end;
    reg  [31:0] e_bits;
    reg  [5:0]  e_len;
    // merger: the word being joined (m), one FIFO push per clock at most
    reg         m_v, m_last;
    reg  [31:0] m_bits;
    reg  [5:0]  m_len;
    wire        hf_full;
    wire [6:0]  m_sum = {1'b0, m_len} + {1'b0, e_len};
    wire        m_fits = (m_sum <= ((BUG == 1) ? 7'd34 : 7'd32));
    wire        m_flush = m_v && m_last;                            // the transaction's last word
    wire        m_endc = !m_flush && e_v && e_end && m_v;           // the word before END
    wire        m_endw = !m_flush && e_v && e_end && !m_v;          // END itself
    wire        m_spill = !m_flush && e_v && !e_end && m_v && !m_fits;
    wire        hf_need = m_flush || m_endc || m_endw || m_spill;
    wire        m_stall = hf_need && hf_full;
    wire        m_take = e_v && !m_stall && !m_flush && !m_endc;
    assign      e_take = !e_v || m_take;
    wire        hf_push = hf_need && !hf_full;
    wire [40:0] hf_din = m_endw ? {2'd2, 1'b1, e_len, e_bits} : {2'd0, m_flush, m_len, m_bits};
    always @(posedge clk) begin
        if (rst) begin
            e_v <= 1'b0;
            m_v <= 1'b0;
        end else begin
            if (e_take) begin
                e_v    <= (h_rem != 12'd0);
                e_bits <= h_w[h_sel][31:0];
                e_len  <= h_w[h_sel][37:32];
                e_last <= (h_rest == 12'd0);
                e_end  <= (h_sel == 4'd11);
            end
            if (!m_stall) begin
                if (m_flush || m_endc)
                    m_v <= 1'b0;
                else if (e_v && !e_end) begin
                    m_v    <= 1'b1;
                    m_last <= e_last;
                    if (m_v && m_fits) begin
                        m_bits <= (m_bits << e_len) | e_bits;
                        m_len  <= m_sum[5:0];
                    end else begin
                        m_bits <= e_bits;
                        m_len  <= e_len;
                    end
                end
            end
        end
    end
    // header word FIFO {cmd, last, len, bits}, 8 words; write pointer owned
    // by the merger, read pointer by the port
    reg  [40:0] hf_m [0:7];
    reg  [3:0]  hf_wp, hf_rp;
    assign hf_full = (hf_wp[2:0] == hf_rp[2:0]) && (hf_wp[3] != hf_rp[3]);
    assign h_valid = (hf_wp != hf_rp);
    assign {h_cmd, h_last, h_len, h_bits} = hf_m[hf_rp[2:0]];
    wire   h_out = h_valid && h_ready;
    wire   hdr_idle = (h_rem == 12'd0) && !e_v && !m_v && !h_valid;
    always @(posedge clk) begin
        if (rst)
            hf_wp <= 4'd0;
        else if (hf_push) begin
            hf_m[hf_wp[2:0]] <= hf_din;
            hf_wp <= hf_wp + 4'd1;
        end
    end
    always @(posedge clk) begin
        if (rst)
            hf_rp <= 4'd0;
        else if (h_out)
            hf_rp <= hf_rp + 4'd1;
    end

    // descriptor output
    reg  [4:0]  d_sel;
    always @* begin
        d_sel = 5'd31;
        for (i = 26; i >= 0; i = i - 1)
            if (d_rem[i]) d_sel = i[4:0];
    end
    wire [26:0] d_rest = d_rem & ~(27'd1 << d_sel);
    assign d_valid = (d_rem != 27'd0) || d_dummy;
    assign d_id = d_dummy ? 5'd31 : (d_sel == 5'd0) ? 5'd16 : (d_sel <= 5'd16) ? d_sel - 5'd1 : d_sel;
    assign d_kind = d_dummy ? 2'd3 : (d_sel == 5'd0) ? 2'd0 : (d_sel <= 5'd16) ? (r_i16 ? 2'd1 : 2'd0) :
                    (d_sel <= 5'd18) ? 2'd2 : 2'd1;
    assign d_nc = d_dummy ? 5'd0 : dnc[d_sel];
    assign d_mblast = d_dummy || (d_rest == 27'd0);
    reg  [1:0]  ds_slot;            // slot of the MB being described (latched at PREP)
    assign d_slot = ds_slot;
    wire   d_fire = d_valid && d_ready;
    // one plan entry per descriptor (not for the dummy): needs FIFO room
    wire   d_push = d_fire && !d_dummy;

    // ---------------------------------------------------------------- FSM
    wire   prev_out = (h_rem == 12'd0) && (d_rem == 27'd0) && !d_dummy;
    wire   start_go = (st == S_IDLE) && start;
    wire   prep_go = (st == S_PREP) && prev_out && (pf_used <= 7'd36);
    wire   end_go = (st == S_END) && prev_out && (pf_used <= 7'd62);
    // top context memory (see topmem above): written at prep_go, read in S_REC
    wire   tm_we = !rst && prep_go;
    wire [55:0] tm_d = {(k_kind == MB_I4 && !is_skip) ? {k_modes[63:60], k_modes[59:56],
                                                         k_modes[47:44], k_modes[43:40]} : 16'h2222,
                        etc[23], etc[22], etc[19], etc[18],
                        etc[15], etc[14], etc[11], etc[10]};
    always @(posedge clk) begin
        if (tm_we)
            topmem[mbx] <= tm_d;
        if (st == S_REC)
            tm_q <= topmem[mbx];
    end
    integer q;
    always @(posedge clk) begin
        if (rst) begin
            st    <= S_IDLE;
            busy  <= 1'b0;
            pf_wp <= 7'd0;
            h_rem <= 12'd0;
            d_rem <= 27'd0;
            d_dummy <= 1'b0;
        end else begin
            if (h_fire)
                h_rem <= h_rest;
            if (d_fire) begin
                if (d_dummy)
                    d_dummy <= 1'b0;
                else
                    d_rem <= d_rest;
            end
            if (d_push) begin
                pf[pf_wp[5:0]] <= 2'd2;
                pf_wp <= pf_wp + 7'd1;
            end
            case (st)
                S_IDLE:
                    if (start) begin
                        busy <= 1'b1;
                        r_w <= mb_width;
                        r_h <= mb_height;
                        r_p <= slice_p;
                        mbx <= 7'd0;
                        mby <= 7'd0;
                        skip_run <= 14'd0;
                        pf[pf_wp[5:0]] <= 2'd0;             // slice header first
                        pf_wp <= pf_wp + 7'd1;
                        st <= S_REC;
                    end
                S_REC:
                    if (rec_fire) begin
                        k_kind  <= rec_kind;
                        k_skip  <= rec_skip;
                        k_modes <= rec_i4modes;
                        k_i16   <= rec_i16mode;
                        k_cm    <= rec_cmode;
                        k_mx    <= rec_mvdx;
                        k_my    <= rec_mvdy;
                        k_qpd   <= rec_qpd;
                        k_cbp   <= rec_cbp;
                        k_slot  <= rec_slot;
                        for (q = 0; q < 24; q = q + 1)
                            k_tc[q] <= rec_tc[5 * q +: 5];
                        st <= S_CTX;
                    end
                S_CTX: begin
                    t_ctx <= tm_q;
                    st <= S_PREP;
                end
                S_PREP:
                    // previous MB's header and descriptors must be out, and
                    // room for 1 + 26 plan entries
                    if (prep_go) begin
                        ds_slot <= k_slot;
                        for (q = 0; q < 12; q = q + 1)
                            h_w[q] <= e_w[q];
                        for (q = 0; q < 16; q = q + 1)
                            dnc[q + 1] <= nc_l[q];
                        dnc[0] <= nc_l[0];
                        dnc[17] <= 5'd0;
                        dnc[18] <= 5'd0;
                        for (q = 0; q < 8; q = q + 1)
                            dnc[19 + q] <= nc_c[q];
                        r_i16 <= (k_kind == MB_I16);
                        if (is_skip) begin
                            skip_run <= skip_run + 14'd1;
                            d_dummy <= 1'b1;
                        end else begin
                            h_rem <= e_pres;
                            skip_run <= 14'd0;
                            d_rem <= bmask;
                            d_dummy <= (bmask == 27'd0);
                            pf[pf_wp[5:0]] <= 2'd1;
                            pf_wp <= pf_wp + 7'd1;
                        end
                        // context of this MB for its neighbours: topmem (tm_we) below
                        l_tc[0] <= etc[5];  l_tc[1] <= etc[7];  l_tc[2] <= etc[13]; l_tc[3] <= etc[15];
                        l_ctc[0] <= etc[17]; l_ctc[1] <= etc[19]; l_ctc[2] <= etc[21]; l_ctc[3] <= etc[23];
                        if (k_kind == MB_I4 && !is_skip) begin
                            l_md[0] <= k_modes[23:20]; l_md[1] <= k_modes[31:28];
                            l_md[2] <= k_modes[55:52]; l_md[3] <= k_modes[63:60];
                        end else begin
                            l_md[0] <= 4'd2; l_md[1] <= 4'd2; l_md[2] <= 4'd2; l_md[3] <= 4'd2;
                        end
                        if (last_mb)
                            st <= S_END;
                        else begin
                            if (mbx == r_w - 7'd1) begin
                                mbx <= 7'd0;
                                mby <= mby + 7'd1;
                            end else
                                mbx <= mbx + 7'd1;
                            st <= S_REC;
                        end
                    end
                S_END:
                    // final transaction: trailing mb_skip_run, END
                    if (end_go) begin
                        h_w[0] <= ue({2'd0, skip_run});
                        h_w[11] <= {6'd1, 32'd0};
                        h_rem <= {1'b1, 10'd0, r_p && (skip_run != 14'd0)};
                        pf[pf_wp[5:0]] <= 2'd1;
                        pf_wp <= pf_wp + 7'd1;
                        st <= S_ENDW;
                    end
                S_ENDW:
                    if (hdr_idle) begin
                        busy <= 1'b0;
                        st <= S_IDLE;
                    end
                default: st <= S_IDLE;
            endcase
        end
    end
`ifdef SIM
    wire [31:0] e_h, e_d, e_r;
    reg  [31:0] e_plan;
    always @(posedge clk)
        if (rst)
            e_plan <= 32'd0;
        else if (d_push && (start_go || (prep_go && !is_skip) || end_go)) begin
            $display("%0t: h264_mbwriter: ERROR: plan FIFO written twice in a cycle", $time);
            e_plan <= e_plan + 32'd1;
        end
    vr_check #(.W(41), .NAME("h264_mbwriter.hdr")) u_chk_h (
        .clk(clk), .rst(rst), .valid(h_valid), .ready(h_ready),
        .data({h_cmd, h_bits, h_len, h_last}), .error(), .n_err(e_h), .n_xfer());
    vr_check #(.W(15), .NAME("h264_mbwriter.desc")) u_chk_d (
        .clk(clk), .rst(rst), .valid(d_valid), .ready(d_ready),
        .data({d_slot, d_id, d_kind, d_nc, d_mblast}), .error(), .n_err(e_d), .n_xfer());
    vr_check #(.W(1), .NAME("h264_mbwriter.rec")) u_chk_r (
        .clk(clk), .rst(rst), .valid(rec_valid), .ready(rec_ready),
        .data(1'b0), .error(), .n_err(e_r), .n_xfer());
    assign sim_n_err = e_h + e_d + e_r + e_plan;
`else
    assign sim_n_err = 32'd0;
`endif
endmodule
