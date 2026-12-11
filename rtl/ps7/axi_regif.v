// AXI3 (32-bit, M_AXI_GP0) slave -> simple register bus, for the Phase 5 register blocks.
// Bus logic as ps7_regs.v (proven on the board with Gate A): single-beat accesses only;
// AW and W in either order, then B; a burst gets SLVERR (read: one beat with RLAST).
//
// Register bus (all in aclk):
//   wr     one-clock pulse: write `wdata` (all 32 bits: strobes are ignored, use 32-bit
//          stores) to register `waddr` (byte offset bits [AB-1:2]).
//   rd     one-clock pulse when a read is accepted; `raddr` is valid with it and the client
//          returns `rdata` combinationally in the same clock (registered here).
`default_nettype none
module axi_regif #(
    parameter integer AB = 8              // register window: 2^AB bytes (aliased)
) (
    input  wire          aclk,
    input  wire          aresetn,
    input  wire [11:0]   awid,
    input  wire [31:0]   awaddr,
    input  wire [3:0]    awlen,
    input  wire          awvalid,
    output reg           awready,
    input  wire [31:0]   s_wdata,
    input  wire [3:0]    wstrb,
    input  wire          wlast,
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
    // register bus
    output reg           wr,
    output reg  [AB-1:2] waddr,
    output reg  [31:0]   wdata,
    output wire          rd,
    output wire [AB-1:2] raddr,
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

    assign rd    = arvalid && arready && (arlen == 4'd0);
    assign raddr = araddr[AB-1:2];
    always @(posedge aclk) begin
        if (!aresetn) begin
            arready <= 1'b0; rvalid <= 1'b0; rlast <= 1'b0;
            rid <= 12'd0; s_rdata <= 32'd0; rresp <= OKAY;
        end else begin
            arready <= !rvalid && !arready;
            if (arvalid && arready) begin
                arready <= 1'b0;
                rid     <= arid;
                s_rdata <= (arlen == 4'd0) ? rdata : 32'd0;
                rresp   <= (arlen == 4'd0) ? OKAY : SLVERR;
                rlast   <= 1'b1;
                rvalid  <= 1'b1;
            end
            if (rvalid && rready) begin
                rvalid <= 1'b0;
                rlast  <= 1'b0;
            end
        end
    end
endmodule
`default_nettype wire
