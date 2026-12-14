// PS side of the mode A top (rtl/top/mode_a_top.v, with hdmi_rx_board #(.CAPTURE(2))): what
// ps7_capture.v is for the capture top, plus the encoder's ports.
//   PS7        FCLK0 (BUFG) -> aclk; M_AXI_GP0; S_AXI_HP0-3; IRQF2P[1:0]
//   gp0_split  0x43C1xxxx -> the encoder's register slave (enc_*, rtl/enc/enc_top.v);
//              everything else -> the audio capture engine (aliases every 256 bytes, as in
//              ps7_capture with DEBUG = 0: no Gate A registers)
//   cap_audio  audio capture engine exactly as ps7_capture builds it for mode A (STATS = 0,
//              EXT_ST = 1): audio FIFO read stream -> DDR ring on S_AXI_HP0, IRQF2P[0]
//   pts_sync   the 90 kHz PTS in aclk (pts_now), for both register blocks
//
// HP port plan (docs/frontend-interface.md, docs/encoder-interface.md):
//   HP0  aclk      W: audio ring (cap_audio)             R: unused
//   HP1  aclk      W: input frames (the video half)      R: unused
//   HP2  clk_core  W: NAL ring (enc_nalwr)               R: reference refill (enc_axird)
//   HP3  clk_core  W: reconstruction (enc_axiwr)         R: input frames (enc_feeder)
// Every stream has a channel set of its own. All AXI3, 64-bit (the AFI default after reset:
// the vendored ps7_init writes no AFI register), AxSIZE 8 bytes, INCR, IDs 0, QoS 0.
// AxCACHE / AxPROT of HP1-3 are `axi_cache` / `axi_prot` (the encoder's CTRL register; AxPROT
// bit 1 must be 0: ps7_init leaves all DDR secure and the DDRC refuses non-secure accesses).
// Unused PS7 inputs are tied to 0 by nextpnr-xilinx, as in ps7_axi.v.
`default_nettype none
module ps7_mode_a (
    output wire        aclk,         // FCLK0: 100 MHz after ps7_init, 90.91 MHz once the pump runs (sw/pump/clk.h FCLK0_HZ)
    output wire        aresetn,
    input  wire        clk_core,     // S_AXI_HP2 / HP3 clock
    // ---- audio capture (hdmi_rx_board CAPTURE = 2)
    input  wire        cap_valid,
    input  wire [63:0] cap_data,
    output wire        cap_ready,
    input  wire [32:0] pts_gray,
    input  wire [127:0] gp0_st,
    output wire        gp0_st_clr,
    output wire [32:0] pts_now,      // 90 kHz PTS in aclk
    // ---- encoder register slave (M_AXI_GP0, 0x43C10000)
    output wire [11:0] enc_awid,   output wire [31:0] enc_awaddr, output wire [3:0] enc_awlen,
    output wire        enc_awvalid, input wire        enc_awready,
    output wire [31:0] enc_wdata,  output wire [3:0]  enc_wstrb,  output wire       enc_wlast,
    output wire        enc_wvalid,  input wire        enc_wready,
    input  wire [11:0] enc_bid,    input  wire [1:0]  enc_bresp,  input  wire       enc_bvalid,
    output wire        enc_bready,
    output wire [11:0] enc_arid,   output wire [31:0] enc_araddr, output wire [3:0] enc_arlen,
    output wire        enc_arvalid, input wire        enc_arready,
    input  wire [11:0] enc_rid,    input  wire [31:0] enc_rdata,  input  wire [1:0] enc_rresp,
    input  wire        enc_rlast,  input  wire        enc_rvalid, output wire       enc_rready,
    input  wire        enc_irq,      // IRQF2P[1]
    input  wire [3:0]  axi_cache,
    input  wire [2:0]  axi_prot,
    // ---- HP1 write (aclk): input frames
    input  wire [31:0] hp1_awaddr, input wire [3:0] hp1_awlen, input wire hp1_awvalid,
    output wire        hp1_awready,
    input  wire [63:0] hp1_wdata,  input wire [7:0] hp1_wstrb, input wire hp1_wlast,
    input  wire        hp1_wvalid, output wire      hp1_wready,
    output wire [1:0]  hp1_bresp,  output wire      hp1_bvalid, input wire hp1_bready,
    // ---- HP2 (clk_core): reference refill reads, NAL ring writes
    input  wire [31:0] hp2_araddr, input wire [3:0] hp2_arlen, input wire hp2_arvalid,
    output wire        hp2_arready,
    output wire [63:0] hp2_rdata,  output wire [1:0] hp2_rresp, output wire hp2_rlast,
    output wire        hp2_rvalid, input wire       hp2_rready,
    input  wire [31:0] hp2_awaddr, input wire [3:0] hp2_awlen, input wire hp2_awvalid,
    output wire        hp2_awready,
    input  wire [63:0] hp2_wdata,  input wire       hp2_wlast, input wire hp2_wvalid,
    output wire        hp2_wready,
    output wire [1:0]  hp2_bresp,  output wire      hp2_bvalid, input wire hp2_bready,
    // ---- HP3 (clk_core): input-frame reads, reconstruction writes
    input  wire [31:0] hp3_araddr, input wire [3:0] hp3_arlen, input wire hp3_arvalid,
    output wire        hp3_arready,
    output wire [63:0] hp3_rdata,  output wire [1:0] hp3_rresp, output wire hp3_rlast,
    output wire        hp3_rvalid, input wire       hp3_rready,
    input  wire [31:0] hp3_awaddr, input wire [3:0] hp3_awlen, input wire hp3_awvalid,
    output wire        hp3_awready,
    input  wire [63:0] hp3_wdata,  input wire [7:0] hp3_wstrb, input wire hp3_wlast,
    input  wire        hp3_wvalid, output wire      hp3_wready,
    output wire [1:0]  hp3_bresp,  output wire      hp3_bvalid, input wire hp3_bready
);
    wire [11:0] awid, arid, bid, rid;
    wire [31:0] awaddr, araddr, wdata, rdata;
    wire [3:0]  awlen, arlen, wstrb;
    wire [1:0]  bresp, rresp;
    wire        awvalid, awready, wvalid, wready, wlast, bvalid, bready;
    wire        arvalid, arready, rvalid, rready, rlast;
    wire [31:0] hp0_awaddr;
    wire [3:0]  hp0_awlen, hp0_awcache;
    wire [2:0]  hp0_awprot;
    wire        hp0_awvalid, hp0_awready, hp0_wlast, hp0_wvalid, hp0_wready, hp0_bvalid, hp0_bready;
    wire [63:0] hp0_wdata;
    wire [7:0]  hp0_wstrb;
    wire [1:0]  hp0_bresp;
    wire        cap_irq;

    wire [3:0] fclk, fclk_resetn;
    BUFG fclk0_bufg (.I(fclk[0]), .O(aclk));

    (* keep *) PS7 ps7_i (
        .FCLKCLK       (fclk),
        .FCLKRESETN    (fclk_resetn),
        .MAXIGP0ACLK   (aclk),
        .MAXIGP0AWID   (awid),
        .MAXIGP0AWADDR (awaddr),
        .MAXIGP0AWLEN  (awlen),
        .MAXIGP0AWVALID(awvalid),
        .MAXIGP0AWREADY(awready),
        .MAXIGP0WDATA  (wdata),
        .MAXIGP0WSTRB  (wstrb),
        .MAXIGP0WLAST  (wlast),
        .MAXIGP0WVALID (wvalid),
        .MAXIGP0WREADY (wready),
        .MAXIGP0BID    (bid),
        .MAXIGP0BRESP  (bresp),
        .MAXIGP0BVALID (bvalid),
        .MAXIGP0BREADY (bready),
        .MAXIGP0ARID   (arid),
        .MAXIGP0ARADDR (araddr),
        .MAXIGP0ARLEN  (arlen),
        .MAXIGP0ARVALID(arvalid),
        .MAXIGP0ARREADY(arready),
        .MAXIGP0RID    (rid),
        .MAXIGP0RDATA  (rdata),
        .MAXIGP0RRESP  (rresp),
        .MAXIGP0RLAST  (rlast),
        .MAXIGP0RVALID (rvalid),
        .MAXIGP0RREADY (rready),

        // HP0: audio ring writes (as ps7_axi.v)
        .SAXIHP0ACLK   (aclk),
        .SAXIHP0AWID   (6'd0),
        .SAXIHP0AWADDR (hp0_awaddr),
        .SAXIHP0AWLEN  (hp0_awlen),
        .SAXIHP0AWSIZE (2'b11),
        .SAXIHP0AWBURST(2'b01),
        .SAXIHP0AWLOCK (2'b00),
        .SAXIHP0AWCACHE(hp0_awcache),
        .SAXIHP0AWPROT (hp0_awprot),
        .SAXIHP0AWQOS  (4'd0),
        .SAXIHP0AWVALID(hp0_awvalid),
        .SAXIHP0AWREADY(hp0_awready),
        .SAXIHP0WID    (6'd0),
        .SAXIHP0WDATA  (hp0_wdata),
        .SAXIHP0WSTRB  (hp0_wstrb),
        .SAXIHP0WLAST  (hp0_wlast),
        .SAXIHP0WVALID (hp0_wvalid),
        .SAXIHP0WREADY (hp0_wready),
        .SAXIHP0BRESP  (hp0_bresp),
        .SAXIHP0BVALID (hp0_bvalid),
        .SAXIHP0BREADY (hp0_bready),
        .SAXIHP0WRISSUECAP1EN(1'b0),
        .SAXIHP0ARVALID(1'b0),
        .SAXIHP0RREADY (1'b1),
        .SAXIHP0RDISSUECAP1EN(1'b0),

        // HP1: input-frame writes (video half)
        .SAXIHP1ACLK   (aclk),
        .SAXIHP1AWID   (6'd0),
        .SAXIHP1AWADDR (hp1_awaddr),
        .SAXIHP1AWLEN  (hp1_awlen),
        .SAXIHP1AWSIZE (2'b11),
        .SAXIHP1AWBURST(2'b01),
        .SAXIHP1AWLOCK (2'b00),
        .SAXIHP1AWCACHE(axi_cache),
        .SAXIHP1AWPROT (axi_prot),
        .SAXIHP1AWQOS  (4'd0),
        .SAXIHP1AWVALID(hp1_awvalid),
        .SAXIHP1AWREADY(hp1_awready),
        .SAXIHP1WID    (6'd0),
        .SAXIHP1WDATA  (hp1_wdata),
        .SAXIHP1WSTRB  (hp1_wstrb),
        .SAXIHP1WLAST  (hp1_wlast),
        .SAXIHP1WVALID (hp1_wvalid),
        .SAXIHP1WREADY (hp1_wready),
        .SAXIHP1BRESP  (hp1_bresp),
        .SAXIHP1BVALID (hp1_bvalid),
        .SAXIHP1BREADY (hp1_bready),
        .SAXIHP1WRISSUECAP1EN(1'b0),
        .SAXIHP1ARVALID(1'b0),
        .SAXIHP1RREADY (1'b1),
        .SAXIHP1RDISSUECAP1EN(1'b0),

        // HP2: reference refill reads, NAL ring writes
        .SAXIHP2ACLK   (clk_core),
        .SAXIHP2ARID   (6'd0),
        .SAXIHP2ARADDR (hp2_araddr),
        .SAXIHP2ARLEN  (hp2_arlen),
        .SAXIHP2ARSIZE (2'b11),
        .SAXIHP2ARBURST(2'b01),
        .SAXIHP2ARLOCK (2'b00),
        .SAXIHP2ARCACHE(axi_cache),
        .SAXIHP2ARPROT (axi_prot),
        .SAXIHP2ARQOS  (4'd0),
        .SAXIHP2ARVALID(hp2_arvalid),
        .SAXIHP2ARREADY(hp2_arready),
        .SAXIHP2RDATA  (hp2_rdata),
        .SAXIHP2RRESP  (hp2_rresp),
        .SAXIHP2RLAST  (hp2_rlast),
        .SAXIHP2RVALID (hp2_rvalid),
        .SAXIHP2RREADY (hp2_rready),
        .SAXIHP2RDISSUECAP1EN(1'b0),
        .SAXIHP2AWID   (6'd0),
        .SAXIHP2AWADDR (hp2_awaddr),
        .SAXIHP2AWLEN  (hp2_awlen),
        .SAXIHP2AWSIZE (2'b11),
        .SAXIHP2AWBURST(2'b01),
        .SAXIHP2AWLOCK (2'b00),
        .SAXIHP2AWCACHE(axi_cache),
        .SAXIHP2AWPROT (axi_prot),
        .SAXIHP2AWQOS  (4'd0),
        .SAXIHP2AWVALID(hp2_awvalid),
        .SAXIHP2AWREADY(hp2_awready),
        .SAXIHP2WID    (6'd0),
        .SAXIHP2WDATA  (hp2_wdata),
        .SAXIHP2WSTRB  (8'hff),
        .SAXIHP2WLAST  (hp2_wlast),
        .SAXIHP2WVALID (hp2_wvalid),
        .SAXIHP2WREADY (hp2_wready),
        .SAXIHP2BRESP  (hp2_bresp),
        .SAXIHP2BVALID (hp2_bvalid),
        .SAXIHP2BREADY (hp2_bready),
        .SAXIHP2WRISSUECAP1EN(1'b0),

        // HP3: input-frame reads, reconstruction writes
        .SAXIHP3ACLK   (clk_core),
        .SAXIHP3ARID   (6'd0),
        .SAXIHP3ARADDR (hp3_araddr),
        .SAXIHP3ARLEN  (hp3_arlen),
        .SAXIHP3ARSIZE (2'b11),
        .SAXIHP3ARBURST(2'b01),
        .SAXIHP3ARLOCK (2'b00),
        .SAXIHP3ARCACHE(axi_cache),
        .SAXIHP3ARPROT (axi_prot),
        .SAXIHP3ARQOS  (4'd0),
        .SAXIHP3ARVALID(hp3_arvalid),
        .SAXIHP3ARREADY(hp3_arready),
        .SAXIHP3RDATA  (hp3_rdata),
        .SAXIHP3RRESP  (hp3_rresp),
        .SAXIHP3RLAST  (hp3_rlast),
        .SAXIHP3RVALID (hp3_rvalid),
        .SAXIHP3RREADY (hp3_rready),
        .SAXIHP3RDISSUECAP1EN(1'b0),
        .SAXIHP3AWID   (6'd0),
        .SAXIHP3AWADDR (hp3_awaddr),
        .SAXIHP3AWLEN  (hp3_awlen),
        .SAXIHP3AWSIZE (2'b11),
        .SAXIHP3AWBURST(2'b01),
        .SAXIHP3AWLOCK (2'b00),
        .SAXIHP3AWCACHE(axi_cache),
        .SAXIHP3AWPROT (axi_prot),
        .SAXIHP3AWQOS  (4'd0),
        .SAXIHP3AWVALID(hp3_awvalid),
        .SAXIHP3AWREADY(hp3_awready),
        .SAXIHP3WID    (6'd0),
        .SAXIHP3WDATA  (hp3_wdata),
        .SAXIHP3WSTRB  (hp3_wstrb),
        .SAXIHP3WLAST  (hp3_wlast),
        .SAXIHP3WVALID (hp3_wvalid),
        .SAXIHP3WREADY (hp3_wready),
        .SAXIHP3BRESP  (hp3_bresp),
        .SAXIHP3BVALID (hp3_bvalid),
        .SAXIHP3BREADY (hp3_bready),
        .SAXIHP3WRISSUECAP1EN(1'b0),

        .IRQF2P        ({18'd0, enc_irq, cap_irq})
    );

    // FCLKRESETN[0] is asynchronous to FCLK0: synchronise its release
    reg [1:0] rst_s = 2'b00;
    always @(posedge aclk or negedge fclk_resetn[0])
        if (!fclk_resetn[0]) rst_s <= 2'b00;
        else                 rst_s <= {rst_s[0], 1'b1};
    assign aresetn = rst_s[1];

    pts_sync ptsy (.clk(aclk), .gray(pts_gray), .pts(pts_now));

    // slave 1: the encoder (0x43C1xxxx); slave 0: the capture engine (everything else)
    wire [11:0] a_awid, a_arid;  wire [31:0] a_awaddr, a_araddr;  wire [3:0] a_awlen, a_arlen;
    wire [1:0]  a_awvalid, a_awready, a_wvalid, a_wready, a_bvalid, a_bready, a_arvalid, a_arready;
    wire [1:0]  a_rvalid, a_rready, a_rlast;
    wire [31:0] a_wdata;  wire [3:0] a_wstrb;  wire a_wlast;
    wire [23:0] a_bid, a_rid;  wire [3:0] a_bresp, a_rresp;  wire [63:0] a_rdata;
    gp0_split #(.S1_MASK(32'h3FFF_0000), .S1_MATCH(32'h03C1_0000)) split (.aclk(aclk), .aresetn(aresetn),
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

    assign enc_awid = a_awid;  assign enc_awaddr = a_awaddr;  assign enc_awlen = a_awlen;
    assign enc_awvalid = a_awvalid[1];  assign a_awready[1] = enc_awready;
    assign enc_wdata = a_wdata;  assign enc_wstrb = a_wstrb;  assign enc_wlast = a_wlast;
    assign enc_wvalid = a_wvalid[1];  assign a_wready[1] = enc_wready;
    assign a_bid[23:12] = enc_bid;  assign a_bresp[3:2] = enc_bresp;  assign a_bvalid[1] = enc_bvalid;
    assign enc_bready = a_bready[1];
    assign enc_arid = a_arid;  assign enc_araddr = a_araddr;  assign enc_arlen = a_arlen;
    assign enc_arvalid = a_arvalid[1];  assign a_arready[1] = enc_arready;
    assign a_rid[23:12] = enc_rid;  assign a_rdata[63:32] = enc_rdata;  assign a_rresp[3:2] = enc_rresp;
    assign a_rlast[1] = enc_rlast;  assign a_rvalid[1] = enc_rvalid;  assign enc_rready = a_rready[1];

    cap_audio #(.STATS(0), .EXT_ST(1)) cap (.aclk(aclk), .aresetn(aresetn),
        .awid(a_awid), .awaddr(a_awaddr), .awlen(a_awlen), .awvalid(a_awvalid[0]), .awready(a_awready[0]),
        .wdata(a_wdata), .wstrb(a_wstrb), .wlast(a_wlast), .wvalid(a_wvalid[0]), .wready(a_wready[0]),
        .bid(a_bid[11:0]), .bresp(a_bresp[1:0]), .bvalid(a_bvalid[0]), .bready(a_bready[0]),
        .arid(a_arid), .araddr(a_araddr), .arlen(a_arlen), .arvalid(a_arvalid[0]), .arready(a_arready[0]),
        .rid(a_rid[11:0]), .rdata(a_rdata[31:0]), .rresp(a_rresp[1:0]), .rlast(a_rlast[0]),
        .rvalid(a_rvalid[0]), .rready(a_rready[0]),
        .s_valid(cap_valid), .s_data(cap_data), .s_ready(cap_ready),
        .hp_awaddr(hp0_awaddr), .hp_awlen(hp0_awlen), .hp_awcache(hp0_awcache), .hp_awprot(hp0_awprot),
        .hp_awvalid(hp0_awvalid), .hp_awready(hp0_awready), .hp_wdata(hp0_wdata), .hp_wstrb(hp0_wstrb),
        .hp_wlast(hp0_wlast), .hp_wvalid(hp0_wvalid), .hp_wready(hp0_wready), .hp_bresp(hp0_bresp),
        .hp_bvalid(hp0_bvalid), .hp_bready(hp0_bready), .irq(cap_irq), .pts_now(pts_now),
        .ext_st(gp0_st), .ext_clr(gp0_st_clr));
endmodule
`default_nettype wire
