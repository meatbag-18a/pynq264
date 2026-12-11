// p_mc: motion-compensation fetch into the prediction buffer (Phase 6b
// Track P, P4; docs/h264-pframes.md P4 "MC fetch", docs/h264-core.md §2
// "Prediction buffer (P)"). Even integer luma MVs only (v1): the chroma MV
// mv / 2 is an integer, so the chroma prediction is a plain copy
// (me.chroma_pred with xFracC = yFracC = 0); luma is a copy at the MV.
//
// go (mb_x, mb_y, mv qpel, slot): 4 luma reads (4 lines x 16 px, lines
// 4q..4q+3 at (16 mbx + mvx, 16 mby + mvy + 4q)) on the window cache's luma
// port and, in parallel, 16 chroma reads (Cb, Cr lines 0..7 at
// (8 mbx + mvx / 2, 8 mby + mvy / 2 + l)) on its chroma port; `done` once
// every result is written (16 + LAT + 1 cycles: 24 with p_refwin).
//
// Prediction buffer: 2 slots x 24 rows x 128 bit, in the S1 source layout
// (AB12): rows 0-15 luma (sample x at [8x +: 8]), rows 16-23 chroma line
// l = row - 16 as {Cr, Cb} (Cb at [63:0]). 4 banks by row mod 4, 6 words
// per slot per bank (LUT-RAM, 12 x 128 per bank): a luma result (4 rows)
// is written in one cycle, a chroma result as one 64-bit half. Read port
// (S2): pb_row, pb_slot -> pb_data the next cycle (registered).
// Slot ownership (who may overwrite a slot) is the caller's (p_s1).
`timescale 1ps / 1ps
module p_mc #(
    parameter MVW = 12,
    parameter BUG = 0               // 1: chroma MV not halved (luma scale)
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
    output reg [127:0] pb_data
);
    reg         act;
    reg  [4:0]  k;                  // issue counter 0..15 (luma uses 0..3)
    reg  [4:0]  nres;               // results written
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
                if (k < 5'd4) begin
                    ly_req <= 1'b1;
                    ly_x <= lx;
                    ly_y <= ly + {k[1:0], 2'd0};
                    ly_tag <= {6'd0, k[1:0]};
                end
                c_req <= 1'b1;
                c_comp <= k[3];
                c_x <= cx;
                c_y <= cy + k[2:0];
                c_tag <= {4'd0, k[3:0]};
                k <= k + 5'd1;
            end else if (nres == 5'd20) begin
                act <= 1'b0;
                done <= 1'b1;
            end
        end
    end

    // ---------------------------------------------------------------- buffer
    // row r, slot s -> bank r & 3, word 6 s + (r < 16 ? r >> 2 : 4 + ((r - 16) >> 2))
    genvar g;
    wire [127:0] bq [0:3];
    wire [3:0]  ra = {pb_slot, 3'd0} - {pb_slot, 1'b0} + (pb_row < 5'd16 ? {2'd0, pb_row[3:2]} : 4'd4 + pb_row[2]);
    wire [3:0]  la = {sl, 3'd0} - {sl, 1'b0} + ly_tag_out[1:0];
    wire [3:0]  ca = {sl, 3'd0} - {sl, 1'b0} + 4'd4 + c_tag_out[2];
    generate
        for (g = 0; g < 4; g = g + 1) begin : bk
            reg [127:0] m [0:11];
            always @(posedge clk) begin
                if (ly_valid) m[la] <= ly_data[128 * g +: 128];
                if (c_valid && c_tag_out[1:0] == g) begin
                    if (c_tag_out[3]) m[ca][127:64] <= c_data;
                    else m[ca][63:0] <= c_data;
                end
            end
            assign bq[g] = m[ra];
        end
    endgenerate
    always @(posedge clk) begin
        if (pb_rd) pb_data <= bq[pb_row[1:0]];
        if (rst || (!act && go)) nres <= 5'd0;
        else nres <= nres + ly_valid + c_valid;
    end
endmodule
