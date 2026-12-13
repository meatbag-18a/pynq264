// AXI3 (32-bit, M_AXI_GP0) slave -> register bus for the encoder registers: rtl/ps7/
// axi_regif.v (single-beat accesses, AW and W in either order, a burst gets SLVERR) with a
// two-clock read, so that a block RAM (the index) can sit behind the bus:
//   raddr_live  ARADDR's register index, valid whenever the master presents an address
//               (the RAM's read address);
//   rd          one-clock pulse when a read is accepted, with raddr = raddr_live;
//   rdata       the client's answer in the clock after `rd` (a RAM's registered read, or a
//               mux on the address the client registered at `rd`).
// Writes as axi_regif: `wr` one-clock pulse with waddr / wdata (strobes ignored).
`default_nettype none
module enc_regif #(
    parameter integer AB = 8
) (
    input  wire          aclk,
    input  wire          aresetn,
    input  wire [11:0]   awid,
    input  wire [31:0]   awaddr,
    input  wire [3:0]    awlen,
    input  wire          awvalid,
    output reg           awready,
    input  wire [31:0]   s_wdata,
    input  wire          wvalid,
    output reg           wready,
    output reg  [11:0]   bid,
    output reg  [1:0]    bresp,
    output reg           bvalid,
    input  wire          bready,
    input  wire [11:0]   arid,
    input  wire [31:0]   araddr,
    input  wire [3:0]    arlen,
    input  wire          arvalid,
    output reg           arready,
    output reg  [11:0]   rid,
    output reg  [31:0]   s_rdata,
    output reg  [1:0]    rresp,
    output reg           rlast,
    output reg           rvalid,
    input  wire          rready,
    output reg           wr,
    output reg  [AB-1:2] waddr,
    output reg  [31:0]   wdata,
    output wire          rd,
    output wire [AB-1:2] raddr_live,
    input  wire [31:0]   rdata
);
    localparam [1:0] OKAY = 2'b00, SLVERR = 2'b10;

    reg        aw_have, w_have, aw_bad;
    reg [11:0] aw_id;
    reg [AB-1:2] aw_idx;
    reg [31:0] w_data;
    always @(posedge aclk) begin
        wr <= 1'b0;
        if (!aresetn) begin
            awready <= 1'b0; wready <= 1'b0; bvalid <= 1'b0;
            aw_have <= 1'b0; w_have <= 1'b0;
            bid <= 12'd0; bresp <= OKAY;
        end else begin
            awready <= !aw_have && !awready && !bvalid;
            wready  <= !w_have  && !wready  && !bvalid;
            if (awvalid && awready) begin
                aw_have <= 1'b1; aw_id <= awid; aw_idx <= awaddr[AB-1:2];
                aw_bad  <= (awlen != 4'd0);
                awready <= 1'b0;
            end
            if (wvalid && wready) begin
                w_have <= 1'b1; w_data <= s_wdata;
                wready <= 1'b0;
            end
            if (aw_have && w_have && !bvalid) begin
                wr     <= !aw_bad;
                waddr  <= aw_idx;
                wdata  <= w_data;
                bid    <= aw_id;
                bresp  <= aw_bad ? SLVERR : OKAY;
                bvalid <= 1'b1;
                aw_have <= 1'b0; w_have <= 1'b0;
            end
            if (bvalid && bready) bvalid <= 1'b0;
        end
    end

    wire ar_x = arvalid && arready;
    assign rd         = ar_x && arlen == 4'd0;
    assign raddr_live = araddr[AB-1:2];
    reg  r_pend, r_bad;
    always @(posedge aclk) begin
        if (!aresetn) begin
            arready <= 1'b0; rvalid <= 1'b0; rlast <= 1'b0; r_pend <= 1'b0;
            rid <= 12'd0; rresp <= OKAY;
        end else begin
            arready <= !rvalid && !arready && !r_pend;
            if (ar_x) begin
                arready <= 1'b0;
                rid     <= arid;
                r_bad   <= arlen != 4'd0;
                r_pend  <= 1'b1;
            end
            if (r_pend) begin
                r_pend  <= 1'b0;
                rresp   <= r_bad ? SLVERR : OKAY;
                rlast   <= 1'b1;
                rvalid  <= 1'b1;
            end
            if (rvalid && rready) begin
                rvalid <= 1'b0;
                rlast  <= 1'b0;
            end
        end
    end
    // read data: one synchronous clear (reset, or a bad burst), so it maps onto the reset pins
    always @(posedge aclk)
        if (!aresetn || (r_pend && r_bad)) s_rdata <= 32'd0;
        else if (r_pend) s_rdata <= rdata;
endmodule
`default_nettype wire
