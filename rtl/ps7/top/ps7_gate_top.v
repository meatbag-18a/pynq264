// PS/PL gate (Phase 0 §3 "Blinky with PS7"; audio-mechanic's Gate A): PS7 + the register block
// on M_AXI_GP0. Shows how far the board got without software:
//   LD3 blinks from the 125 MHz PL clock -> bitstream loaded
//   LD2 blinks from PS FCLK0            -> ps7_init ran and FCLK0 is enabled
//   LD1, LD0, RGB LD4/LD5               -> written by the PS through GP0 (LEDS register)
// Run: jtag/bringup.sh gate (ps7_init over JTAG, load, post_config, register checks).
`default_nettype none
module ps7_gate_top (
    input  wire       sysclk,
    input  wire [3:0] btn,
    input  wire [1:0] sw,
    output wire [3:0] led,
    output wire [5:0] rgb       // {LD5 r,g,b, LD4 r,g,b} as in constraints/pynq_z1_hdmi.xdc order
);
    reg [26:0] pl_ctr = 27'd0;
    always @(posedge sysclk) pl_ctr <= pl_ctr + 27'd1;

    wire        aclk, aresetn;
    wire [11:0] awid, arid, bid, rid;
    wire [31:0] awaddr, araddr, wdata, rdata;
    wire [3:0]  awlen, arlen, wstrb;
    wire [1:0]  bresp, rresp;
    wire        awvalid, awready, wvalid, wready, wlast, bvalid, bready;
    wire        arvalid, arready, rvalid, rready, rlast;
    ps7_gp0 ps (.aclk(aclk), .aresetn(aresetn),
        .awid(awid), .awaddr(awaddr), .awlen(awlen), .awvalid(awvalid), .awready(awready),
        .wdata(wdata), .wstrb(wstrb), .wlast(wlast), .wvalid(wvalid), .wready(wready),
        .bid(bid), .bresp(bresp), .bvalid(bvalid), .bready(bready),
        .arid(arid), .araddr(araddr), .arlen(arlen), .arvalid(arvalid), .arready(arready),
        .rid(rid), .rdata(rdata), .rresp(rresp), .rlast(rlast), .rvalid(rvalid), .rready(rready));

    wire [7:0] leds;
    ps7_regs #(.VERSION(32'h0000_0001)) regs (.aclk(aclk), .aresetn(aresetn),
        .awid(awid), .awaddr(awaddr), .awlen(awlen), .awvalid(awvalid), .awready(awready),
        .wdata(wdata), .wstrb(wstrb), .wlast(wlast), .wvalid(wvalid), .wready(wready),
        .bid(bid), .bresp(bresp), .bvalid(bvalid), .bready(bready),
        .arid(arid), .araddr(araddr), .arlen(arlen), .arvalid(arvalid), .arready(arready),
        .rid(rid), .rdata(rdata), .rresp(rresp), .rlast(rlast), .rvalid(rvalid), .rready(rready),
        .btn(btn), .sw(sw), .leds(leds));

    reg [26:0] ps_ctr = 27'd0;
    always @(posedge aclk) ps_ctr <= ps_ctr + 27'd1;
    // RGB LEDs dimmed to 1/16 duty (full drive is very bright)
    wire dim = (ps_ctr[3:0] == 4'd0);
    assign led = {pl_ctr[26], ps_ctr[26], leds[1:0]};
    // rgb[0]=LD4 b (L15), [1]=LD4 g, [2]=LD4 r, [3]=LD5 b, [4]=LD5 g, [5]=LD5 r
    assign rgb = leds[7:2] & {6{dim}};
endmodule
`default_nettype wire
