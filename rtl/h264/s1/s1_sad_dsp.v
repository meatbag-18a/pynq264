// s1_sad_dsp: thin wrapper of one DSP48E1 as four independent 12-bit lanes (USE_SIMD FOUR12,
// no multiplier) for s1_sad64's `SAD_DSP` variant (docs/phases/07-results.md, "Area pass
// (agent C)"). Lane k at [12k +: 12]:
//   SUB = 1:  p = c - ab   (ALUMODE 0011: Z - (X + Y + CIN), Z = C, X = A:B, Y = 0)
//   SUB = 0:  p = c + ab   (ALUMODE 0000)
// each modulo 2^12, no carry between lanes. REG = 0: fully combinational (every register
// off); REG = 1: A, B and C registered once (AREG = BREG = CREG = 1) and P registered
// (PREG = 1): two clocks, as an input flop stage and an output flop stage in fabric would be.
// No reset, clock enables tied high. OPMODE / ALUMODE / INMODE / CARRYINSEL are constants
// (their registers off).
`timescale 1ps / 1ps
module s1_sad_dsp #(
    parameter SUB = 1,
    parameter REG = 0
) (
    input         clk,
    input  [47:0] ab,
    input  [47:0] c,
    output [47:0] p
);
    localparam integer R = REG ? 1 : 0;
    wire [47:0] p_w;
    DSP48E1 #(
        .USE_SIMD("FOUR12"), .USE_MULT("NONE"), .USE_DPORT("FALSE"),
        .AREG(R), .ACASCREG(R), .BREG(R), .BCASCREG(R), .CREG(R), .PREG(R),
        .MREG(0), .ADREG(0), .DREG(0),
        .OPMODEREG(0), .ALUMODEREG(0), .INMODEREG(0), .CARRYINREG(0), .CARRYINSELREG(0),
        .A_INPUT("DIRECT"), .B_INPUT("DIRECT"), .USE_PATTERN_DETECT("NO_PATDET")
    ) u_dsp (
        .CLK(clk),
        .A(ab[47:18]), .B(ab[17:0]), .C(c), .D(25'd0),
        .OPMODE(7'b0110011),                    // Z = C, Y = 0, X = A:B
        .ALUMODE(SUB ? 4'b0011 : 4'b0000),
        .INMODE(5'b00000), .CARRYIN(1'b0), .CARRYINSEL(3'b000),
        .CEA1(1'b1), .CEA2(1'b1), .CEB1(1'b1), .CEB2(1'b1), .CEC(1'b1), .CEP(1'b1),
        .CEM(1'b0), .CEAD(1'b0), .CED(1'b0), .CEALUMODE(1'b0), .CECTRL(1'b0),
        .CECARRYIN(1'b0), .CEINMODE(1'b0),
        .RSTA(1'b0), .RSTB(1'b0), .RSTC(1'b0), .RSTM(1'b0), .RSTP(1'b0), .RSTD(1'b0),
        .RSTCTRL(1'b0), .RSTALLCARRYIN(1'b0), .RSTALUMODE(1'b0), .RSTINMODE(1'b0),
        .ACIN(30'd0), .BCIN(18'd0), .PCIN(48'd0), .CARRYCASCIN(1'b0), .MULTSIGNIN(1'b0),
        .P(p_w), .PCOUT(), .ACOUT(), .BCOUT(), .CARRYOUT(), .CARRYCASCOUT(), .MULTSIGNOUT(),
        .OVERFLOW(), .UNDERFLOW(), .PATTERNDETECT(), .PATTERNBDETECT()
    );
    assign p = p_w;
endmodule
