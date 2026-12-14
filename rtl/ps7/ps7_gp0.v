// Thin PS7 wrapper: FCLK0 (through a BUFG) and the M_AXI_GP0 master (AXI3, 32-bit, 12-bit IDs),
// with FCLKRESETN[0] synchronised into the FCLK0 domain. Every other PS7 port is left at its
// default. The PS7 instance from audio-mechanic/pynq/rtl/logger_top.v (90e130a), proven on this
// board with the same open flow (Gate A: register access over GP0, FCLK0 = 100.00 MHz).
// FCLK0 runs only after ps7_init (U-Boot SPL, or jtag/bringup.sh gate).
`default_nettype none
module ps7_gp0 (
    output wire        aclk,      // FCLK0: 100 MHz after ps7_init, 90.91 MHz once the pump runs (sw/pump/clk.h FCLK0_HZ)
    output wire        aresetn,   // synchronous to aclk
    output wire [11:0] awid,   output wire [31:0] awaddr, output wire [3:0] awlen,
    output wire        awvalid, input  wire        awready,
    output wire [31:0] wdata,  output wire [3:0]  wstrb,  output wire       wlast,
    output wire        wvalid,  input  wire        wready,
    input  wire [11:0] bid,    input  wire [1:0]  bresp,  input  wire       bvalid,
    output wire        bready,
    output wire [11:0] arid,   output wire [31:0] araddr, output wire [3:0] arlen,
    output wire        arvalid, input  wire        arready,
    input  wire [11:0] rid,    input  wire [31:0] rdata,  input  wire [1:0] rresp,
    input  wire        rlast,  input  wire        rvalid, output wire       rready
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
        .MAXIGP0RREADY (rready)
    );

    // FCLKRESETN[0] is asynchronous to FCLK0: synchronise its release
    reg [1:0] rst_s = 2'b00;
    always @(posedge aclk or negedge fclk_resetn[0])
        if (!fclk_resetn[0]) rst_s <= 2'b00;
        else                 rst_s <= {rst_s[0], 1'b1};
    assign aresetn = rst_s[1];
endmodule
`default_nettype wire
