// p_mc: motion-compensation fetch into the prediction buffer (Phase 6b
// Track P, P4; docs/h264-pframes.md P4 "MC fetch", docs/h264-core.md §2
// "Prediction buffer (P)"). Even integer luma MVs only (v1): the chroma MV
// mv / 2 is an integer, so the chroma prediction is a plain copy
// (me.chroma_pred with xFracC = yFracC = 0); luma is a copy at the MV.
//
// go (mb_x, mb_y, mv qpel, slot): 4 luma reads (4 lines x 16 px, lines
// 4q..4q+3 at (16 mbx + mvx, 16 mby + mvy + 4q)), one every 4 cycles, on
// the window cache's luma port and, in parallel, 16 chroma reads (Cb, Cr
// lines 0..7 at (8 mbx + mvx / 2, 8 mby + mvy / 2 + l)), one per cycle, on
// its chroma port; `done` once every result is written (16 + LAT + 1
// cycles: 24 with p_refwin).
//
// Prediction buffer: 2 slots x 24 rows x 128 bit, in the S1 source layout
// (AB12): rows 0-15 luma (sample x at [8x +: 8]), rows 16-23 chroma line
// l = row - 16 as {Cr, Cb} (Cb at [63:0]). Luma: BRAM, 32 x 128 bit
// ({slot, row}), one row written per cycle: a luma result (4 rows) is
// written over 4 cycles, row 0 at once, rows 1..3 from a staging register
// (the reads are 4 cycles apart and the port has a fixed latency, so the
// writes of two results never overlap). Cb and Cr: LUT-RAM 16 x 64 (a
// chroma result = one line; too small for a BRAM). Read port (S2):
// pb_row, pb_slot -> pb_data the next cycle (registered: BRAM / LUT-RAM +
// register, then the luma / chroma select).
// Slot ownership (who may overwrite a slot) is the caller's (p_s1).
//
// ODD = 1 (task Q2, docs/todo-q2-odd-mv.md): any integer luma MV. An odd
// component puts chroma at a half-sample position: 8.4.2.2.2's bilinear
// formula with xFracC, yFracC in {0, 4} (me.chroma_pred), i.e.
//   h = (xf ? a + b : 2 a) + 1       per line, from 9 samples (c_data 72 bit)
//   v = (h + (yf ? h_prev : h)) >> 2 per sample
// (two 8-adder rows in the write path, no multiplier, no extra stage). With
// yf the 9 lines 0..8 of each component are read (18 chroma reads; lines
// l - 1 and l give output line l - 1), without it 8. The MC fetch is on
// S1's longest chain (intra costs -> decision -> MC), so the two extra
// reads are paid for: the first reads go out in the go cycle (one cycle
// earlier than with ODD = 0) and p_s1 starts the MC from S_DEC (one more):
// go -> done is 23 cycles without yf and 25 with it, against 24, and
// decision -> record is 2 cycles shorter / the same. The chroma tag
// carries the write line: [2:0] output line, [3] component, [4] no write
// (line 0 of a 9-line read). The window (p_refwin ODDX = 1) returns
// luma rows in row-bank order: row j of a result is block row (j - ly_rot)
// mod 4, which only changes the buffer's write address.
`timescale 1ps / 1ps
module p_mc #(
    parameter MVW = 12,
    parameter ODD = 0,              // 1: odd integer MVs (bilinear chroma, rows in bank order)
    parameter BUG = 0               // 1: chroma MV not halved (luma scale), 2: see sl_c, 3 (ODD): no vertical filter,
                                    // 4: luma rows not rotated
) (
    input              clk,
    input              rst,
    input              go,
    output             busy,
    output reg         done,
    input      [6:0]   mb_x,
    input      [6:0]   mb_y,
    input      [MVW-1:0] mvx,       // qpel, even integer
    input      [MVW-1:0] mvy,
    input              slot,
    // window cache read ports
    output reg         ly_req,
    output reg [10:0]  ly_x,
    output reg [10:0]  ly_y,
    output reg [7:0]   ly_tag,
    input              ly_valid,
    input      [511:0] ly_data,
    input      [7:0]   ly_tag_out,
    input      [1:0]   ly_rot,      // y mod 4 of the returned read (p_refwin)
    output reg         c_req,
    output reg         c_comp,
    output reg [9:0]   c_x,
    output reg [9:0]   c_y,
    output reg [7:0]   c_tag,
    input              c_valid,
    input      [63+8*ODD:0] c_data,
    input      [7:0]   c_tag_out,
    // prediction buffer read (S2)
    input              pb_rd,
    input              pb_slot,
    input      [4:0]   pb_row,
    output     [127:0] pb_data
);
    reg         act;
    reg  [4:0]  k;                  // issue counter 0..15 (luma uses 0..3)
    reg  [4:0]  nres;               // results written
    reg  [1:0]  lw_r;               // luma row written next from the staging register (0: none)
    reg         sl;
    reg  [10:0] lx, ly;             // luma block origin
    reg  [9:0]  cx, cy;             // chroma block origin
    reg         xf, yf;             // ODD: chroma at a half-sample position in x / y
    wire        k_cr = yf ? k >= 5'd9 : k[3];           // chroma read k: component,
    wire [3:0]  k_ln = yf ? (k_cr ? k[3:0] - 4'd9 : k[3:0]) : {1'b0, k[2:0]};   // line (0..8 with yf),
    wire [2:0]  k_wl = yf ? k_ln[2:0] - 3'd1 : k_ln[2:0];                       // output line it completes
    wire [4:0]  k_end = yf ? 5'd18 : 5'd16;
    wire [4:0]  n_end = yf ? 5'd22 : 5'd20;
    assign busy = act;
    wire signed [MVW-1:0] smx = mvx, smy = mvy;
    wire signed [MVW-1:0] cmx = (BUG == 1) ? smx >>> 2 : smx >>> 3;
    wire signed [MVW-1:0] cmy = (BUG == 1) ? smy >>> 2 : smy >>> 3;
    wire signed [MVW-1:0] lmx = smx >>> 2, lmy = smy >>> 2;
    // offsets modulo 2^11 / 2^10 (two's complement): the sums are in the picture
    wire [10:0] lox = lmx[10:0], loy = lmy[10:0];
    wire [9:0]  cox = cmx[9:0], coy = cmy[9:0];

    always @(posedge clk) begin
        ly_req <= 1'b0;
        c_req <= 1'b0;
        done <= 1'b0;
        if (rst) begin
            act <= 1'b0;
        end else if (!act) begin
            if (go) begin
                act <= 1'b1;
                k <= 5'd0;
                sl <= slot;
                lx <= {mb_x, 4'd0} + lox;
                ly <= {mb_y, 4'd0} + loy;
                cx <= {mb_x, 3'd0} + cox;
                cy <= {mb_y, 3'd0} + coy;
                xf <= ODD ? mvx[2] : 1'b0;
                yf <= ODD ? mvy[2] : 1'b0;
                if (ODD) begin      // read 0 of both ports at once
                    k <= 5'd1;
                    ly_req <= 1'b1;
                    ly_x <= {mb_x, 4'd0} + lox;
                    ly_y <= {mb_y, 4'd0} + loy;
                    ly_tag <= 8'd0;
                    c_req <= 1'b1;
                    c_comp <= 1'b0;
                    c_x <= {mb_x, 3'd0} + cox;
                    c_y <= {mb_y, 3'd0} + coy;
                    c_tag <= {3'd0, mvy[2], 4'd0};
                end
            end
        end else begin
            if (k != k_end) begin
                if (k[1:0] == 2'd0 && !k[4]) begin
                    ly_req <= 1'b1;
                    ly_x <= lx;
                    ly_y <= ly + {k[3:2], 2'd0};
                    ly_tag <= {6'd0, k[3:2]};
                end
                c_req <= 1'b1;
                c_comp <= k_cr;
                c_x <= cx;
                c_y <= cy + k_ln;
                c_tag <= ODD ? {3'd0, yf && k_ln == 4'd0, k_cr, k_wl} : {4'd0, k[3:0]};
                k <= k + 5'd1;
            end else if (nres == n_end && lw_r == 2'd0) begin
                act <= 1'b0;
                done <= 1'b1;
            end
        end
    end

    // ---------------------------------------------------------------- buffer
    // luma: BRAM 32 words ({slot, row}) x 128 bit, one row per cycle (lw_*);
    // Cb, Cr: LUT-RAM 16 words ({slot, line}) x 64 bit
    (* ram_style = "block" *) reg [127:0] lm [0:31];
    reg  [383:0] lst;               // rows 1..3 of the luma result being written
    reg  [1:0]  lw_q;
    wire [1:0]  lw_rn = ly_valid ? 2'd0 : lw_r;
    wire [1:0]  lw_qn = ly_valid ? ly_tag_out[1:0] : lw_q;
    wire        lw_en = ly_valid || lw_r != 2'd0;
    reg  [127:0] lw_d;
    always @*
        case (lw_rn)
            2'd0: lw_d = ly_data[127:0];
            2'd1: lw_d = lst[127:0];
            2'd2: lw_d = lst[255:128];
            default: lw_d = lst[383:256];
        endcase
    reg  [127:0] lq, cq;
    reg         psel;               // pb_data: luma (lq) / chroma (cq)
    assign pb_data = psel ? lq : cq;
    // sl for the chroma write address, one copy per memory (Cb, Cr): FDRE
    // copies in synthesis (yosys merges identical inferred flops), loaded
    // with sl (closure plan A4). BUG 2 (bench self-test): the Cr copy is
    // inverted.
    wire        sl_ld = !rst && !act && go;
    wire [1:0]  sl_c;               // [0] Cb, [1] Cr
`ifdef SYNTHESIS
    FDRE #(.INIT(1'b0)) u_slb (.C(clk), .CE(sl_ld), .R(1'b0), .D(slot), .Q(sl_c[0]));
    FDRE #(.INIT(1'b0)) u_slr (.C(clk), .CE(sl_ld), .R(1'b0), .D(slot), .Q(sl_c[1]));
`else
    reg  [1:0]  sl_r;
    always @(posedge clk) if (sl_ld) sl_r <= {2{slot}};
    assign sl_c = sl_r ^ ((BUG == 2) ? 2'b10 : 2'b00);
`endif
    // ODD: the bilinear filter, in the write path. hp: the previous line's
    // horizontal sums (Cb lines come first, then Cr, so one hp suffices).
    reg  [71:0] hp;                 // 8 x 9 bit
    wire [71:0] hc;
    wire [63:0] fv;
    wire        c_we = c_valid && !(ODD && c_tag_out[4]);
    genvar gi;
    generate
        if (ODD) begin : flt
            for (gi = 0; gi < 8; gi = gi + 1) begin : px
                wire [7:0] a = c_data[8 * gi +: 8];
                wire [7:0] b = xf ? c_data[8 * gi + 8 +: 8] : a;
                wire [8:0] hq = (yf && BUG != 3) ? hp[9 * gi +: 9] : hc[9 * gi +: 9];
                wire [9:0] vs = hc[9 * gi +: 9] + hq;
                assign hc[9 * gi +: 9] = a + b + 9'd1;
                assign fv[8 * gi +: 8] = vs[9:2];
            end
            always @(posedge clk) if (c_valid) hp <= hc;
        end else begin : nflt
            assign hc = 72'd0;
            assign fv = c_data[63:0];
        end
    endgenerate
    wire [3:0]  ca_b = {sl_c[0], c_tag_out[2:0]};
    wire [3:0]  ca_r = {sl_c[1], c_tag_out[2:0]};
    // data row lw_rn of a luma result is block row (lw_rn - rot) mod 4 (p_refwin's row-bank order)
    reg  [1:0]  rot_r;
    wire [1:0]  rot_n = BUG == 4 ? 2'd0 : ly_valid ? ly_rot : rot_r;
    wire [1:0]  lw_a = lw_rn - rot_n;
    wire [3:0]  cra = {pb_slot, pb_row[2:0]};
    reg  [63:0] mcb [0:15], mcr [0:15];
    always @(posedge clk) begin
        if (lw_en) lm[{sl, lw_qn, lw_a}] <= lw_d;
        if (ly_valid) begin
            lst <= ly_data[511:128];
            lw_q <= ly_tag_out[1:0];
            rot_r <= ly_rot;
        end
        if (rst) lw_r <= 2'd0;
        else if (lw_en) lw_r <= lw_rn + 2'd1;
        if (c_we && !c_tag_out[3]) mcb[ca_b] <= fv;
        if (c_we && c_tag_out[3]) mcr[ca_r] <= fv;
    end
    always @(posedge clk) begin
        if (pb_rd) begin
            lq <= lm[{pb_slot, pb_row[3:0]}];
            cq <= {mcr[cra], mcb[cra]};
            psel <= pb_row < 5'd16;
        end
        if (rst || (!act && go)) nres <= 5'd0;
        else nres <= nres + ly_valid + c_valid;
    end
endmodule
