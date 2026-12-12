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
`timescale 1ps / 1ps
module p_mc #(
    parameter MVW = 12,
    parameter BUG = 0               // 1: chroma MV not halved (luma scale), 2: see sl_c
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
    output reg         c_req,
    output reg         c_comp,
    output reg [9:0]   c_x,
    output reg [9:0]   c_y,
    output reg [7:0]   c_tag,
    input              c_valid,
    input      [63:0]  c_data,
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
            end
        end else begin
            if (k != 5'd16) begin
                if (k[1:0] == 2'd0) begin
                    ly_req <= 1'b1;
                    ly_x <= lx;
                    ly_y <= ly + {k[3:2], 2'd0};
                    ly_tag <= {6'd0, k[3:2]};
                end
                c_req <= 1'b1;
                c_comp <= k[3];
                c_x <= cx;
                c_y <= cy + k[2:0];
                c_tag <= {4'd0, k[3:0]};
                k <= k + 5'd1;
            end else if (nres == 5'd20 && lw_r == 2'd0) begin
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
    wire [3:0]  ca_b = {sl_c[0], c_tag_out[2:0]};
    wire [3:0]  ca_r = {sl_c[1], c_tag_out[2:0]};
    wire [3:0]  cra = {pb_slot, pb_row[2:0]};
    reg  [63:0] mcb [0:15], mcr [0:15];
    always @(posedge clk) begin
        if (lw_en) lm[{sl, lw_qn, lw_rn}] <= lw_d;
        if (ly_valid) begin
            lst <= ly_data[511:128];
            lw_q <= ly_tag_out[1:0];
        end
        if (rst) lw_r <= 2'd0;
        else if (lw_en) lw_r <= lw_rn + 2'd1;
        if (c_valid && !c_tag_out[3]) mcb[ca_b] <= c_data;
        if (c_valid && c_tag_out[3]) mcr[ca_r] <= c_data;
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
