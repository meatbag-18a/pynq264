// s2_inv: S2 block store, inverse 4x4 transform and reconstruction (Phase 6b R2).
//
// Block store (LUT-RAM, 24 slots x 4 rows x 4 x 16 bit): every dequantised
// AC row (M_AC) is written by slot = block index. A slot is complete after
// its row 3; blocks whose DC goes through a DC path (I16 luma, chroma)
// wait there until their dcY/dcC (same generation) is valid: the deferred
// buffer of the spec.
//
// Reader: one block (4 rows, one per cycle) at a time, granted whole:
//   1. a complete slot that is ready (no DC needed, or its DC is valid):
//      the right-column blocks first (luma 5, 7, 13, 15, chroma 17, 19,
//      21, 23: the next MB's left neighbours, whose I16 / chroma prediction
//      and x = 0 I4x4 blocks wait for them), then the others, lowest index
//      first within each set (deferred blocks before new ones, spec
//      section 5). A ready slot is passed over only by blocks that enter
//      before the input reaches the next block of its own slot index, which
//      cannot enter while it waits (slot ownership): at most one MB;
//   2. otherwise a block without DC path straight from the dequantiser
//      output (bypass, rows taken as they arrive), saving the store round
//      trip in the I4x4 loop.
//   A block starts only if the recon FIFO has room counting all blocks
//   started and not yet read (reader owns rf_issued, output side ro_rd_cnt).
//   The candidate set the reader picks from is registered (one cycle old).
// Then, every arrow a register:
//   Ra  store rows: the decision (slot, row) registered; store read and
//       row 0 lane 0 := dcY/dcC (DC-path blocks). Bypass rows skip Ra.
//   rv  row register
//   Rb  horizontal inverse pass
//   Rc  all four rows present: vertical pass on all 16, (h + 32) >> 6
//       (the + 32 enters with d00 in Rb)
//   Rd  recon = Clip1(pred + r) into the recon FIFO; slot freed (free pulse)
// The prediction store (4 rows x 32 bit per slot) is written at the input.
`timescale 1ps / 1ps
module s2_inv (
    input              clk,
    input              rst,
    input              pw_en,
    input  [4:0]       pw_blk,
    input  [1:0]       pw_row,
    input  [31:0]      pw_data,
    input              dq_v,
    input  [79:0]      dq_d,
    input  [19:0]      dq_tag,
    input  [319:0]     dcy,
    input              dcy_valid,
    input              dcy_gen,
    output reg         dcy_free_tog,
    input  [79:0]      dcb,
    input              dcb_valid,
    input              dcb_gen,
    output reg         dcb_free_tog,
    input  [79:0]      dcr,
    input              dcr_valid,
    input              dcr_gen,
    output reg         dcr_free_tog,
    input  [2:0]       ro_rd_cnt,       // recon blocks read by the output side
    output reg         rf_wr,
    output reg [127:0] rf_data,
    output reg [4:0]   rf_blk,
    output             free,            // = rf_wr: slot rf_blk released
    output [4:0]       free_blk
);
`include "s2/s2_func.vh"
    localparam RF_DEPTH = 4;

    // ---------------------------------------------------------------- prediction store
    reg [31:0] pm0 [0:23], pm1 [0:23], pm2 [0:23], pm3 [0:23];
    integer i2, x9;
    always @(posedge clk)
        if (pw_en)
            case (pw_row)
                2'd0: pm0[pw_blk] <= pw_data;
                2'd1: pm1[pw_blk] <= pw_data;
                2'd2: pm2[pw_blk] <= pw_data;
                default: pm3[pw_blk] <= pw_data;
            endcase

    // ---------------------------------------------------------------- block store (writer)
    wire [2:0] dq_mode = dq_tag[19:17];
    wire [4:0] dq_blk  = dq_tag[16:12];
    wire [1:0] dq_row  = dq_tag[11:10];
    wire       dq_ac   = dq_v && dq_mode == M_AC;
    reg [63:0] bs [0:127];          // {slot, row}
    reg [23:0] w_tog, sdcsep, sgen;
    integer id, ip, ir, iu;
`ifdef SIM
    reg [31:0] n_err;
    initial n_err = 0;
`endif
    always @(posedge clk) begin
        if (dq_ac)
            bs[{dq_blk, dq_row}] <= {dq_d[75:60], dq_d[55:40], dq_d[35:20], dq_d[15:0]};
        if (rst)
            w_tog <= 24'd0;
        else if (dq_ac) begin
            if (dq_row == 2'd0) begin
                sdcsep[dq_blk] <= dq_tag[1];
                sgen[dq_blk] <= dq_tag[0];
            end
            if (dq_row == 2'd3) w_tog[dq_blk] <= ~w_tog[dq_blk];
        end
`ifdef SIM
        if (dq_ac)
            for (i2 = 0; i2 < 4; i2 = i2 + 1)
                if ($signed(dq_d[20*i2 +: 20]) < -20'sd32768 || $signed(dq_d[20*i2 +: 20]) > 20'sd32767) begin
                    $display("%0t ps: s2_inv: ERROR: AC coefficient %0d exceeds 16 bits",
                             $time, $signed(dq_d[20*i2 +: 20]));
                    n_err = n_err + 1;
                end
`endif
    end

    // ---------------------------------------------------------------- reader
    reg [23:0] r_tog;
    reg        rd_act, rd_byp;
    reg [4:0]  rd_blk;
    reg [1:0]  rd_row;
    reg [2:0]  rf_issued;
    reg        ra_v;                // Ra: a store row is read this cycle
    reg [4:0]  ra_blk;
    reg [1:0]  ra_row;
    wire [2:0] rf_occ = rf_issued - ro_rd_cnt;
    wire       credit = rf_occ < RF_DEPTH;
    wire [23:0] complete = w_tog ^ r_tog;
    reg [23:0] dcok;
    always @* begin
        for (id = 0; id < 24; id = id + 1)
`ifdef S2_BROKEN_GEN
            // deliberately broken: a DC of any generation is taken
            dcok[id] = id < 16 ? dcy_valid : id < 20 ? dcb_valid : dcr_valid;
`else
            dcok[id] = id < 16 ? dcy_valid && dcy_gen == sgen[id] :
                      id < 20 ? dcb_valid && dcb_gen == sgen[id] : dcr_valid && dcr_gen == sgen[id];
`endif
    end
    wire [23:0] cand = complete & (~sdcsep | dcok);
    localparam [23:0] RCOL = 24'haaa0a0;    // blocks 5, 7, 13, 15, 17, 19, 21, 23
    // Timing (Step 8, family 4): the candidate set is registered (cand_q,
    // one cycle old) and the pick is made from it. A candidate only turns
    // off when its row 3 is read (or, for a DC wait, after all blocks of
    // that DC generation were read), so the one stale case is the block
    // whose row 3 is taken this cycle: it is masked out of cand_q.
    reg  [23:0] cand_q;
    reg         cand_rq;                    // |(cand_q & RCOL)
    wire [23:0] fin_oh = (rd_act && !rd_byp && rd_row == 2'd3) ? (24'd1 << rd_blk) : 24'd0;
    wire [23:0] cand_n = cand & ~fin_oh;
    always @(posedge clk)
        if (rst) begin
            cand_q  <= 24'd0;
            cand_rq <= 1'b0;
        end else begin
            cand_q  <= cand_n;
            cand_rq <= |(cand_n & RCOL);
        end
    // two-level priority pick: lowest index within each group of 8 in
    // parallel, then the first non-empty group
    wire [23:0] cand_p = cand_rq ? (cand_q & RCOL) : cand_q;
    reg  [2:0]  gpk [0:2];
    reg  [2:0]  gany;
    reg  [4:0]  pick;
    integer     ig;
    always @* begin
        for (ig = 0; ig < 3; ig = ig + 1) begin
            gpk[ig] = 3'd0;
            for (ip = 7; ip >= 0; ip = ip - 1)
                if (cand_p[8 * ig + ip]) gpk[ig] = ip;
            gany[ig] = |cand_p[8 * ig +: 8];
        end
        pick = gany[0] ? {2'd0, gpk[0]} : gany[1] ? {2'd1, gpk[1]} : {2'd2, gpk[2]};
    end
    wire any_cand = |cand_q;
    // a bypass block may not start right behind a store read still in Ra
    // (both would load the row register in the same cycle)
    wire byp_row0 = dq_ac && dq_row == 2'd0 && !dq_tag[1] && !ra_v;

    // this cycle's row: take, from which slot/row/source
    reg        take, t_byp;
    reg [4:0]  t_blk;
    reg [1:0]  t_row;
    always @* begin
        take = 1'b0; t_byp = 1'b0; t_blk = rd_blk; t_row = rd_row;
        if (rd_act) begin
            t_byp = rd_byp;
            take = rd_byp ? dq_ac && dq_blk == rd_blk : 1'b1;
        end else if (credit && any_cand) begin
            take = 1'b1; t_blk = pick; t_row = 2'd0;
        end else if (credit && byp_row0) begin
            take = 1'b1; t_byp = 1'b1; t_blk = dq_blk; t_row = 2'd0;
        end
    end

    // Ra (store rows only): the decision of the previous cycle is
    // registered (ra_*); the store row is read and its DC substituted here.
    // A slot read in Ra keeps its contents and sdcsep until it is freed (Rd).
    wire [63:0] srow = bs[{ra_blk, ra_row}];
    wire [3:0]  ypos = {ra_blk[3], ra_blk[1], ra_blk[2], ra_blk[0]};
    reg signed [19:0] dcv;
    reg signed [19:0] sv0;
    always @* begin
        dcv = ra_blk < 5'd16 ? dcy[20*ypos +: 20] : ra_blk < 5'd20 ? dcb[20*ra_blk[1:0] +: 20] : dcr[20*ra_blk[1:0] +: 20];
        sv0 = (sdcsep[ra_blk] && ra_row == 2'd0) ? dcv : $signed(srow[15:0]);
    end

    // row register (rv): a store row from Ra, or a bypass row straight from
    // the dequantiser output (the bypass skips Ra: one cycle less in the
    // I4x4 loop). Rows enter in decision order (byp_row0 holds off a
    // bypass start while a store row is in Ra).
    reg               rv_v;
    reg [4:0]         rv_blk;
    reg [1:0]         rv_row;
    reg signed [19:0] rv0, rv1, rv2, rv3;
    wire              take_byp = take && t_byp;
    always @(posedge clk) begin
        rv_v <= !rst && (ra_v || take_byp);
        if (ra_v) begin
            rv_blk <= ra_blk; rv_row <= ra_row;
            rv0 <= sv0;
            rv1 <= $signed(srow[31:16]);
            rv2 <= $signed(srow[47:32]);
            rv3 <= $signed(srow[63:48]);
        end else if (take_byp) begin
            rv_blk <= t_blk; rv_row <= t_row;
            rv0 <= dq_d[19:0];
            rv1 <= dq_d[39:20];
            rv2 <= dq_d[59:40];
            rv3 <= dq_d[79:60];
        end
`ifdef SIM
        if (!rst && ra_v && take_byp) begin
            $display("%0t ps: s2_inv: ERROR: store row and bypass row in the same cycle", $time);
            n_err = n_err + 1;
        end
`endif
    end

    reg [4:0] ycnt;
    reg [1:0] bcnt, ccnt;
    always @(posedge clk) begin
        ra_v <= !rst && take && !t_byp;
        if (take) begin
            ra_blk <= t_blk;
            ra_row <= t_row;
        end
        if (rst) begin
            rd_act <= 1'b0; r_tog <= 24'd0; rf_issued <= 3'd0;
            ycnt <= 5'd0; bcnt <= 2'd0; ccnt <= 2'd0;
            dcy_free_tog <= 1'b0; dcb_free_tog <= 1'b0; dcr_free_tog <= 1'b0;
        end else if (take) begin
            if (!rd_act) begin
                rf_issued <= rf_issued + 1'b1;
                rd_byp <= t_byp;
                rd_blk <= t_blk;
            end
            rd_act <= t_row != 2'd3;
            rd_row <= t_row + 1'b1;
            // row 3 is always taken by an active block (t_blk = rd_blk,
            // t_byp = rd_byp): use the registered ones, off the pick path
            if (rd_act && rd_row == 2'd3) begin
                r_tog[rd_blk] <= ~r_tog[rd_blk];
                if (!rd_byp && sdcsep[rd_blk]) begin
                    if (rd_blk < 5'd16) begin
                        ycnt <= ycnt == 5'd15 ? 5'd0 : ycnt + 1'b1;
                        if (ycnt == 5'd15) dcy_free_tog <= ~dcy_free_tog;
                    end else if (rd_blk < 5'd20) begin
                        bcnt <= bcnt + 1'b1;
                        if (bcnt == 2'd3) dcb_free_tog <= ~dcb_free_tog;
                    end else begin
                        ccnt <= ccnt + 1'b1;
                        if (ccnt == 2'd3) dcr_free_tog <= ~dcr_free_tog;
                    end
                end
            end
        end
    end

    // ---------------------------------------------------------------- Rb: horizontal inverse
    reg signed [23:0] hr [0:15];
    reg        rb3;
    reg [4:0]  rb_blk;
    reg signed [23:0] e0, e1, e2, e3;
    always @(posedge clk) begin
        rb3 <= !rst && rv_v && rv_row == 2'd3;
        if (rv_v) begin
            // the + 32 of (h + 32) >> 6, added once to d00: it reaches
            // all 16 outputs of the (linear) transform unchanged
            e0 = rv0 + rv2 + (rv_row == 2'd0 ? 24'sd32 : 24'sd0);
            e1 = rv0 - rv2 + (rv_row == 2'd0 ? 24'sd32 : 24'sd0);
            e2 = (rv1 >>> 1) - rv3;
            e3 = rv1 + (rv3 >>> 1);
            hr[{rv_row, 2'd0}] <= e0 + e3;
            hr[{rv_row, 2'd1}] <= e1 + e2;
            hr[{rv_row, 2'd2}] <= e1 - e2;
            hr[{rv_row, 2'd3}] <= e0 - e3;
            if (rv_row == 2'd3) rb_blk <= rv_blk;
        end
    end

    // ---------------------------------------------------------------- Rc: vertical inverse, all 16
    reg        rc_v;
    reg [4:0]  rc_blk;
    reg signed [15:0] rr [0:15];
    reg signed [23:0] g0, g1, g2, g3;
    always @(posedge clk) begin
        rc_v <= !rst && rb3;
        if (rb3) begin
            rc_blk <= rb_blk;
            for (x9 = 0; x9 < 4; x9 = x9 + 1) begin
                g0 = hr[x9] + hr[8 + x9];
                g1 = hr[x9] - hr[8 + x9];
                g2 = (hr[4 + x9] >>> 1) - hr[12 + x9];
                g3 = hr[4 + x9] + (hr[12 + x9] >>> 1);
                rr[x9]      <= (g0 + g3) >>> 6;
                rr[4 + x9]  <= (g1 + g2) >>> 6;
                rr[8 + x9]  <= (g1 - g2) >>> 6;
                rr[12 + x9] <= (g0 - g3) >>> 6;
            end
        end
    end

    // ---------------------------------------------------------------- Rd: recon
    // pred + r, clip: written straight into the recon FIFO (its storage is
    // the Rd register); the slot is released in the same cycle.
    // u = pred + r = 256 (h + c) + l, with {c, l} = pred + r[7:0] (an 8-bit
    // chain and its carry) and h = r[15:8] signed, so the clip is bit tests
    // on h and c (u < 0: h + c < 0; u > 255: h + c > 0) instead of a 17-bit
    // chain whose top 9 positions only pass r's high bits (Phase 7).
    wire [127:0] pred = {pm3[rc_blk], pm2[rc_blk], pm1[rc_blk], pm0[rc_blk]};
    reg  [15:0] ur;
    reg  [8:0]  ul;
    reg         un, ub;
    always @* begin
        rf_wr = rc_v;
        rf_blk = rc_blk;
        for (iu = 0; iu < 16; iu = iu + 1) begin
            ur = rr[iu];
            ul = {1'b0, pred[8*iu +: 8]} + {1'b0, ur[7:0]};
            un = ur[15] && !(ul[8] && &ur[14:8]);       // h < 0, or h < -1 with c
            ub = !ur[15] && (ul[8] || |ur[14:8]);       // h > 0, or h >= 0 with c
            rf_data[8*iu +: 8] = un ? 8'd0 : ub ? 8'd255 : ul[7:0];
        end
    end
    assign free = rf_wr;
    assign free_blk = rf_blk;
endmodule
