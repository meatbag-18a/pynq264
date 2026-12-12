// Fabric side of ps7_hp0_probe_top (everything but the PS7 instance, so the cocotb bench can
// drive it with a GP0 master model and an HP0 slave memory model). One clock: FCLK0.
//
// GP0 map:
//   0x43C00000  cap_audio (capture engine registers, sw/pump/capture_regs.h)
//   0x43C01000  hp0_probe (pattern writer, HP0 owner select, test source)
//   elsewhere   ps7_regs (Gate A: ID "VMIR", scratch, LEDs, FCLK counter; aliased from
//               0x40000000)
// HP0 is owned by the probe (hp0_probe CTRL[1] = 0) or by the capture engine (1); the
// capture engine's input is the synthetic audio stream cap_testsrc.
`default_nettype none
module hp0_probe_sys #(
    parameter [31:0] VERSION = 32'h0000_0002
) (
    input  wire        aclk,
    input  wire        aresetn,
    // M_AXI_GP0 (from the PS)
    input  wire [11:0] awid,   input  wire [31:0] awaddr, input  wire [3:0] awlen,
    input  wire        awvalid, output wire       awready,
    input  wire [31:0] wdata,  input  wire [3:0]  wstrb,  input  wire       wlast,
    input  wire        wvalid,  output wire       wready,
    output wire [11:0] bid,    output wire [1:0]  bresp,  output wire       bvalid,
    input  wire        bready,
    input  wire [11:0] arid,   input  wire [31:0] araddr, input  wire [3:0] arlen,
    input  wire        arvalid, output wire       arready,
    output wire [11:0] rid,    output wire [31:0] rdata,  output wire [1:0] rresp,
    output wire        rlast,  output wire        rvalid, input  wire       rready,
    // S_AXI_HP0 write master (to the PS)
    output wire [31:0] hp_awaddr,
    output wire [3:0]  hp_awlen,
    output wire [3:0]  hp_awcache,
    output wire [2:0]  hp_awprot,
    output wire        hp_awvalid,
    input  wire        hp_awready,
    output wire [63:0] hp_wdata,
    output wire [7:0]  hp_wstrb,
    output wire        hp_wlast,
    output wire        hp_wvalid,
    input  wire        hp_wready,
    input  wire [1:0]  hp_bresp,
    input  wire        hp_bvalid,
    output wire        hp_bready,
    input  wire [7:0]  hp_wcount,
    input  wire [5:0]  hp_wacount,
    output wire        irq,
    input  wire [3:0]  btn,
    input  wire [1:0]  sw,
    output wire [7:0]  leds,
    output wire        cap_active          // capture engine owns HP0 and the test source runs
);
    // ---- GP0: top split (Gate A regs | 0x43C0xxxx), then 0x43C00000 cap | 0x43C01000 probe
    wire [11:0] a_awid, a_arid;  wire [31:0] a_awaddr, a_araddr;  wire [3:0] a_awlen, a_arlen;
    wire [1:0]  a_awvalid, a_awready, a_wvalid, a_wready, a_bvalid, a_bready, a_arvalid, a_arready;
    wire [1:0]  a_rvalid, a_rready, a_rlast;
    wire [31:0] a_wdata;  wire [3:0] a_wstrb;  wire a_wlast;
    wire [23:0] a_bid, a_rid;  wire [3:0] a_bresp, a_rresp;  wire [63:0] a_rdata;
    gp0_split #(.S1_MASK(32'h3FFF_0000), .S1_MATCH(32'h03C0_0000)) split0 (.aclk(aclk), .aresetn(aresetn),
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

    ps7_regs #(.VERSION(VERSION)) regs (.aclk(aclk), .aresetn(aresetn),
        .awid(a_awid), .awaddr(a_awaddr), .awlen(a_awlen), .awvalid(a_awvalid[0]), .awready(a_awready[0]),
        .wdata(a_wdata), .wstrb(a_wstrb), .wlast(a_wlast), .wvalid(a_wvalid[0]), .wready(a_wready[0]),
        .bid(a_bid[11:0]), .bresp(a_bresp[1:0]), .bvalid(a_bvalid[0]), .bready(a_bready[0]),
        .arid(a_arid), .araddr(a_araddr), .arlen(a_arlen), .arvalid(a_arvalid[0]), .arready(a_arready[0]),
        .rid(a_rid[11:0]), .rdata(a_rdata[31:0]), .rresp(a_rresp[1:0]), .rlast(a_rlast[0]),
        .rvalid(a_rvalid[0]), .rready(a_rready[0]), .btn(btn), .sw(sw), .leds(leds));

    wire [11:0] b_awid, b_arid;  wire [31:0] b_awaddr, b_araddr;  wire [3:0] b_awlen, b_arlen;
    wire [1:0]  b_awvalid, b_awready, b_wvalid, b_wready, b_bvalid, b_bready, b_arvalid, b_arready;
    wire [1:0]  b_rvalid, b_rready, b_rlast;
    wire [31:0] b_wdata;  wire [3:0] b_wstrb;  wire b_wlast;
    wire [23:0] b_bid, b_rid;  wire [3:0] b_bresp, b_rresp;  wire [63:0] b_rdata;
    gp0_split #(.S1_MASK(32'h0000_F000), .S1_MATCH(32'h0000_1000)) split1 (.aclk(aclk), .aresetn(aresetn),
        .m_awid(a_awid), .m_awaddr(a_awaddr), .m_awlen(a_awlen), .m_awvalid(a_awvalid[1]),
        .m_awready(a_awready[1]), .m_wdata(a_wdata), .m_wstrb(a_wstrb), .m_wlast(a_wlast),
        .m_wvalid(a_wvalid[1]), .m_wready(a_wready[1]), .m_bid(a_bid[23:12]), .m_bresp(a_bresp[3:2]),
        .m_bvalid(a_bvalid[1]), .m_bready(a_bready[1]), .m_arid(a_arid), .m_araddr(a_araddr),
        .m_arlen(a_arlen), .m_arvalid(a_arvalid[1]), .m_arready(a_arready[1]), .m_rid(a_rid[23:12]),
        .m_rdata(a_rdata[63:32]), .m_rresp(a_rresp[3:2]), .m_rlast(a_rlast[1]), .m_rvalid(a_rvalid[1]),
        .m_rready(a_rready[1]),
        .s_awid(b_awid), .s_awaddr(b_awaddr), .s_awlen(b_awlen), .s_awvalid(b_awvalid), .s_awready(b_awready),
        .s_wdata(b_wdata), .s_wstrb(b_wstrb), .s_wlast(b_wlast), .s_wvalid(b_wvalid), .s_wready(b_wready),
        .s_bid(b_bid), .s_bresp(b_bresp), .s_bvalid(b_bvalid), .s_bready(b_bready),
        .s_arid(b_arid), .s_araddr(b_araddr), .s_arlen(b_arlen), .s_arvalid(b_arvalid), .s_arready(b_arready),
        .s_rid(b_rid), .s_rdata(b_rdata), .s_rresp(b_rresp), .s_rlast(b_rlast), .s_rvalid(b_rvalid),
        .s_rready(b_rready));

    // ---- capture engine and its HP0 master
    wire [31:0] c_awaddr;  wire [3:0] c_awlen, c_awcache;  wire [2:0] c_awprot;
    wire        c_awvalid, c_wlast, c_wvalid, c_bready;
    wire [63:0] c_wdata;   wire [7:0] c_wstrb;
    wire        s_valid, s_ready;
    wire [63:0] s_data;
    wire        sel_cap, ts_en;
    wire [15:0] ts_rate, ts_pts_step;
    wire [7:0]  ts_blk;
    wire [31:0] ts_words, ts_stalls;
    cap_audio cap (.aclk(aclk), .aresetn(aresetn),
        .awid(b_awid), .awaddr(b_awaddr), .awlen(b_awlen), .awvalid(b_awvalid[0]), .awready(b_awready[0]),
        .wdata(b_wdata), .wstrb(b_wstrb), .wlast(b_wlast), .wvalid(b_wvalid[0]), .wready(b_wready[0]),
        .bid(b_bid[11:0]), .bresp(b_bresp[1:0]), .bvalid(b_bvalid[0]), .bready(b_bready[0]),
        .arid(b_arid), .araddr(b_araddr), .arlen(b_arlen), .arvalid(b_arvalid[0]), .arready(b_arready[0]),
        .rid(b_rid[11:0]), .rdata(b_rdata[31:0]), .rresp(b_rresp[1:0]), .rlast(b_rlast[0]),
        .rvalid(b_rvalid[0]), .rready(b_rready[0]),
        .s_valid(s_valid), .s_data(s_data), .s_ready(s_ready),
        .hp_awaddr(c_awaddr), .hp_awlen(c_awlen), .hp_awcache(c_awcache), .hp_awprot(c_awprot),
        .hp_awvalid(c_awvalid), .hp_awready(hp_awready & sel_cap),
        .hp_wdata(c_wdata), .hp_wstrb(c_wstrb), .hp_wlast(c_wlast), .hp_wvalid(c_wvalid),
        .hp_wready(hp_wready & sel_cap), .hp_bresp(hp_bresp), .hp_bvalid(hp_bvalid & sel_cap),
        .hp_bready(c_bready), .irq(irq), .pts_now(33'd0), .ext_st(128'd0), .ext_clr());
    cap_testsrc ts (.clk(aclk), .en(ts_en), .rate(ts_rate), .blk(ts_blk), .pts_step(ts_pts_step),
        .m_valid(s_valid), .m_data(s_data), .m_ready(s_ready), .words(ts_words), .stalls(ts_stalls));

    // ---- probe and its HP0 master
    wire [31:0] p_awaddr;  wire [3:0] p_awlen, p_awcache;  wire [2:0] p_awprot;
    wire        p_awvalid, p_wlast, p_wvalid, p_bready;
    wire [63:0] p_wdata;   wire [7:0] p_wstrb;
    hp0_probe probe (.aclk(aclk), .aresetn(aresetn),
        .awid(b_awid), .awaddr(b_awaddr), .awlen(b_awlen), .awvalid(b_awvalid[1]), .awready(b_awready[1]),
        .wdata(b_wdata), .wstrb(b_wstrb), .wlast(b_wlast), .wvalid(b_wvalid[1]), .wready(b_wready[1]),
        .bid(b_bid[23:12]), .bresp(b_bresp[3:2]), .bvalid(b_bvalid[1]), .bready(b_bready[1]),
        .arid(b_arid), .araddr(b_araddr), .arlen(b_arlen), .arvalid(b_arvalid[1]), .arready(b_arready[1]),
        .rid(b_rid[23:12]), .rdata(b_rdata[63:32]), .rresp(b_rresp[3:2]), .rlast(b_rlast[1]),
        .rvalid(b_rvalid[1]), .rready(b_rready[1]),
        .hp_awaddr(p_awaddr), .hp_awlen(p_awlen), .hp_awcache(p_awcache), .hp_awprot(p_awprot),
        .hp_awvalid(p_awvalid), .hp_awready(hp_awready & !sel_cap),
        .hp_wdata(p_wdata), .hp_wstrb(p_wstrb), .hp_wlast(p_wlast), .hp_wvalid(p_wvalid),
        .hp_wready(hp_wready & !sel_cap), .hp_bresp(hp_bresp), .hp_bvalid(hp_bvalid & !sel_cap),
        .hp_bready(p_bready), .afi_wcount(hp_wcount), .afi_wacount(hp_wacount),
        .sel_cap(sel_cap), .ts_en(ts_en), .ts_rate(ts_rate), .ts_blk(ts_blk), .ts_pts_step(ts_pts_step),
        .ts_words(ts_words), .ts_stalls(ts_stalls),
        .mon_awstall(hp_awvalid && !hp_awready), .mon_wstall(hp_wvalid && !hp_wready));

    // ---- HP0 owner mux (static select)
    assign hp_awaddr  = sel_cap ? c_awaddr  : p_awaddr;
    assign hp_awlen   = sel_cap ? c_awlen   : p_awlen;
    assign hp_awcache = sel_cap ? c_awcache : p_awcache;
    assign hp_awprot  = sel_cap ? c_awprot  : p_awprot;
    assign hp_awvalid = sel_cap ? c_awvalid : p_awvalid;
    assign hp_wdata   = sel_cap ? c_wdata   : p_wdata;
    assign hp_wstrb   = sel_cap ? c_wstrb   : p_wstrb;
    assign hp_wlast   = sel_cap ? c_wlast   : p_wlast;
    assign hp_wvalid  = sel_cap ? c_wvalid  : p_wvalid;
    assign hp_bready  = sel_cap ? c_bready  : p_bready;
    assign cap_active = sel_cap && ts_en;
endmodule
`default_nettype wire
