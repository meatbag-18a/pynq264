// PS side of the Phase 5 capture top (instantiated by hdmi_rx_board #(.CAPTURE(1))): PS7
// (ps7_axi: FCLK0, M_AXI_GP0, S_AXI_HP0, IRQF2P[0]) + GP0 split (Gate A's ps7_regs at
// 0x40000000, the capture engine at 0x43C00000) + cap_audio, whose input is the audio
// FIFO's read stream in this module's clock (`aclk` = FCLK0, an output: the audio FIFO's
// read side runs on it). Register map: docs/capture-interface.md, sw/pump/capture_regs.h.
// DEBUG = 0 (mode A): no Gate A registers (the whole GP0 window goes to the capture
// engine, which aliases every 256 bytes) and no capture statistics (cap_audio STATS = 0).
// STATUS = 1: the bring-up status words `st` (rtl/hdmi/hdmi_gp0_status.v) read at the capture
// engine's 0x58-0x64 (cap_audio EXT_ST); a write to 0x58 toggles st_clr.
`default_nettype none
module ps7_capture #(
    parameter [31:0] VERSION = 32'h0000_0003,
    parameter integer DEBUG  = 1,
    parameter integer STATUS = 0
) (
    output wire        aclk,
    input  wire        s_valid,
    input  wire [63:0] s_data,
    output wire        s_ready,
    input  wire [32:0] pts_gray,     // hdmi_audio's 90 kHz PTS (sysclk), Gray code
    input  wire [3:0]  btn,
    input  wire [127:0] st,          // STATUS: slow levels from any clock
    output wire        st_clr
);
    wire        aresetn;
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
    wire        irq;
    wire [32:0] pts_now;
    pts_sync ptsy (.clk(aclk), .gray(pts_gray), .pts(pts_now));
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

    wire [11:0] a_awid, a_arid;  wire [31:0] a_awaddr, a_araddr;  wire [3:0] a_awlen, a_arlen;
    wire [1:0]  a_awvalid, a_awready, a_wvalid, a_wready, a_bvalid, a_bready, a_arvalid, a_arready;
    wire [1:0]  a_rvalid, a_rready, a_rlast;
    wire [31:0] a_wdata;  wire [3:0] a_wstrb;  wire a_wlast;
    wire [23:0] a_bid, a_rid;  wire [3:0] a_bresp, a_rresp;  wire [63:0] a_rdata;
    gp0_split #(.S1_MASK(DEBUG ? 32'h3FFF_0000 : 32'h0), .S1_MATCH(DEBUG ? 32'h03C0_0000 : 32'h0)) split (.aclk(aclk), .aresetn(aresetn),
        .m_awid(awid), .m_awaddr(awaddr), .m_awlen(awlen), .m_awvalid(awvalid), .m_awready(awready),
        .m_wdata(wdata), .m_wstrb(wstrb), .m_wlast(wlast), .m_wvalid(wvalid), .m_wready(wready),
        .m_bid(bid), .m_bresp(bresp), .m_bvalid(bvalid), .m_bready(bready),
        .m_arid(arid), .m_araddr(araddr), .m_arlen(arlen), .m_arvalid(arvalid), .m_arready(arready),
        .m_rid(rid), .m_rdata(rdata), .m_rresp(rresp), .m_rlast(rlast), .m_rvalid(rvalid), .m_rready(rready),
        .s_awid(a_awid), .s_awaddr(a_awaddr), .s_awlen(a_awlen), .s_awvalid(a_awvalid), .s_awready(a_awready),
        .s_wdata(a_wdata), .s_wstrb(a_wstrb), .s_wlast(a_wlast), .s_wvalid(a_wvalid), .s_wready(a_wready),
        .s_bid(a_bid), .s_bresp(a_bresp), .s_bvalid(a_bvalid), .s_bready(a_bready),
        .s_arid(a_arid), .s_araddr(a_araddr), .s_arlen(a_arlen), .s_arvalid(a_arvalid), .s_arready(a_arready),
        .s_rid(a_rid), .s_rdata(a_rdata), .s_rresp(a_rresp), .s_rlast(a_rlast), .s_rvalid(a_rvalid),
        .s_rready(a_rready));

    generate if (DEBUG) begin : gatea
    ps7_regs #(.VERSION(VERSION)) regs (.aclk(aclk), .aresetn(aresetn),
        .awid(a_awid), .awaddr(a_awaddr), .awlen(a_awlen), .awvalid(a_awvalid[0]), .awready(a_awready[0]),
        .wdata(a_wdata), .wstrb(a_wstrb), .wlast(a_wlast), .wvalid(a_wvalid[0]), .wready(a_wready[0]),
        .bid(a_bid[11:0]), .bresp(a_bresp[1:0]), .bvalid(a_bvalid[0]), .bready(a_bready[0]),
        .arid(a_arid), .araddr(a_araddr), .arlen(a_arlen), .arvalid(a_arvalid[0]), .arready(a_arready[0]),
        .rid(a_rid[11:0]), .rdata(a_rdata[31:0]), .rresp(a_rresp[1:0]), .rlast(a_rlast[0]),
        .rvalid(a_rvalid[0]), .rready(a_rready[0]), .btn(btn), .sw(2'b00), .leds());
    end else begin : nogatea
        // slave 0 is never selected (S1_MASK 0 matches every address)
        assign {a_awready[0], a_wready[0], a_bvalid[0], a_arready[0], a_rvalid[0], a_rlast[0]} = 6'd0;
        assign a_bid[11:0] = 12'd0;  assign a_bresp[1:0] = 2'd0;  assign a_rid[11:0] = 12'd0;
        assign a_rdata[31:0] = 32'd0;  assign a_rresp[1:0] = 2'd0;
    end endgenerate

    cap_audio #(.STATS(DEBUG), .EXT_ST(STATUS)) cap (.aclk(aclk), .aresetn(aresetn),
        .awid(a_awid), .awaddr(a_awaddr), .awlen(a_awlen), .awvalid(a_awvalid[1]), .awready(a_awready[1]),
        .wdata(a_wdata), .wstrb(a_wstrb), .wlast(a_wlast), .wvalid(a_wvalid[1]), .wready(a_wready[1]),
        .bid(a_bid[23:12]), .bresp(a_bresp[3:2]), .bvalid(a_bvalid[1]), .bready(a_bready[1]),
        .arid(a_arid), .araddr(a_araddr), .arlen(a_arlen), .arvalid(a_arvalid[1]), .arready(a_arready[1]),
        .rid(a_rid[23:12]), .rdata(a_rdata[63:32]), .rresp(a_rresp[3:2]), .rlast(a_rlast[1]),
        .rvalid(a_rvalid[1]), .rready(a_rready[1]),
        .s_valid(s_valid), .s_data(s_data), .s_ready(s_ready),
        .hp_awaddr(hp_awaddr), .hp_awlen(hp_awlen), .hp_awcache(hp_awcache), .hp_awprot(hp_awprot),
        .hp_awvalid(hp_awvalid), .hp_awready(hp_awready), .hp_wdata(hp_wdata), .hp_wstrb(hp_wstrb),
        .hp_wlast(hp_wlast), .hp_wvalid(hp_wvalid), .hp_wready(hp_wready), .hp_bresp(hp_bresp),
        .hp_bvalid(hp_bvalid), .hp_bready(hp_bready), .irq(irq), .pts_now(pts_now),
        .ext_st(st), .ext_clr(st_clr));
endmodule
`default_nettype wire
