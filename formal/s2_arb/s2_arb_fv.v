// Formal harness for the S2 quantiser port arbiter (rtl/h264/s2/s2_qarb.v),
// Phase 6b, docs/h264-core.md section 5 ("no deadlock by design").
//
// The real s2_qarb is driven by abstract requesters that keep the
// port-side protocol of s2_xform and the DC units, with the data paths
// left out:
//   AC (0)  a 4x4 block = 4 rows. It requests only with row 0 at the head
//           of the coefficient-row FIFO (ac_want, free), holds the request
//           until granted (cf_valid stays, coll_full only falls) and writes
//           a row in each granted cycle with a row present (ac_pres, free;
//           ac_we = gnt[0] && cf_valid as in s2_xform); done with row 3.
//   DC (1 luma, 2 Cb, 3 Cr)  one Q or D transaction at a time (pend, a
//           free choice of start and kind): luma 4 rows, chroma 1 row,
//           written in every granted cycle (p_we = gnt && st in RQ/RD).
//           The request is held until granted (the unit's state).
//   credit  rq gating as in s2_xform: AC and luma Q need room for 4
//           coefficient words (co_occ <= 12), chroma Q room for 1 (<= 15);
//           co_occ counts level rows issued minus words read (co_rd, free:
//           downstream ready).
//
// Fairness assumptions (bounds of the environment):
//   K_RD   while words are outstanding, one is read within K_RD cycles
//          (co_ready at least once every K_RD cycles, quantiser latency 4
//          included);
//   P_AC   while an AC transaction is open, its next row is present within
//          P_AC cycles (so an AC transaction ends within 4 * P_AC cycles;
//          DC transactions end after 1 or 4 cycles by construction);
//   G_DC   a DC unit requests again no sooner than G_DC cycles after its
//          transaction ended. In the RTL the gap is >= 5: after a Q the
//          unit waits for its levels (quantiser latency 4) and runs the
//          inverse (1 or 4 cycles); after a D it waits for the dequantised
//          rows (latency 6). This is what keeps the fixed priority
//          (DC before AC) from starving the AC path.
//
// Assertions:
//   one-hot-or-zero grant; a grant starts only for a requester; once
//   granted, the grant stays on its owner up to and including the cycle
//   of its done (checked against an independent shadow of the open
//   transaction); writes and done only from the owner, at most one writer;
//   bounded response: a requester whose (credit-gated) request rq[i] stays
//   high is granted within N_AC / N_L / N_CB / N_CR cycles (counter of
//   consecutive cycles with rq[i] and no gnt[i]); plus helper invariants
//   for the induction. A DC unit may make at most 2 Q transactions (each
//   followed by its D) between AC transaction ends (qc*: the collector and
//   the unit each hold at most one set, and a new set needs AC blocks);
//   this bound, the gap G_DC and P_AC are what keep the DC-first fixed
//   priority from starving the AC path. How long credit (room) takes to
//   return is outside this proof (K_RD only makes the model realistic).
//   k-induction needs a depth above the largest bound (the counters are
//   not tied to the state by a ranking invariant).
// `define S2_BROKEN_ARB is the bench's broken variant (grant not held).
`default_nettype none
`timescale 1ps / 1ps
module s2_arb_fv #(
    parameter K_RD = 5,
    parameter P_AC = 3,
    parameter G_DC = 5,
    parameter N_AC = 9,                 // response bounds (see bounded response below)
    parameter N_L  = 11,
    parameter N_CB = 15,
    parameter N_CR = 16
) (
    input  wire       clk,
    input  wire       rst,
    input  wire       ac_want,          // AC row 0 at the FIFO head (cf_valid, row 0, set not full)
    input  wire       ac_pres,          // AC row present (cf_valid)
    input  wire [3:1] dc_start,         // DC unit starts a transaction (enters RQ/RD)
    input  wire       co_rd             // coefficient word read downstream
);
    // ------------------------------------------------------------ requesters
    reg  [1:0] ac_row;
    reg  [3:1] pend, isq;
    reg  [3:1] nextd;                   // the unit's next transaction is its D
    reg  [1:0] qc1, qc2, qc3;           // DC sets available for a Q (see below)
    reg  [1:0] l_row;
    reg  [3:0] gap1, gap2, gap3;        // cycles since the unit's done (saturating)
    reg  [5:0] co_occ;
    wire       room4 = co_occ <= 6'd12, room1 = co_occ <= 6'd15;

    wire [3:0] rq = {pend[3] && (!isq[3] || room1), pend[2] && (!isq[2] || room1),
                     pend[1] && (!isq[1] || room4), ac_want && room4};
    wire [3:0] gnt, done;
    wire       busy;
    wire [3:0] owner;
    s2_qarb dut (.clk(clk), .rst(rst), .rq(rq), .done(done), .gnt(gnt), .busy(busy), .owner(owner));

    wire       ac_we = gnt[0] && ac_pres;
    wire [3:1] dc_we = gnt[3:1] & pend;
    wire [3:0] we = {dc_we, ac_we};
    assign done = {dc_we[3], dc_we[2], dc_we[1] && l_row == 2'd3, ac_we && ac_row == 2'd3};
    wire       lvl_we = ac_we || |(dc_we & isq);
    wire       rd = co_rd && co_occ != 6'd0;
    wire [3:1] can_start = {gap3 >= G_DC, gap2 >= G_DC, gap1 >= G_DC} & ~pend &
                           (nextd | {qc3 != 2'd0, qc2 != 2'd0, qc1 != 2'd0});
    wire [3:1] st = dc_start & can_start;

    always @(posedge clk)
        if (rst) begin
            ac_row <= 2'd0; pend <= 3'd0; l_row <= 2'd0; co_occ <= 6'd0;
            nextd <= 3'd0; qc1 <= 2'd0; qc2 <= 2'd0; qc3 <= 2'd0;
            gap1 <= G_DC; gap2 <= G_DC; gap3 <= G_DC;
        end else begin
            if (ac_we) ac_row <= ac_row + 1'b1;
            if (dc_we[1]) l_row <= l_row + 1'b1;
            pend <= (pend & ~done[3:1]) | st;
            isq <= (st & ~nextd) | (isq & ~st);
            nextd <= nextd ^ st;
            qc1 <= done[0] ? 2'd2 : qc1 - (st[1] && !nextd[1]);
            qc2 <= done[0] ? 2'd2 : qc2 - (st[2] && !nextd[2]);
            qc3 <= done[0] ? 2'd2 : qc3 - (st[3] && !nextd[3]);
            gap1 <= done[1] ? 4'd0 : gap1 == 4'd15 ? gap1 : gap1 + 1'b1;
            gap2 <= done[2] ? 4'd0 : gap2 == 4'd15 ? gap2 : gap2 + 1'b1;
            gap3 <= done[3] ? 4'd0 : gap3 == 4'd15 ? gap3 : gap3 + 1'b1;
            co_occ <= co_occ + lvl_we - rd;
        end

`ifdef FORMAL
    reg f_past_valid = 1'b0;
    always @(posedge clk)
        f_past_valid <= 1'b1;
    // Reset in the first cycle only.
    always @(*)
        assume (rst == !f_past_valid);

    // ------------------------------------------------------------ environment
    // AC: requests only with row 0 at the head, holds it until granted, and
    // has the row present while requesting.
    always @(*) begin
        if (ac_want) assume (ac_row == 2'd0 && ac_pres);
    end
    always @(posedge clk)
        if (f_past_valid && !$past(rst) && $past(ac_want && !gnt[0]))
            assume (ac_want);

    // fairness counters
    reg  [3:0] f_rd_wait, f_ac_wait;
    always @(posedge clk)
        if (rst) begin
            f_rd_wait <= 4'd0; f_ac_wait <= 4'd0;
        end else begin
            f_rd_wait <= (co_occ == 6'd0 || rd) ? 4'd0 : f_rd_wait + 1'b1;
            f_ac_wait <= (ac_row == 2'd0 || ac_we) ? 4'd0 : f_ac_wait + 1'b1;
        end
    always @(*) begin
        if (co_occ != 6'd0 && f_rd_wait >= K_RD - 1) assume (co_rd);
        if (ac_row != 2'd0 && f_ac_wait >= P_AC - 1) assume (ac_pres);
    end

    // ------------------------------------------------------------ shadow transaction
    // f_open: a multi-cycle transaction of f_own is open (granted in an
    // earlier cycle, its done not yet seen). Derived from gnt/done only.
    reg        f_open;
    reg  [3:0] f_own;
    always @(posedge clk)
        if (rst)
            f_open <= 1'b0;
        else if (!f_open) begin
            if (|gnt && !(|(gnt & done))) begin
                f_open <= 1'b1;
                f_own <= gnt;
            end
        end else if (|(f_own & done))
            f_open <= 1'b0;

    // ------------------------------------------------------------ safety
    always @(*)
        if (f_past_valid && !rst) begin
            assert ($onehot0(gnt));
            // a grant starts only for a requester
            if (!f_open) assert ((gnt & ~rq) == 4'd0);
            // held: during an open transaction the grant stays on its owner
            if (f_open) assert (gnt == f_own);
            // no data or done from anyone but the owner; one writer at most
            assert ((we & ~gnt) == 4'd0);
            assert ((done & ~gnt) == 4'd0);
            if (f_open) assert ((we & ~f_own) == 4'd0);
            assert ($onehot0(we));
        end

    // ------------------------------------------------------------ bounded response
    reg  [5:0] f_w0, f_w1, f_w2, f_w3;  // cycles pending without grant
    always @(posedge clk)
        if (rst) begin
            f_w0 <= 6'd0; f_w1 <= 6'd0; f_w2 <= 6'd0; f_w3 <= 6'd0;
        end else begin
            f_w0 <= (rq[0] && !gnt[0]) ? f_w0 + 1'b1 : 6'd0;
            f_w1 <= (rq[1] && !gnt[1]) ? f_w1 + 1'b1 : 6'd0;
            f_w2 <= (rq[2] && !gnt[2]) ? f_w2 + 1'b1 : 6'd0;
            f_w3 <= (rq[3] && !gnt[3]) ? f_w3 + 1'b1 : 6'd0;
        end
    always @(*)
        if (f_past_valid && !rst) begin
            assert (f_w0 < N_AC);
            assert (f_w1 < N_L);
            assert (f_w2 < N_CB);
            assert (f_w3 < N_CR);
        end

    // ------------------------------------------------------------ helper invariants
    // (tie the arbiter, the shadow and the requester models together so the
    // induction step starts only from consistent states)
    always @(*)
        if (f_past_valid && !rst) begin
            assert (busy == f_open);
            if (f_open) assert (owner == f_own && (f_own == 4'b0001 || f_own == 4'b0010));
            assert ((ac_row != 2'd0) == (f_open && f_own == 4'b0001));
            assert ((l_row != 2'd0) == (f_open && f_own == 4'b0010));
            if (f_open && f_own == 4'b0010) assert (pend[1]);
            assert (co_occ <= 6'd16);
            if (co_occ == 6'd0) assert (f_rd_wait == 4'd0);
            assert (f_rd_wait < K_RD);
            if (ac_row == 2'd0) assert (f_ac_wait == 4'd0);
            assert (f_ac_wait < P_AC);
            if (f_w0 != 6'd0) assert (ac_want && ac_row == 2'd0);
            if (f_w1 != 6'd0) assert (pend[1]);
            if (f_w2 != 6'd0) assert (pend[2]);
            if (f_w3 != 6'd0) assert (pend[3]);
        end

    // ------------------------------------------------------------ covers
    // grant starts, newest in [3:0]: 0 none, 1 AC, 2 luma DC, 3 Cb, 4 Cr
    wire       f_start = !f_open && |gnt;
    wire [2:0] f_who = gnt[0] ? 3'd1 : gnt[1] ? 3'd2 : gnt[2] ? 3'd3 : gnt[3] ? 3'd4 : 3'd0;
    reg  [8:0] f_hist;
    always @(posedge clk)
        if (rst) f_hist <= 9'd0;
        else if (f_start) f_hist <= {f_hist[5:0], f_who};
    always @(posedge clk)
        if (f_past_valid && !rst) begin
            // AC -> luma DC -> AC, and AC -> chroma DC -> AC
            cover (f_start && f_who == 3'd1 && f_hist[2:0] == 3'd2 && f_hist[5:3] == 3'd1);
            cover (f_start && f_who == 3'd1 && f_hist[2:0] == 3'd4 && f_hist[5:3] == 3'd1);
            // both chroma DC units request at once, Cb wins, Cr is served next
            cover (f_start && f_who == 3'd4 && f_hist[2:0] == 3'd3 && $past(rq[3:2] == 2'b11 && gnt[2]));
            // all four contend while an AC block is open, then each is served
            cover (f_start && f_who == 3'd1 && f_hist[2:0] == 3'd4 && f_hist[5:3] == 3'd3
                   && f_hist[8:6] == 3'd2 && f_w0 > 6'd4);
        end
`endif
endmodule
`default_nettype wire
