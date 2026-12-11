// s1_sad64: the S1 64-PE SAD unit (Phase 6b R3; docs/h264-core.md
// sections 1, 2: 4 rows x 16 samples per cycle, shared by the intra cost
// generators now and by ME later, D3).
//
// One request per cycle: 64 sample pairs (a, b), sample p = 16 r + c (row r
// 0..3, column c 0..15) at [8p +: 8], and a tag. Out, a fixed pipeline later
// with the tag: the SAD of each 4x4 group (columns 4k..4k+3, rows 0..3) and
// the total. No back-pressure: the requester (the S1 sequencer) owns the
// unit and consumes results as they come (tagged, so it needs no knowledge
// of the latency).
//
// Pipeline, every arrow a register (timing first, D9):
//   |a - b| (64 x 8 bit) -> 16 row-quad sums (4 samples, 10 bit)
//   -> 4 group sums (16 samples, 12 bit) -> total (14 bit)
`timescale 1ps / 1ps
module s1_sad64 #(
    parameter TW = 8                // tag width
) (
    input             clk,
    input             rst,
    input             in_valid,
    input  [511:0]    in_a,
    input  [511:0]    in_b,
    input  [TW-1:0]   in_tag,
    output reg        out_valid,
    output reg [47:0] out_grp,      // group k SAD at [12k +: 12]
    output reg [13:0] out_total,
    output reg [TW-1:0] out_tag
);
    reg  [511:0] d1;
    reg          v1, v2, v3;
    reg  [TW-1:0] t1, t2, t3;
    reg  [159:0] q2;                // 16 x 10 bit: row r, group k at [10(4r + k)]
    reg  [47:0]  g3;
    integer i, r, k;
    reg  [8:0]  df;
    reg  [9:0]  qs;
    reg  [11:0] gs;
    always @(posedge clk) begin
        v1 <= !rst && in_valid;
        v2 <= !rst && v1;
        v3 <= !rst && v2;
        out_valid <= !rst && v3;
        t1 <= in_tag; t2 <= t1; t3 <= t2; out_tag <= t3;
        for (i = 0; i < 64; i = i + 1) begin
            df = {1'b0, in_a[8*i +: 8]} - {1'b0, in_b[8*i +: 8]};
            d1[8*i +: 8] <= (df[7:0] ^ {8{df[8]}}) + df[8];     // |a - b|
        end
        for (r = 0; r < 4; r = r + 1)
            for (k = 0; k < 4; k = k + 1) begin
                qs = d1[8*(16*r + 4*k) +: 8] + d1[8*(16*r + 4*k + 1) +: 8]
                   + d1[8*(16*r + 4*k + 2) +: 8] + d1[8*(16*r + 4*k + 3) +: 8];
                q2[10*(4*r + k) +: 10] <= qs;
            end
        for (k = 0; k < 4; k = k + 1) begin
            gs = q2[10*k +: 10] + q2[10*(4 + k) +: 10] + q2[10*(8 + k) +: 10] + q2[10*(12 + k) +: 10];
            g3[12*k +: 12] <= gs;
        end
        out_grp <= g3;
        out_total <= g3[11:0] + g3[23:12] + g3[35:24] + g3[47:36];
    end
endmodule
