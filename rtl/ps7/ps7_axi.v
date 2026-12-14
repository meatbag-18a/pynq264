// Thin PS7 wrapper for Phase 5: as ps7_gp0.v (FCLK0 through a BUFG, M_AXI_GP0 master, AXI3
// 32-bit, FCLKRESETN[0] synchronised), plus
//   - S_AXI_HP0, write channels only, 64-bit (AFI default after reset: AFI_WRCHAN_CTRL
//     32BitEn = 0; the vendored ps7_init writes no AFI register), clocked by FCLK0
//     (SAXIHP0ACLK = aclk, so the GP0 registers and the HP0 master share one domain);
//     AXI3: AWLEN <= 15, AWSIZE is the PS7's 2-bit field (3 = 8 bytes), WID;
//     read channels tied off (ARVALID 0, RREADY 1);
//   - IRQF2P[0] (shared peripheral interrupt ID 61 at the GIC, level, active high).
// Gate A keeps ps7_gp0.v unchanged. Every other PS7 input is tied to 0 by nextpnr-xilinx
// ("Tieing unused PS7 inputs to constants").
// FCLK0 runs only after ps7_init (U-Boot SPL, or jtag/bringup.sh).
`default_nettype none
module ps7_axi (
    output wire        aclk,      // FCLK0: 100 MHz after ps7_init, 90.91 MHz once the pump runs (sw/pump/clk.h FCLK0_HZ)
    output wire        aresetn,   // synchronous to aclk
    // M_AXI_GP0 (PS master)
    output wire [11:0] awid,   output wire [31:0] awaddr, output wire [3:0] awlen,
    output wire        awvalid, input  wire        awready,
    output wire [31:0] wdata,  output wire [3:0]  wstrb,  output wire       wlast,
    output wire        wvalid,  input  wire        wready,
    input  wire [11:0] bid,    input  wire [1:0]  bresp,  input  wire       bvalid,
    output wire        bready,
    output wire [11:0] arid,   output wire [31:0] araddr, output wire [3:0] arlen,
    output wire        arvalid, input  wire        arready,
    input  wire [11:0] rid,    input  wire [31:0] rdata,  input  wire [1:0] rresp,
    input  wire        rlast,  input  wire        rvalid, output wire       rready,
    // S_AXI_HP0 (PL master), write only
    input  wire [5:0]  hp_awid,    input  wire [31:0] hp_awaddr, input  wire [3:0] hp_awlen,
    input  wire [3:0]  hp_awcache, input  wire [2:0]  hp_awprot,
    input  wire        hp_awvalid, output wire        hp_awready,
    input  wire [5:0]  hp_wid,     input  wire [63:0] hp_wdata,  input  wire [7:0] hp_wstrb,
    input  wire        hp_wlast,   input  wire        hp_wvalid, output wire       hp_wready,
    output wire [5:0]  hp_bid,     output wire [1:0]  hp_bresp,  output wire       hp_bvalid,
    input  wire        hp_bready,
    output wire [7:0]  hp_wcount,  output wire [5:0]  hp_wacount,  // AFI write FIFO levels (debug)
    // interrupt to the PS
    input  wire        irq
);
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

        .SAXIHP0ACLK   (aclk),
        .SAXIHP0AWID   (hp_awid),
        .SAXIHP0AWADDR (hp_awaddr),
        .SAXIHP0AWLEN  (hp_awlen),
        .SAXIHP0AWSIZE (2'b11),          // 8 bytes per beat
        .SAXIHP0AWBURST(2'b01),          // INCR
        .SAXIHP0AWLOCK (2'b00),
        .SAXIHP0AWCACHE(hp_awcache),
        .SAXIHP0AWPROT (hp_awprot),
        .SAXIHP0AWQOS  (4'd0),
        .SAXIHP0AWVALID(hp_awvalid),
        .SAXIHP0AWREADY(hp_awready),
        .SAXIHP0WID    (hp_wid),
        .SAXIHP0WDATA  (hp_wdata),
        .SAXIHP0WSTRB  (hp_wstrb),
        .SAXIHP0WLAST  (hp_wlast),
        .SAXIHP0WVALID (hp_wvalid),
        .SAXIHP0WREADY (hp_wready),
        .SAXIHP0BID    (hp_bid),
        .SAXIHP0BRESP  (hp_bresp),
        .SAXIHP0BVALID (hp_bvalid),
        .SAXIHP0BREADY (hp_bready),
        .SAXIHP0WCOUNT (hp_wcount),
        .SAXIHP0WACOUNT(hp_wacount),
        .SAXIHP0WRISSUECAP1EN(1'b0),
        .SAXIHP0ARVALID(1'b0),
        .SAXIHP0RREADY (1'b1),
        .SAXIHP0RDISSUECAP1EN(1'b0),

        .IRQF2P        ({19'd0, irq})
    );

    // FCLKRESETN[0] is asynchronous to FCLK0: synchronise its release
    reg [1:0] rst_s = 2'b00;
    always @(posedge aclk or negedge fclk_resetn[0])
        if (!fclk_resetn[0]) rst_s <= 2'b00;
        else                 rst_s <= {rst_s[0], 1'b1};
    assign aresetn = rst_s[1];
endmodule
`default_nettype wire
