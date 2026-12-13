// Bench top for enc_cdc_bus: two unrelated clocks.
`timescale 1ps / 1ps
module cdc_tb (
    input  wire        sclk,
    input  wire [35:0] d,
    input  wire        dclk,
    input  wire        clr,
    output wire [35:0] q
);
    enc_cdc_bus #(.W(36), .RST(36'd26)) dut (.sclk(sclk), .d(d), .dclk(dclk), .clr(clr), .q(q));
endmodule
