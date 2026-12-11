// Minimal register slave for the PS7 M_AXI_GP0 port (AXI3, 32-bit). Bus logic from
// audio-mechanic/pynq/rtl/axil_regs.v (90e130a), proven on this board; register map is ours.
//
// Single-beat accesses only (volatile 32-bit loads/stores; no LDM/STM bursts): a read burst gets
// one SLVERR beat with RLAST, a write burst can hang. The whole GP0 window aliases onto these 16
// registers (addr[5:2]); there is no interconnect.
//
// Registers (byte offsets from 0x40000000):
//   0x00 ID        RO  0x564D4952 ("VMIR")
//   0x04 VERSION   RO  design version (parameter)
//   0x08 SCRATCH   RW
//   0x0C LEDS      RW  [1:0] LD0/LD1, [4:2] RGB LD4 (b,g,r), [7:5] RGB LD5 (b,g,r)
//   0x10 FCLK_CNT  RO  free-running count of this bus clock (measure FCLK0 against time)
//   0x14 INPUTS    RO  [3:0] BTN0-3, [5:4] SW0-1 (synchronised)
//   0x18-0x3C      RO  0 (reserved)
`default_nettype none
module ps7_regs #(
    parameter [31:0] VERSION = 32'h0000_0001
) (
    input  wire        aclk,
    input  wire        aresetn,
    // write address
    input  wire [11:0] awid,
    input  wire [31:0] awaddr,
    input  wire [3:0]  awlen,
    input  wire        awvalid,
    output reg         awready,
    // write data
    input  wire [31:0] wdata,
    input  wire [3:0]  wstrb,
    input  wire        wlast,
    input  wire        wvalid,
    output reg         wready,
    // write response
    output reg  [11:0] bid,
    output reg  [1:0]  bresp,
    output reg         bvalid,
    input  wire        bready,
    // read address
    input  wire [11:0] arid,
    input  wire [31:0] araddr,
    input  wire [3:0]  arlen,
    input  wire        arvalid,
    output reg         arready,
    // read data
    output reg  [11:0] rid,
    output reg  [31:0] rdata,
    output reg  [1:0]  rresp,
    output reg         rlast,
    output reg         rvalid,
    input  wire        rready,
    // fabric side (inputs are asynchronous: synchronised here)
    input  wire [3:0]  btn,
    input  wire [1:0]  sw,
    output reg  [7:0]  leds
);
    localparam [1:0] OKAY = 2'b00, SLVERR = 2'b10;

    // ---- input synchronizers
    reg [5:0] in_s1, in_s2;
    always @(posedge aclk) begin
        in_s1 <= {sw, btn};
        in_s2 <= in_s1;
    end

    reg [31:0] scratch, fclk_cnt;
    always @(posedge aclk)
        if (!aresetn) fclk_cnt <= 32'd0;
        else          fclk_cnt <= fclk_cnt + 32'd1;

    // ---- write channel: take AW and W in any order, then answer B
    reg        aw_have, w_have;
    reg [11:0] aw_id;
    reg [3:0]  aw_idx;
    reg        aw_bad;
    reg [31:0] w_data;
    reg [3:0]  w_strb;
    always @(posedge aclk) begin
        if (!aresetn) begin
            awready <= 1'b0; wready <= 1'b0; bvalid <= 1'b0;
            aw_have <= 1'b0; w_have <= 1'b0;
            scratch <= 32'd0; leds <= 8'd0;
            bid <= 12'd0; bresp <= OKAY;
        end else begin
            awready <= !aw_have && !awready && !bvalid;
            wready  <= !w_have  && !wready  && !bvalid;
            if (awvalid && awready) begin
                aw_have <= 1'b1; aw_id <= awid; aw_idx <= awaddr[5:2];
                aw_bad  <= (awlen != 4'd0);
                awready <= 1'b0;
            end
            if (wvalid && wready) begin
                w_have <= 1'b1; w_data <= wdata; w_strb <= wstrb;
                wready <= 1'b0;
            end
            if (aw_have && w_have && !bvalid) begin
                if (!aw_bad) begin
                    case (aw_idx)
                        4'h2: begin
                            if (w_strb[0]) scratch[7:0]   <= w_data[7:0];
                            if (w_strb[1]) scratch[15:8]  <= w_data[15:8];
                            if (w_strb[2]) scratch[23:16] <= w_data[23:16];
                            if (w_strb[3]) scratch[31:24] <= w_data[31:24];
                        end
                        4'h3: if (w_strb[0]) leds <= w_data[7:0];
                        default: ;
                    endcase
                end
                bid    <= aw_id;
                bresp  <= aw_bad ? SLVERR : OKAY;
                bvalid <= 1'b1;
                aw_have <= 1'b0; w_have <= 1'b0;
            end
            if (bvalid && bready) bvalid <= 1'b0;
        end
    end

    // ---- read channel
    reg [31:0] rd_mux;
    always @(*) begin
        case (araddr[5:2])
            4'h0: rd_mux = 32'h564D_4952;
            4'h1: rd_mux = VERSION;
            4'h2: rd_mux = scratch;
            4'h3: rd_mux = {24'd0, leds};
            4'h4: rd_mux = fclk_cnt;
            4'h5: rd_mux = {26'd0, in_s2};
            default: rd_mux = 32'd0;
        endcase
    end
    always @(posedge aclk) begin
        if (!aresetn) begin
            arready <= 1'b0; rvalid <= 1'b0; rlast <= 1'b0;
            rid <= 12'd0; rdata <= 32'd0; rresp <= OKAY;
        end else begin
            arready <= !rvalid && !arready;
            if (arvalid && arready) begin
                arready <= 1'b0;
                rid    <= arid;
                rdata  <= (arlen == 4'd0) ? rd_mux : 32'd0;
                rresp  <= (arlen == 4'd0) ? OKAY : SLVERR;
                rlast  <= 1'b1;
                rvalid <= 1'b1;
            end
            if (rvalid && rready) begin
                rvalid <= 1'b0;
                rlast  <= 1'b0;
            end
        end
    end
endmodule
`default_nettype wire
