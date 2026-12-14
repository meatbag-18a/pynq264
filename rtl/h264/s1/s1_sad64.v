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
//
// `SAD_DSP` (define; default off = the fabric version above): the 64
// subtractors run in 16 DSP48E1s as 12-bit SIMD lanes (c - ab, combinational,
// in the same clock as before), and stage 2 in 4 DSP48E1s per unit: lane =
// {p01, c} + {p23, c} = 2 (p01 + p23 + c), with d1 / c1 as the DSP's A/B/C
// registers and q2 as its P register (s1_sad_dsp.v). Same results, same
// latency (docs/phases/07-results.md, "Area pass (agent C)").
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
    reg  [15:0]  e1, e2;            // row quad m: s of sample 4m + 3 (left over for stage 3)
    reg          v1, v2, v3;
    reg  [TW-1:0] t1, t2, t3;
    reg  [47:0]  g3;
    integer i, k;
    wire [287:0] pr;                // pair j: |a0 - b0| + |a1 - b1| - s1
    wire [31:0]  ps1;               // pair j: s1, the borrow of sample 2j + 1
    wire [575:0] w;                 // sample n: a - b (9 bit, [8] = borrow) at [9n +: 9]
    genvar g;
`ifdef SAD_DSP
    // stage 1 subtractors: DSP m, lane l = sample 4m + l: c - ab = {4'b0, a} - {4'b0, b}
    generate
        for (g = 0; g < 16; g = g + 1) begin : sd
            wire [47:0] sa, sb, sp;
            genvar l;
            for (l = 0; l < 4; l = l + 1) begin : ln
                assign sa[12*l +: 12] = {4'd0, in_a[8*(4*g + l) +: 8]};
                assign sb[12*l +: 12] = {4'd0, in_b[8*(4*g + l) +: 8]};
                assign w[9*(4*g + l) +: 9] = sp[12*l +: 9];
            end
            s1_sad_dsp #(.SUB(1), .REG(0)) u_d (.clk(clk), .ab(sb), .c(sa), .p(sp));
        end
    endgenerate
`else
    generate
        for (g = 0; g < 64; g = g + 1) begin : sf
            assign w[9*g +: 9] = {1'b0, in_a[8*g +: 8]} - {1'b0, in_b[8*g +: 8]};
        end
    endgenerate
`endif
    generate
        for (g = 0; g < 32; g = g + 1) begin : pa
            wire [8:0] w0 = w[9*(2*g) +: 9];
            wire [8:0] w1 = w[9*(2*g + 1) +: 9];
`ifdef SAD_DSP
            s1_sad_pair #(.D0_DIRECT(1)) u_p (.d0(w0[7:0]), .s0(w0[8]), .d1(w1[7:0]), .s1(w1[8]), .p(pr[9*g +: 9]));
`else
            s1_sad_pair u_p (.d0(w0[7:0]), .s0(w0[8]), .d1(w1[7:0]), .s1(w1[8]), .p(pr[9*g +: 9]));
`endif
            assign ps1[g] = w1[8];
        end
    endgenerate
    // stage 2 (row quad i = pairs 2i, 2i + 1): q2[10i +: 10] = p01 + p23 + c, c = s1 of pair 2i
`ifdef SAD_DSP
    wire [159:0] q2;                // 16 x 10 bit: row r, group k at [10(4r + k)]
    generate
        for (g = 0; g < 4; g = g + 1) begin : qd
            wire [47:0] x, y, z;
            genvar l;
            for (l = 0; l < 4; l = l + 1) begin : ln
                // lane: {p01, c} + {p23, c} = 2 (p01 + p23 + c) < 2^11
                assign x[12*l +: 12] = {2'd0, pr[9*(2*(4*g + l)) +: 9], ps1[2*(4*g + l)]};
                assign y[12*l +: 12] = {2'd0, pr[9*(2*(4*g + l) + 1) +: 9], ps1[2*(4*g + l)]};
                assign q2[10*(4*g + l) +: 10] = z[12*l + 1 +: 10];
            end
            s1_sad_dsp #(.SUB(0), .REG(1)) u_d (.clk(clk), .ab(x), .c(y), .p(z));
        end
    endgenerate
`else
    reg  [287:0] d1;                // 32 x 9 bit pair sums: pair j = samples 2j, 2j + 1
    reg  [15:0]  c1;                // row quad m: s of sample 4m + 1 (stage-2 carry-in)
    reg  [159:0] q2;                // 16 x 10 bit: row r, group k at [10(4r + k)]
    reg  [9:0]   qs;
    integer i2, r2, k2;             // (own loop variables: one driver per always block)
    always @(posedge clk) begin
        d1 <= pr;
        for (i2 = 0; i2 < 16; i2 = i2 + 1)
            c1[i2] <= ps1[2*i2];
        for (r2 = 0; r2 < 4; r2 = r2 + 1)
            for (k2 = 0; k2 < 4; k2 = k2 + 1) begin
                i2 = 4*r2 + k2;     // row quad: pairs 2i, 2i + 1
                qs = {1'b0, d1[9*(2*i2) +: 9]} + {1'b0, d1[9*(2*i2 + 1) +: 9]} + c1[i2];
                q2[10*i2 +: 10] <= qs;
            end
    end
`endif
    reg  [11:0] gs;
`ifdef SAD_DSP
    // stage 3 as two kept row-pair sums, then their sum (+ the last two s bits): with q2 from
    // the DSPs, the single 8-operand sum mapped one LUT level deeper than the fabric version's
    // (4 against 3); this form maps to 3 (docs/phases/07-results.md, "Area pass (agent C)")
    wire [47:0] g3n;
    generate
        for (g = 0; g < 4; g = g + 1) begin : s3
            (* keep *) wire [10:0] s01 = q2[10*g +: 10] + q2[10*(4 + g) +: 10] + e2[g];
            (* keep *) wire [10:0] s23 = q2[10*(8 + g) +: 10] + q2[10*(12 + g) +: 10] + e2[4 + g];
            assign g3n[12*g +: 12] = s01 + s23 + e2[8 + g] + e2[12 + g];
        end
    endgenerate
`endif
    always @(posedge clk) begin
        v1 <= !rst && in_valid;
        v2 <= !rst && v1;
        v3 <= !rst && v2;
        out_valid <= !rst && v3;
        t1 <= in_tag; t2 <= t1; t3 <= t2; out_tag <= t3;
        for (i = 0; i < 16; i = i + 1)
            e1[i] <= ps1[2*i + 1];
        e2 <= e1;
`ifdef SAD_DSP
        g3 <= g3n;
`else
        for (k = 0; k < 4; k = k + 1) begin
            gs = q2[10*k +: 10] + q2[10*(4 + k) +: 10] + q2[10*(8 + k) +: 10] + q2[10*(12 + k) +: 10]
               + e2[k] + e2[4 + k] + e2[8 + k] + e2[12 + k];
            g3[12*k +: 12] <= gs;
        end
`endif
        out_grp <= g3;
        out_total <= g3[11:0] + g3[23:12] + g3[35:24] + g3[47:36];
    end
endmodule

// s1_sad_pair: p = (d0 ^ {8{s0}}) + (d1 ^ {8{s1}}) + s0, 9 bit (with d the
// low 8 bits of a - b and s its borrow: |a0 - b0| + |a1 - b1| - s1). One
// CARRY4 chain: S = LUT4 d0 ^ s0 ^ d1 ^ s1, DI = LUT2 d0 ^ s0 (the packer
// puts it in the same site's 5LUT), carry-in s0; position 8 gives the
// carry-out. Behavioral in simulation.
module s1_sad_pair #(
    parameter D0_DIRECT = 0         // 1: d0[0] / d1[0] are plain signals (SAD_DSP: DSP outputs)
) (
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
    // (D0_DIRECT: the same functions of d[0] itself; XOR4 is unchanged by the two inversions,
    // the DI XNOR of ~d0[0] is the XOR of d0[0].)
    generate if (D0_DIRECT) begin : b0d
        LUT4 #(.INIT(16'h6996)) u_s0 (.I0(d0[0]), .I1(s0), .I2(d1[0]), .I3(s1), .O(s[0]));
        LUT2 #(.INIT(4'h6)) u_di0 (.I0(d0[0]), .I1(s0), .O(di[0]));
    end else begin : b0i
        LUT4 #(.INIT(16'h6996)) u_s0 (.I0(~d0[0]), .I1(s0), .I2(~d1[0]), .I3(s1), .O(s[0]));
        LUT2 #(.INIT(4'h9)) u_di0 (.I0(~d0[0]), .I1(s0), .O(di[0]));
    end endgenerate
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
