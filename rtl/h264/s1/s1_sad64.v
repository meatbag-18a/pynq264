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
//   |a - b| pair sums (32 x 9 bit) -> 16 row-quad sums (4 samples, 10 bit)
//   -> 4 group sums (16 samples, 12 bit) -> total (14 bit)
//
// Carry positions (Phase 7, docs/phases/07-results.md "Carry chains"): with
// df = a - b and s its borrow, |a - b| = (df ^ {8{s}}) + s. No chain does the
// "+ s" on its own: the XOR folds into the S LUT of the adder that takes
// df ^ s as an operand, and each s goes in as a carry-in. Per row quad
// (samples 0..3, pairs 01 and 23):
//   stage 1  p01 = (df0 ^ s0) + (df1 ^ s1) + s0       (p23 likewise, + s2)
//   stage 2  qs  = p01 + p23 + s1                     (carry-in)
//   stage 3  gs  = sum of the 4 qs of group k + their 4 left-over s3
// Same results and latency as the plain |a - b| -> sums form. The stage-1
// pair adder is s1_sad_pair (below): explicit LUTs and CARRY4s, so that
// each S is one LUT4 behind the borrows (abc9 otherwise builds some S from
// the DI XOR, a second LUT level).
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
    reg  [287:0] d1;                // 32 x 9 bit pair sums: pair j = samples 2j, 2j + 1
    reg  [15:0]  c1;                // row quad m: s of sample 4m + 1 (stage-2 carry-in)
    reg  [15:0]  e1, e2;            // row quad m: s of sample 4m + 3 (left over for stage 3)
    reg          v1, v2, v3;
    reg  [TW-1:0] t1, t2, t3;
    reg  [159:0] q2;                // 16 x 10 bit: row r, group k at [10(4r + k)]
    reg  [47:0]  g3;
    integer i, r, k;
    wire [287:0] pr;                // pair j: |a0 - b0| + |a1 - b1| - s1
    wire [31:0]  ps1;               // pair j: s1, the borrow of sample 2j + 1
    genvar g;
    generate
        for (g = 0; g < 32; g = g + 1) begin : pa
            wire [8:0] w0 = {1'b0, in_a[16*g +: 8]} - {1'b0, in_b[16*g +: 8]};
            wire [8:0] w1 = {1'b0, in_a[16*g + 8 +: 8]} - {1'b0, in_b[16*g + 8 +: 8]};
            s1_sad_pair u_p (.d0(w0[7:0]), .s0(w0[8]), .d1(w1[7:0]), .s1(w1[8]), .p(pr[9*g +: 9]));
            assign ps1[g] = w1[8];
        end
    endgenerate
    reg  [9:0]  qs;
    reg  [11:0] gs;
    always @(posedge clk) begin
        v1 <= !rst && in_valid;
        v2 <= !rst && v1;
        v3 <= !rst && v2;
        out_valid <= !rst && v3;
        t1 <= in_tag; t2 <= t1; t3 <= t2; out_tag <= t3;
        d1 <= pr;
        for (i = 0; i < 16; i = i + 1) begin
            c1[i] <= ps1[2*i];
            e1[i] <= ps1[2*i + 1];
        end
        e2 <= e1;
        for (r = 0; r < 4; r = r + 1)
            for (k = 0; k < 4; k = k + 1) begin
                i = 4*r + k;        // row quad: pairs 2i, 2i + 1
                qs = {1'b0, d1[9*(2*i) +: 9]} + {1'b0, d1[9*(2*i + 1) +: 9]} + c1[i];
                q2[10*i +: 10] <= qs;
            end
        for (k = 0; k < 4; k = k + 1) begin
            gs = q2[10*k +: 10] + q2[10*(4 + k) +: 10] + q2[10*(8 + k) +: 10] + q2[10*(12 + k) +: 10]
               + e2[k] + e2[4 + k] + e2[8 + k] + e2[12 + k];
            g3[12*k +: 12] <= gs;
        end
        out_grp <= g3;
        out_total <= g3[11:0] + g3[23:12] + g3[35:24] + g3[47:36];
    end
endmodule

// s1_sad_pair: p = (d0 ^ {8{s0}}) + (d1 ^ {8{s1}}) + s0, 9 bit (with d the
// low 8 bits of a - b and s its borrow: |a0 - b0| + |a1 - b1| - s1). One
// CARRY4 chain: S = LUT4 d0 ^ s0 ^ d1 ^ s1, DI = LUT2 d0 ^ s0 (the packer
// puts it in the same site's 5LUT), carry-in s0; position 8 gives the
// carry-out. Behavioral in simulation.
module s1_sad_pair (
    input  [7:0] d0,
    input        s0,
    input  [7:0] d1,
    input        s1,
    output [8:0] p
);
`ifdef SYNTHESIS
    wire [11:0] s, di, o, co;
    genvar j;
    generate
        for (j = 1; j < 8; j = j + 1) begin : b
            LUT4 #(.INIT(16'h6996)) u_s (.I0(d0[j]), .I1(s0), .I2(d1[j]), .I3(s1), .O(s[j]));
            LUT2 #(.INIT(4'h6)) u_di (.I0(d0[j]), .I1(s0), .O(di[j]));
        end
    endgenerate
    // Bit 0 reads ~d[0] = a[0] XNOR b[0], which is the subtractor's own S[0]
    // LUT: d[0] itself would cost a separate LUT2 (it is not a chain output).
    LUT4 #(.INIT(16'h6996)) u_s0 (.I0(~d0[0]), .I1(s0), .I2(~d1[0]), .I3(s1), .O(s[0]));
    LUT2 #(.INIT(4'h9)) u_di0 (.I0(~d0[0]), .I1(s0), .O(di[0]));
    assign s[11:8] = 4'b0;
    assign di[11:8] = 4'b0;
    CARRY4 u_c0 (.CI(1'b0), .CYINIT(s0), .DI(di[3:0]), .S(s[3:0]), .O(o[3:0]), .CO(co[3:0]));
    CARRY4 u_c1 (.CI(co[3]), .CYINIT(1'b0), .DI(di[7:4]), .S(s[7:4]), .O(o[7:4]), .CO(co[7:4]));
    CARRY4 u_c2 (.CI(co[7]), .CYINIT(1'b0), .DI(di[11:8]), .S(s[11:8]), .O(o[11:8]), .CO(co[11:8]));
    assign p = o[8:0];
`else
    assign p = {1'b0, d0 ^ {8{s0}}} + {1'b0, d1 ^ {8{s1}}} + s0;
`endif
endmodule
