// Clock-domain crossing helpers of the mode A encoder half (rtl/enc/).
//
// enc_sync     two flops per bit, for single-bit levels, toggles and Gray codes.
// enc_cdc_bus  a W-bit value that may change at any time in the source clock follows into
//              the destination clock, whole (never torn): the source copies `d` into a hold
//              register and toggles `req` when it differs from the last value sent and no
//              transfer is open; the destination takes the hold register when it sees the
//              toggle (the hold register has been stable for two destination clocks by
//              then) and toggles `ack` back. Latency about 3 destination + 3 source clocks;
//              intermediate values are skipped. `clr` (destination clock) sets q to RST;
//              the source resends when d differs from its hold register, so after a clear
//              the caller changes d (or it already equals RST).
`default_nettype none
module enc_sync #(
    parameter integer W = 1,
    parameter [W-1:0] RST = {W{1'b0}}
) (
    input  wire         clk,
    input  wire [W-1:0] d,
    output wire [W-1:0] q
);
    (* ASYNC_REG = "TRUE" *) reg [W-1:0] s1 = RST;
    (* ASYNC_REG = "TRUE" *) reg [W-1:0] s2 = RST;
    always @(posedge clk) begin
        s1 <= d;
        s2 <= s1;
    end
    assign q = s2;
endmodule

module enc_cdc_bus #(
    parameter integer W = 8,
    parameter [W-1:0] RST = {W{1'b0}}
) (
    input  wire         sclk,
    input  wire [W-1:0] d,
    input  wire         dclk,
    input  wire         clr,          // dclk: q <= RST
    output reg  [W-1:0] q = RST
);
    reg  [W-1:0] hold = RST;
    reg          req = 1'b0, ack = 1'b0;
    wire         ack_s, req_s;
    enc_sync sa (.clk(sclk), .d(ack), .q(ack_s));
    enc_sync sr (.clk(dclk), .d(req), .q(req_s));
    always @(posedge sclk)
        if (req == ack_s && d != hold) begin
            hold <= d;
            req  <= ~req;
        end
    always @(posedge dclk) begin
        if (req_s != ack) begin
            q   <= hold;
            ack <= req_s;
        end
        if (clr) q <= RST;
    end
endmodule
`default_nettype wire
