// HP0 probe (Phase 5 F1): Gate A (ps7_gate_top's registers and LEDs) plus
//   - an S_AXI_HP0 pattern writer (hp0_probe, GP0 0x43C01000),
//   - the capture engine (cap_audio, GP0 0x43C00000) fed by a synthetic audio stream
//     (cap_testsrc), so sw/pump's capture code can run on the board before the HDMI
//     capture top exists,
//   - IRQF2P[0] = the capture engine's index-FIFO interrupt.
// HP0 is clocked by FCLK0 (100 MHz), like GP0.
//   LD3 blinks from the 125 MHz PL clock -> bitstream loaded
//   LD2 blinks from PS FCLK0            -> ps7_init ran and FCLK0 is enabled
//   LD1, LD0, RGB LD4/LD5               -> written by the PS through GP0 (LEDS register),
//                                          except LD5 blue = capture engine owns HP0 and the
//                                          test source runs
// Run: jtag/bringup.sh hp0 (ps7_init with DDR, load, post_config, Gate A checks, HP0 tests).
`default_nettype none
module ps7_hp0_probe_top (
    input  wire       sysclk,
    input  wire [3:0] btn,
    input  wire [1:0] sw,
    output wire [3:0] led,
    output wire [5:0] rgb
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
    wire [31:0] hp_awaddr;
    wire [3:0]  hp_awlen, hp_awcache;
    wire [2:0]  hp_awprot;
    wire        hp_awvalid, hp_awready, hp_wlast, hp_wvalid, hp_wready, hp_bvalid, hp_bready;
    wire [63:0] hp_wdata;
    wire [7:0]  hp_wstrb, hp_wcount;
    wire [5:0]  hp_wacount, hp_bid;
    wire [1:0]  hp_bresp;
    wire        irq, cap_active;
    ps7_axi ps (.aclk(aclk), .aresetn(aresetn),
        .awid(awid), .awaddr(awaddr), .awlen(awlen), .awvalid(awvalid), .awready(awready),
        .wdata(wdata), .wstrb(wstrb), .wlast(wlast), .wvalid(wvalid), .wready(wready),
        .bid(bid), .bresp(bresp), .bvalid(bvalid), .bready(bready),
        .arid(arid), .araddr(araddr), .arlen(arlen), .arvalid(arvalid), .arready(arready),
        .rid(rid), .rdata(rdata), .rresp(rresp), .rlast(rlast), .rvalid(rvalid), .rready(rready),
        .hp_awid(6'd0), .hp_awaddr(hp_awaddr), .hp_awlen(hp_awlen), .hp_awcache(hp_awcache),
        .hp_awprot(hp_awprot), .hp_awvalid(hp_awvalid), .hp_awready(hp_awready),
        .hp_wid(6'd0), .hp_wdata(hp_wdata), .hp_wstrb(hp_wstrb), .hp_wlast(hp_wlast),
        .hp_wvalid(hp_wvalid), .hp_wready(hp_wready),
        .hp_bid(hp_bid), .hp_bresp(hp_bresp), .hp_bvalid(hp_bvalid), .hp_bready(hp_bready),
        .hp_wcount(hp_wcount), .hp_wacount(hp_wacount), .irq(irq));

    wire [7:0] leds;
    hp0_probe_sys #(.VERSION(32'h0000_0002)) sys (.aclk(aclk), .aresetn(aresetn),
        .awid(awid), .awaddr(awaddr), .awlen(awlen), .awvalid(awvalid), .awready(awready),
        .wdata(wdata), .wstrb(wstrb), .wlast(wlast), .wvalid(wvalid), .wready(wready),
        .bid(bid), .bresp(bresp), .bvalid(bvalid), .bready(bready),
        .arid(arid), .araddr(araddr), .arlen(arlen), .arvalid(arvalid), .arready(arready),
        .rid(rid), .rdata(rdata), .rresp(rresp), .rlast(rlast), .rvalid(rvalid), .rready(rready),
        .hp_awaddr(hp_awaddr), .hp_awlen(hp_awlen), .hp_awcache(hp_awcache), .hp_awprot(hp_awprot),
        .hp_awvalid(hp_awvalid), .hp_awready(hp_awready), .hp_wdata(hp_wdata), .hp_wstrb(hp_wstrb),
        .hp_wlast(hp_wlast), .hp_wvalid(hp_wvalid), .hp_wready(hp_wready), .hp_bresp(hp_bresp),
        .hp_bvalid(hp_bvalid), .hp_bready(hp_bready), .hp_wcount(hp_wcount), .hp_wacount(hp_wacount),
        .irq(irq), .btn(btn), .sw(sw), .leds(leds), .cap_active(cap_active));

    reg [26:0] ps_ctr = 27'd0;
    always @(posedge aclk) ps_ctr <= ps_ctr + 27'd1;
    wire dim = (ps_ctr[3:0] == 4'd0);            // RGB LEDs at 1/16 duty
    assign led = {pl_ctr[26], ps_ctr[26], leds[1:0]};
    // rgb[0]=LD4 b, [1]=LD4 g, [2]=LD4 r, [3]=LD5 b, [4]=LD5 g, [5]=LD5 r
    assign rgb = {leds[7:6], leds[5] | cap_active, leds[4:2]} & {6{dim}};
endmodule
`default_nettype wire
