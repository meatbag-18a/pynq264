// s2_fwd: S2 input stage and 4-wide forward 4x4 transform (Phase 6b R2).
//
// One 4-sample row per input beat (rows 0..3 of a block, in order; block
// attributes are taken from the row-0 beat). Pipeline, every arrow a
// register:
//   E0  residual = src - pred                       (9 bit)
//   E1  horizontal pass on the row -> T[row]        (12 bit)
//   V   vertical pass, one coefficient row per cycle: row 0 from T in the
//       cycle after T[3] lands, rows 1..3 from a copy (Vbuf), so the next
//       block's rows load T meanwhile                (15 bit)
//   -> coefficient-row FIFO (16 rows), read by the quantiser port.
// in_ready: a row is accepted only if the FIFO has room for it counting
// every row already accepted and not yet read (input side owns in_rows,
// the reader owns cf_rd_cnt), and, on row 0, if the block's slot is free.
// The room test is a register (rdy_r, computed one clock ahead, exact: it
// equals occ != 16 in every cycle; cp38): the ready path s2_ipred out_blk ->
// in_ready -> s2_ipred adv -> p_mc prediction-buffer address was cp37 R25's
// routed clk_core limit. With SLOT_CHECK = 0 (the core: s2_ipred never issues
// a block whose slot is still owned, it waits for the block's recon on ro_*)
// in_ready is that register alone; the slot test is then only a SIM check.
// The prediction rows go to the prediction store (s2_inv) by slot.
`timescale 1ps / 1ps
module s2_fwd #(
    parameter SLOT_CHECK = 1        // 0: in_ready ignores slot_busy (caller guarantees it)
) (
    input             clk,
    input             rst,
    input             in_valid,
    output            in_ready,
    input  [31:0]     in_src,       // sample x at [8x +: 8]
    input  [31:0]     in_pred,
    input  [4:0]      in_blk,       // 0-15 luma4x4BlkIdx, 16-19 Cb, 20-23 Cr
    input  [5:0]      in_qp,        // QPy (0..51)
    input             in_i16,       // luma block of an Intra16x16 MB
    input             in_inter,     // inter MB: rounding 1/6 (else 1/3)
    input  [23:0]     slot_busy,
    output            claim,        // row 0 accepted: slot in_blk taken
    output [4:0]      claim_blk,
    output            pw_en,        // prediction store write
    output [4:0]      pw_blk,
    output [1:0]      pw_row,
    output [31:0]     pw_data,
    output            cf_valid,     // coefficient-row FIFO head
    output [63:0]     cf_x,         // coefficient x of the row at [16x +: 16]
    output [19:0]     cf_tag,
    input             cf_rd
);
`include "s2/s2_func.vh"

    // ---------------------------------------------------------------- input
    reg  [1:0] in_row;              // input side
    reg  [4:0] in_rows;             // rows accepted (input side)
    reg  [4:0] cf_rd_cnt;           // rows read from the FIFO (reader side)
    reg  [4:0] h_blk;
    reg  [2:0] h_m6;
    reg  [3:0] h_q6;
    reg        h_inter, h_dcsep;

    wire [4:0] occ = in_rows - cf_rd_cnt;
`ifdef S2_BROKEN_SLOT
    wire slot_ok = 1'b1;            // deliberately broken: ignores slot ownership
`else
    wire slot_ok = in_row != 2'd0 || !slot_busy[in_blk];
`endif
    // rdy_r = (occ != 16) of the coming cycle: occ' = occ + acc - cf_rd is 16
    // iff (occ == 16, or occ == 15 and a row is accepted) and no row is read
    reg  rdy_r;
    wire cf_rd_w;
    assign in_ready = rdy_r && (SLOT_CHECK == 0 || slot_ok);
    wire acc = in_valid && in_ready;
    always @(posedge clk)
        if (rst) rdy_r <= 1'b1;
`ifdef S2_BROKEN_RDY
        // deliberately broken: the row accepted this cycle is not counted (ready one clock late)
        else rdy_r <= !(occ == 5'd16 && !cf_rd_w);
`else
        else rdy_r <= !((occ == 5'd16 || (occ == 5'd15 && acc)) && !cf_rd_w);
`endif

    wire       blk_ch = in_blk >= 5'd16;
    wire [4:0] t_blk   = in_row == 2'd0 ? in_blk : h_blk;
    wire [2:0] t_m6    = in_row == 2'd0 ? f_m6(blk_ch ? f_qpc(in_qp) : in_qp) : h_m6;
    wire [3:0] t_q6    = in_row == 2'd0 ? f_q6(blk_ch ? f_qpc(in_qp) : in_qp) : h_q6;
    wire       t_inter = in_row == 2'd0 ? in_inter : h_inter;
    wire       t_dcsep = in_row == 2'd0 ? (blk_ch || in_i16) : h_dcsep;

    assign claim     = acc && in_row == 2'd0;
    assign claim_blk = in_blk;
    assign pw_en     = acc;
    assign pw_blk    = t_blk;
    assign pw_row    = in_row;
    assign pw_data   = in_pred;

    integer i2, i5, j5;
    always @(posedge clk)
        if (rst) begin
            in_row <= 2'd0;
            in_rows <= 5'd0;
        end else if (acc) begin
            in_row <= in_row + 1'b1;
            in_rows <= in_rows + 1'b1;
            if (in_row == 2'd0) begin
                h_blk <= in_blk; h_m6 <= t_m6; h_q6 <= t_q6;
                h_inter <= in_inter; h_dcsep <= t_dcsep;
            end
        end

    // ---------------------------------------------------------------- E0
    reg        e0_v;
    reg  [1:0] e0_row;
    reg  [8:0] e0_r [0:3];
    reg  [13:0] e0_tag;             // {blk, m6, q6, inter, dcsep}
    always @(posedge clk) begin
        e0_v <= !rst && acc;
        if (acc) begin
            e0_row <= in_row;
            e0_tag <= {t_blk, t_m6, t_q6, t_inter, t_dcsep};
            for (i2 = 0; i2 < 4; i2 = i2 + 1)
                e0_r[i2] <= {1'b0, in_src[8*i2 +: 8]} - {1'b0, in_pred[8*i2 +: 8]};
        end
    end

    // ---------------------------------------------------------------- E1: horizontal
    wire signed [8:0] a = e0_r[0], b = e0_r[1], c = e0_r[2], d = e0_r[3];
    wire signed [11:0] hs03 = a + d, hs12 = b + c, hd03 = a - d, hd12 = b - c;
    reg  signed [11:0] T [0:15];            // [4 row + col]
    reg        t3;
    reg [13:0] t_tag;
    always @(posedge clk) begin
        t3 <= !rst && e0_v && e0_row == 2'd3;
        if (e0_v) begin
            T[{e0_row, 2'd0}] <= hs03 + hs12;
            T[{e0_row, 2'd1}] <= (hd03 <<< 1) + hd12;
            T[{e0_row, 2'd2}] <= hs03 - hs12;
            T[{e0_row, 2'd3}] <= hd03 - (hd12 <<< 1);
            if (e0_row == 2'd3) t_tag <= e0_tag;
        end
    end

    // ---------------------------------------------------------------- V: vertical
    reg  signed [11:0] Vb [0:15];
    reg  [13:0] v_tag;
    reg  [1:0]  vcnt;
    reg         v_act;
    wire [1:0]  vi = t3 ? 2'd0 : vcnt;
    reg  [63:0] yv;
    reg  signed [15:0] p0, p1, p2, p3, s03, s12, d03, d12;
    integer jc;
    always @* begin                 // butterflies, then the row vi of Cf
        for (jc = 0; jc < 4; jc = jc + 1) begin
            p0 = t3 ? T[jc]      : Vb[jc];
            p1 = t3 ? T[4 + jc]  : Vb[4 + jc];
            p2 = t3 ? T[8 + jc]  : Vb[8 + jc];
            p3 = t3 ? T[12 + jc] : Vb[12 + jc];
            s03 = p0 + p3; s12 = p1 + p2; d03 = p0 - p3; d12 = p1 - p2;
            case (vi)
                2'd0:    yv[16*jc +: 16] = s03 + s12;
                2'd1:    yv[16*jc +: 16] = (d03 <<< 1) + d12;
                2'd2:    yv[16*jc +: 16] = s03 - s12;
                default: yv[16*jc +: 16] = d03 - (d12 <<< 1);
            endcase
        end
    end
    wire [13:0] w_tag = t3 ? t_tag : v_tag;
    wire        cf_wr = t3 || v_act;
    always @(posedge clk) begin
        if (rst) begin
            v_act <= 1'b0;
        end else if (t3) begin
            v_act <= 1'b1;
            vcnt <= 2'd1;
        end else if (v_act) begin
            vcnt <= vcnt + 1'b1;
            v_act <= vcnt != 2'd3;
        end
        if (t3) begin
            for (i5 = 0; i5 < 4; i5 = i5 + 1)
                for (j5 = 0; j5 < 4; j5 = j5 + 1)
                    Vb[4*i5 + j5] <= T[4*i5 + j5];
            v_tag <= t_tag;
        end
    end

    // ---------------------------------------------------------------- coefficient-row FIFO
    // entry: {x3, x2, x1, x0, blk, m6, q6, inter, dcsep, row}
    wire        cf_empty;
    wire [79:0] cf_q;
    s2_fifo #(.W(80), .AW(4), .NAME("s2.cf_fifo")) u_cf (
        .clk(clk), .rst(rst), .wr(cf_wr),
        .wdata({yv, w_tag, vi}),
        .rd(cf_rd), .rdata(cf_q), .empty(cf_empty), .count());
    assign cf_valid = !cf_empty;
    assign cf_x = cf_q[79:16];
    // cf_tag in the port layout {mode, blk, row, m6, q6, inter, dcsep, gen}
    assign cf_tag = {M_AC, cf_q[15:11], cf_q[1:0], cf_q[10:8], cf_q[7:4], cf_q[3], cf_q[2], 1'b0};

    assign cf_rd_w = cf_rd;
    always @(posedge clk)
        if (rst)
            cf_rd_cnt <= 5'd0;
        else if (cf_rd)
            cf_rd_cnt <= cf_rd_cnt + 1'b1;

`ifdef SIM
    // rdy_r is exact; without SLOT_CHECK the caller must never send row 0 into an owned slot
    reg [31:0] n_err;
    initial n_err = 0;
    always @(posedge clk)
        if (rst)
            n_err <= 0;
        else begin
            if (rdy_r != (occ != 5'd16)) begin
                if (n_err < 10) $display("%0t ps: s2.fwd: ERROR: rdy_r %0d with occ %0d", $time, rdy_r, occ);
                n_err <= n_err + 1;
            end
            if (SLOT_CHECK == 0 && acc && in_row == 2'd0 && slot_busy[in_blk]) begin
                if (n_err < 10) $display("%0t ps: s2.fwd: ERROR: row 0 of block %0d into an owned slot", $time, in_blk);
                n_err <= n_err + 1;
            end
        end
`endif
endmodule
