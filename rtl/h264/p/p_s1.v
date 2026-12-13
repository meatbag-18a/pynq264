// p_s1: the P path of S1 (Phase 6b Track P, P2-P4; docs/h264-pframes.md):
// MV prediction (p_mvpred), motion estimation (p_me), the P-MB decision
// (p_pdec) and the MC fetch into the prediction buffer (p_mc), sequenced
// per MB. Built standalone in Track P phase 1; in phase 2 it sits next to
// s1_intra in S1 (the integration plan is in docs/h264-pframes.md,
// "Phase 2 integration"). Bench: sim/h264/test_p_s1.py (run.py p_s1,
// harness tb/p_s1_tb.v: p_s1 + p_refwin + s1_sad64 + memory model).
//
// Frame: frm_start (every picture) with frm_p (P picture), mb_width,
// mb_height, qp. MBs in raster order:
//   mb_go (mb_x, mb_y; the MB's 16 luma rows already on cur_*) starts the
//   MB: p_mvpred runs (4 cycles);
//   I picture: the MB is intra; the record goes out at once and p_mvpred /
//     the co-located store get "intra";
//   P picture: wait for win_ok (window resident, p_refwin), run the ME
//     (72 cycles on average), wait for s1_intra's costs (ic_valid with cost4, cost16,
//     i16mode; may come any time after mb_go), decide (p_pdec); for an inter
//     MB wait for a free prediction slot, then fetch (p_mc, 24 cycles);
//     s1_done to p_refwin after the MB's last window read;
//   record out (d_valid / d_ready): inter, mv, mvd (= mv - mvp, for
//   h264_mbwriter rec_mvdx/y), is_skip_mv (rec_skip), forced, pred slot.
// Prediction buffer: 2 slots, used in turn by inter MBs; a slot is busy
// from its fetch until pb_free (S2 finished reading it).
//
// The window ports (luma, chroma) and the SAD unit are outputs so that S1
// can share them (SAD unit with s1_intra, Phase 2). Luma port owners: ME,
// then MC (never both: the ME has all its results before the MC starts).
`timescale 1ps / 1ps
module p_s1 #(
    parameter MVW = 12,
    parameter NCOL = 8192,
    parameter ODD = 0,              // 1: odd integer MVs (p_me, p_mc; p_refwin with ODDX = 1), task Q2
    parameter RING = 0,             // ODD: p_me's refinement pattern
    parameter COARSE = 0,           // 1: coarse search (p_coarse; the gmv candidate and the late probe of p_me)
    parameter CO_BUG = 0,
    parameter MVP_BUG = 0,
    parameter ME_BUG = 0,
    parameter DEC_BUG = 0,
    parameter MC_BUG = 0
) (
    input              clk,
    input              rst,
    // frame
    input              frm_start,
    input              frm_p,
    input      [6:0]   mb_width,
    input      [6:0]   mb_height,
    input      [5:0]   qp,
    // current MB luma
    input              cur_we,
    input      [3:0]   cur_row,
    input      [7:0]   cur_row_rep,     // 4 copies of cur_row[3:2] (p_me's current-MB banks)
    input      [7:0]   cur_row_lo_rep,  // ODD: 4 copies of cur_row[1:0]
    input      [127:0] cur_data,
    // MB
    input              mb_go,
    input      [6:0]   mb_x,
    input      [6:0]   mb_y,
    output             busy,
    // s1_intra's costs of this MB
    input              ic_valid,
    input      [21:0]  ic_cost4,
    input      [21:0]  ic_cost16,
    input      [1:0]   ic_i16mode,
    // record
    output reg         d_valid,
    input              d_ready,
    output reg         d_inter,
    output reg         d_forced,
    output reg         d_skip,
    output reg [MVW-1:0] d_mvx,
    output reg [MVW-1:0] d_mvy,
    output reg [MVW-1:0] d_mvdx,
    output reg [MVW-1:0] d_mvdy,
    output reg         d_slot,
    // window cache (p_refwin)
    input              win_ok,
    output reg         s1_done,
    output             ly_req,
    output     [10:0]  ly_x,
    output     [10:0]  ly_y,
    output     [7:0]   ly_tag,
    input              ly_valid,
    input      [511:0] ly_data,
    input      [7:0]   ly_tag_out,
    input      [7:0]   ly_tag_rep,      // 4 copies of ly_tag_out[1:0] (p_me's current-MB banks)
    input      [1:0]   ly_rot,          // ODD: p_refwin's row order (y mod 4), for p_mc
    input      [7:0]   ly_rot_rep,      // ODD: per row bank (j - y) mod 4, for p_me
    output             c_req,
    output             c_comp,
    output     [9:0]   c_x,
    output     [9:0]   c_y,
    output     [7:0]   c_tag,
    input              c_valid,
    input      [63+8*ODD:0] c_data,
    input      [7:0]   c_tag_out,
    // SAD unit
    output             sad_valid,
    output     [511:0] sad_a,
    output     [511:0] sad_b,
    output     [7:0]   sad_tag,
    input              sad_out_valid,
    input      [13:0]  sad_total,
    input      [7:0]   sad_out_tag,
    // prediction buffer (S2)
    input              pb_rd,
    input              pb_slot,
    input      [4:0]   pb_row,
    output     [127:0] pb_data,
    input              pb_free
);
    reg         fp;                 // P picture
    reg  [5:0]  fqp;
    always @(posedge clk) if (frm_start) begin fp <= frm_p; fqp <= qp; end

    localparam S_IDLE = 3'd0, S_PRED = 3'd1, S_ME = 3'd2, S_DEC = 3'd3, S_DEC2 = 3'd4, S_MC = 3'd5,
               S_OUT = 3'd6;
    reg  [2:0]  st;
    reg  [6:0]  cx, cy;
    assign busy = st != S_IDLE;

    // ---------------------------------------------------------------- MV predictor
    wire        pv;
    wire [MVW-1:0] mvp_x, mvp_y, skip_x, skip_y, col_mvx, col_mvy;
    wire [2:0]  nb_inter;
    wire [3*MVW-1:0] nb_mvx, nb_mvy;
    wire        col_inter;
    reg         res_v;
    p_mvpred #(.MVW(MVW), .NCOL(NCOL), .BUG(MVP_BUG)) u_mvp (
        .clk(clk), .rst(rst), .mb_width(mb_width), .mb_start(mb_go && st == S_IDLE), .mb_x(mb_x), .mb_y(mb_y),
        .pred_valid(pv), .mvp_x(mvp_x), .mvp_y(mvp_y), .skip_x(skip_x), .skip_y(skip_y),
        .nb_inter(nb_inter), .nb_mvx(nb_mvx), .nb_mvy(nb_mvy),
        .col_inter(col_inter), .col_mvx(col_mvx), .col_mvy(col_mvy),
        .res_valid(res_v), .res_inter(d_inter), .res_mvx(d_mvx), .res_mvy(d_mvy));

    // ---------------------------------------------------------------- ME
    reg         me_go, pv_seen;
    wire        me_done, skip_ok;
    wire [MVW-1:0] best_mvx, best_mvy;
    wire [21:0] best_cost;
    wire [15:0] skip_sad;
    wire [10:0] lam;
    wire        me_ly_req, mc_ly_req;
    wire [10:0] me_ly_x, me_ly_y, mc_ly_x, mc_ly_y;
    wire [7:0]  me_ly_tag, mc_ly_tag;
    reg         mc_ph;              // luma port owned by the MC
    wire        gmv_valid;
    wire signed [7:0] gmv_x, gmv_y, prb_x, prb_y;
    wire        prb_alt;
    generate
        if (COARSE) begin : co
            p_coarse #(.MVW(MVW), .ALL(ODD), .BUG(CO_BUG)) u_co (
                .clk(clk), .rst(rst), .frm_start(frm_start), .frm_p(frm_p),
                .mv_valid(res_v && d_inter && fp), .mvx(d_mvx), .mvy(d_mvy), .adv(me_done),
                .gmv_valid(gmv_valid), .gmv_x(gmv_x), .gmv_y(gmv_y), .prb_x(prb_x), .prb_y(prb_y), .prb_alt(prb_alt));
        end else begin : no_co
            assign gmv_valid = 1'b0;
            assign gmv_x = 8'sd0;
            assign gmv_y = 8'sd0;
            assign prb_x = 8'sd0;
            assign prb_y = 8'sd0;
            assign prb_alt = 1'b0;
        end
    endgenerate
    p_me #(.MVW(MVW), .ODD(ODD), .RING(RING), .COARSE(COARSE), .BUG(ME_BUG)) u_me (
        .clk(clk), .rst(rst), .mb_width(mb_width), .mb_height(mb_height), .qp(fqp),
        .cur_we(cur_we), .cur_row(cur_row), .cur_row_rep(cur_row_rep),
        .cur_row_lo_rep(cur_row_lo_rep), .cur_data(cur_data),
        .go(me_go), .busy(), .mb_x(cx), .mb_y(cy), .mvp_x(mvp_x), .mvp_y(mvp_y), .skip_x(skip_x),
        .skip_y(skip_y), .nb_inter(nb_inter), .nb_mvx(nb_mvx), .nb_mvy(nb_mvy),
        .col_inter(col_inter), .col_mvx(col_mvx), .col_mvy(col_mvy),
        .gmv_valid(gmv_valid), .gmv_x(gmv_x), .gmv_y(gmv_y), .prb_x(prb_x), .prb_y(prb_y), .prb_alt(prb_alt),
        .ly_req(me_ly_req), .ly_x(me_ly_x), .ly_y(me_ly_y), .ly_tag(me_ly_tag),
        .ly_valid(ly_valid && !mc_ph), .ly_data(ly_data), .ly_tag_out(ly_tag_out), .ly_tag_rep(ly_tag_rep),
        .ly_rot_rep(ly_rot_rep),
        .sad_valid(sad_valid), .sad_a(sad_a), .sad_b(sad_b), .sad_tag(sad_tag),
        .sad_out_valid(sad_out_valid), .sad_total(sad_total), .sad_out_tag(sad_out_tag),
        .done(me_done), .best_mvx(best_mvx), .best_mvy(best_mvy), .best_cost(best_cost),
        .skip_sad(skip_sad), .skip_ok(skip_ok), .n_evals(), .lambda(lam),
        .ev_valid(), .ev_mvx(), .ev_mvy(), .ev_sad(), .ev_cost());

    // ---------------------------------------------------------------- intra costs (latched)
    reg         ic_have;
    reg  [21:0] c4, c16;
    reg  [1:0]  i16m;
    always @(posedge clk) begin
        if (rst || (st == S_IDLE && mb_go)) ic_have <= 1'b0;
        if (ic_valid) begin
            ic_have <= 1'b1;
            c4 <= ic_cost4; c16 <= ic_cost16; i16m <= ic_i16mode;
        end
    end

    // ---------------------------------------------------------------- decision
    reg         me_have, dec_go;
    wire        dv, dinter, dforced, dskip;
    wire [MVW-1:0] dmvx, dmvy, dmvdx, dmvdy;
    p_pdec #(.MVW(MVW), .BUG(DEC_BUG)) u_dec (
        .clk(clk), .rst(rst), .in_valid(dec_go), .qp(fqp), .lam(lam),
        .best_mvx(best_mvx), .best_mvy(best_mvy), .best_cost(best_cost), .skip_sad(skip_sad),
        .skip_ok(skip_ok), .mvp_x(mvp_x), .mvp_y(mvp_y), .skip_x(skip_x), .skip_y(skip_y),
        .cost4(c4), .cost16(c16), .i16mode(i16m),
        .out_valid(dv), .inter(dinter), .forced(dforced), .mvx(dmvx), .mvy(dmvy), .mvdx(dmvdx),
        .mvdy(dmvdy), .is_skip_mv(dskip));

    // ---------------------------------------------------------------- MC
    reg         mc_go;
    wire        mc_done;
    reg         slot_nx;            // next slot to fill
    reg  [1:0]  slots_used;
    p_mc #(.MVW(MVW), .ODD(ODD), .BUG(MC_BUG)) u_mc (
        .clk(clk), .rst(rst), .go(mc_go), .busy(), .done(mc_done), .mb_x(cx), .mb_y(cy),
        .mvx(d_mvx), .mvy(d_mvy), .slot(slot_nx),
        .ly_req(mc_ly_req), .ly_x(mc_ly_x), .ly_y(mc_ly_y), .ly_tag(mc_ly_tag),
        .ly_valid(ly_valid && mc_ph), .ly_data(ly_data), .ly_tag_out(ly_tag_out), .ly_rot(ly_rot),
        .c_req(c_req), .c_comp(c_comp), .c_x(c_x), .c_y(c_y), .c_tag(c_tag),
        .c_valid(c_valid), .c_data(c_data), .c_tag_out(c_tag_out),
        .pb_rd(pb_rd), .pb_slot(pb_slot), .pb_row(pb_row), .pb_data(pb_data));
    assign ly_req = mc_ph ? mc_ly_req : me_ly_req;
    assign ly_x = mc_ph ? mc_ly_x : me_ly_x;
    assign ly_y = mc_ph ? mc_ly_y : me_ly_y;
    assign ly_tag = mc_ph ? mc_ly_tag : me_ly_tag;

    // ---------------------------------------------------------------- sequencer
    wire        out_x = d_valid && d_ready;
    always @(posedge clk) begin
        me_go <= 1'b0;
        dec_go <= 1'b0;
        mc_go <= 1'b0;
        res_v <= 1'b0;
        s1_done <= 1'b0;
        if (rst) begin
            st <= S_IDLE;
            d_valid <= 1'b0;
            mc_ph <= 1'b0;
            slot_nx <= 1'b0;
            slots_used <= 2'd0;
            d_slot <= 1'b0;
        end else begin
            slots_used <= slots_used + (mc_go ? 2'd1 : 2'd0) - (pb_free ? 2'd1 : 2'd0);
            if (frm_start) slot_nx <= 1'b0;
            case (st)
            S_IDLE: if (mb_go) begin
                cx <= mb_x; cy <= mb_y;
                pv_seen <= 1'b0;
                st <= S_PRED;
            end
            S_PRED: begin           // mvpred result; P: window resident
                if (pv) pv_seen <= 1'b1;
                if (pv || pv_seen) begin
                    if (!fp) begin
                        d_inter <= 1'b0; d_forced <= 1'b0; d_skip <= 1'b0;
                        d_mvx <= {MVW{1'b0}}; d_mvy <= {MVW{1'b0}};
                        d_mvdx <= {MVW{1'b0}}; d_mvdy <= {MVW{1'b0}};
                        res_v <= 1'b1;
                        d_valid <= 1'b1;
                        st <= S_OUT;
                    end else if (win_ok) begin
                        me_go <= 1'b1;
                        me_have <= 1'b0;
                        st <= S_ME;
                    end
                end
            end
            S_ME: begin
                if (me_done) me_have <= 1'b1;
                if ((me_done || me_have) && ic_have) begin
                    dec_go <= 1'b1;
                    st <= S_DEC;
                end
            end
            S_DEC: if (dv) begin
                d_inter <= dinter; d_forced <= dforced; d_skip <= dskip;
                d_mvx <= dmvx; d_mvy <= dmvy; d_mvdx <= dmvdx; d_mvdy <= dmvdy;
                res_v <= 1'b1;
                st <= S_DEC2;
                // ODD: an inter MB with a free slot starts the MC here (p_mc
                // reads d_mv* next cycle), one cycle earlier than via S_DEC2
                if (ODD && dinter && (slots_used != 2'd2 || pb_free)) begin
                    mc_go <= 1'b1;
                    mc_ph <= 1'b1;
                    st <= S_MC;
                end
            end
            S_DEC2: begin
                if (!d_inter) begin
                    s1_done <= 1'b1;
                    d_valid <= 1'b1;
                    st <= S_OUT;
                end else if (slots_used != 2'd2 || pb_free) begin
                    mc_go <= 1'b1;
                    mc_ph <= 1'b1;
                    st <= S_MC;
                end
            end
            S_MC: if (mc_done) begin
                mc_ph <= 1'b0;
                s1_done <= 1'b1;
                d_slot <= slot_nx;
                slot_nx <= !slot_nx;
                d_valid <= 1'b1;
                st <= S_OUT;
            end
            default: if (out_x) begin   // S_OUT
                d_valid <= 1'b0;
                st <= S_IDLE;
            end
            endcase
        end
    end

`ifdef SIM
    integer n_err = 0;
    always @(posedge clk) begin
        if (!rst && pb_free && slots_used == 2'd0 && !mc_go) begin
            $display("%0t ps: p_s1: ERROR: pb_free with no slot in use", $time);
            n_err = n_err + 1;
        end
    end
`endif
endmodule
