// Index RAM of the encoder: 2^AW x 32 bits, written in the core clock, read (registered)
// in FCLK0 by the register block. Maps to one RAMB18 (512 x 32: 32 entries of 16 words).
`default_nettype none
module enc_idxram #(
    parameter integer AW = 9
) (
    input  wire          wclk,
    input  wire          we,
    input  wire [AW-1:0] waddr,
    input  wire [31:0]   wdata,
    input  wire          rclk,
    input  wire [AW-1:0] raddr,
    output reg  [31:0]   rdata
);
    (* ram_style = "block" *) reg [31:0] mem [0:(1<<AW)-1];
    always @(posedge wclk)
        if (we) mem[waddr] <= wdata;
    always @(posedge rclk)
        rdata <= mem[raddr];
endmodule
`default_nettype wire
