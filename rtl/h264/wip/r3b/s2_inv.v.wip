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
// Then, every arrow a register:
//   Rb  row 0 lane 0 := dcY/dcC (DC-path blocks); horizontal inverse pass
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
    wire [23:0] cand_r = cand & RCOL;
    wire [23:0] cand_p = |cand_r ? cand_r : cand;
    reg  [4:0]  pick;
    always @* begin
        pick = 5'd0;
        for (ip = 23; ip >= 0; ip = ip - 1)
            if (cand_p[ip]) pick = ip;
    end
    wire byp_row0 = dq_ac && dq_row == 2'd0 && !dq_tag[1];

    // this cycle's row: take, from which slot/row/source
    reg        take, t_byp;
    reg [4:0]  t_blk;
    reg [1:0]  t_row;
    always @* begin
        take = 1'b0; t_byp = 1'b0; t_blk = rd_blk; t_row = rd_row;
        if (rd_act) begin
            t_byp = rd_byp;
            take = rd_byp ? dq_ac && dq_blk == rd_blk : 1'b1;
        end else if (credit && |cand) begin
            take = 1'b1; t_blk = pick; t_row = 2'd0;
        end else if (credit && byp_row0) begin
            take = 1'b1; t_byp = 1'b1; t_blk = dq_blk; t_row = 2'd0;
        end
    end

    // row data (24-bit lanes) with the DC substituted
    wire [63:0] srow = bs[{t_blk, t_row}];
    wire [3:0]  ypos = {t_blk[3], t_blk[1], t_blk[2], t_blk[0]};
    reg signed [19:0] dcv;
    reg signed [23:0] rv0, rv1, rv2, rv3;
    always @* begin
        dcv = t_blk < 5'd16 ? dcy[20*ypos +: 20] : t_blk < 5'd20 ? dcb[20*t_blk[1:0] +: 20] : dcr[20*t_blk[1:0] +: 20];
        rv0 = t_byp ? $signed(dq_d[19:0])  : $signed(srow[15:0]);
        rv1 = t_byp ? $signed(dq_d[39:20]) : $signed(srow[31:16]);
        rv2 = t_byp ? $signed(dq_d[59:40]) : $signed(srow[47:32]);
        rv3 = t_byp ? $signed(dq_d[79:60]) : $signed(srow[63:48]);
        if (!t_byp && sdcsep[t_blk] && t_row == 2'd0)
            rv0 = dcv;
    end

    reg [4:0] ycnt;
    reg [1:0] bcnt, ccnt;
    always @(posedge clk) begin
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
            if (t_row == 2'd3) begin
                r_tog[t_blk] <= ~r_tog[t_blk];
                if (!t_byp && sdcsep[t_blk]) begin
                    if (t_blk < 5'd16) begin
                        ycnt <= ycnt == 5'd15 ? 5'd0 : ycnt + 1'b1;
                        if (ycnt == 5'd15) dcy_free_tog <= ~dcy_free_tog;
                    end else if (t_blk < 5'd20) begin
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
        rb3 <= !rst && take && t_row == 2'd3;
        if (take) begin
            // the + 32 of (h + 32) >> 6, added once to d00: it reaches
            // all 16 outputs of the (linear) transform unchanged
            e0 = rv0 + rv2 + (t_row == 2'd0 ? 24'sd32 : 24'sd0);
            e1 = rv0 - rv2 + (t_row == 2'd0 ? 24'sd32 : 24'sd0);
            e2 = (rv1 >>> 1) - rv3;
            e3 = rv1 + (rv3 >>> 1);
            hr[{t_row, 2'd0}] <= e0 + e3;
            hr[{t_row, 2'd1}] <= e1 + e2;
            hr[{t_row, 2'd2}] <= e1 - e2;
            hr[{t_row, 2'd3}] <= e0 - e3;
            if (t_row == 2'd3) rb_blk <= t_blk;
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
    wire [127:0] pred = {pm3[rc_blk], pm2[rc_blk], pm1[rc_blk], pm0[rc_blk]};
    reg signed [16:0] u;
    always @* begin
        rf_wr = rc_v;
        rf_blk = rc_blk;
        for (iu = 0; iu < 16; iu = iu + 1) begin
            u = $signed({9'd0, pred[8*iu +: 8]}) + rr[iu];
            rf_data[8*iu +: 8] = u < 0 ? 8'd0 : u > 255 ? 8'd255 : u[7:0];
        end
    end
    assign free = rf_wr;
    assign free_blk = rf_blk;
endmodule
