// M_AXI_GP0 address splitter: one AXI3 master (the PS) -> two AXI3 slaves (Phase 5).
// Slave 1 takes addresses with (addr & S1_MASK) == S1_MATCH (default 0x43C0_0000-0x43C0_FFFF
// within the GP0 window), slave 0 everything else (at the top level: Gate A's ps7_regs, which
// aliases over the window from 0x40000000). Splitters cascade (slave 1 -> another splitter).
//
// One write and one read transaction at a time (the register slaves accept one at a time
// anyway): AW is taken, forwarded to the selected slave, then W is passed through until
// WLAST, then B is passed back. Reads likewise (AR, then R until RLAST). The PS's GP0 master
// waits for awready/arready, so a second access simply queues. Single-beat accesses only
// (the slaves answer bursts with SLVERR; a write burst can hang as with ps7_regs).
`default_nettype none
module gp0_split #(
    parameter [31:0] S1_MASK  = 32'h3FFF_0000,
    parameter [31:0] S1_MATCH = 32'h03C0_0000
) (
    input  wire        aclk,
    input  wire        aresetn,
    // master side (from ps7 wrapper)
    input  wire [11:0] m_awid,   input  wire [31:0] m_awaddr, input  wire [3:0] m_awlen,
    input  wire        m_awvalid, output wire       m_awready,
    input  wire [31:0] m_wdata,  input  wire [3:0]  m_wstrb,  input  wire       m_wlast,
    input  wire        m_wvalid,  output wire       m_wready,
    output wire [11:0] m_bid,    output wire [1:0]  m_bresp,  output wire       m_bvalid,
    input  wire        m_bready,
    input  wire [11:0] m_arid,   input  wire [31:0] m_araddr, input  wire [3:0] m_arlen,
    input  wire        m_arvalid, output wire       m_arready,
    output wire [11:0] m_rid,    output wire [31:0] m_rdata,  output wire [1:0] m_rresp,
    output wire        m_rlast,  output wire        m_rvalid, input  wire       m_rready,
    // slave side: both slaves share the forwarded address/data; valids and readies per slave
    output reg  [11:0] s_awid,   output reg  [31:0] s_awaddr, output reg  [3:0] s_awlen,
    output wire [1:0]  s_awvalid, input wire [1:0]  s_awready,
    output wire [31:0] s_wdata,  output wire [3:0]  s_wstrb,  output wire       s_wlast,
    output wire [1:0]  s_wvalid,  input  wire [1:0] s_wready,
    input  wire [23:0] s_bid,    input  wire [3:0]  s_bresp,  input  wire [1:0] s_bvalid,
    output wire [1:0]  s_bready,
    output reg  [11:0] s_arid,   output reg  [31:0] s_araddr, output reg  [3:0] s_arlen,
    output wire [1:0]  s_arvalid, input wire [1:0]  s_arready,
    input  wire [23:0] s_rid,    input  wire [63:0] s_rdata,  input  wire [3:0] s_rresp,
    input  wire [1:0]  s_rlast,  input  wire [1:0]  s_rvalid, output wire [1:0] s_rready
);
    localparam [1:0] IDLE = 2'd0, ADDR = 2'd1, DATA = 2'd2, RESP = 2'd3;

    // ---- writes
    reg [1:0] ws = IDLE;
    reg       wt = 1'b0;                          // selected slave
    assign m_awready = aresetn && ws == IDLE;
    assign s_awvalid = (ws == ADDR) ? (wt ? 2'b10 : 2'b01) : 2'b00;
    assign s_wdata   = m_wdata;
    assign s_wstrb   = m_wstrb;
    assign s_wlast   = m_wlast;
    assign s_wvalid  = (ws == DATA && m_wvalid) ? (wt ? 2'b10 : 2'b01) : 2'b00;
    assign m_wready  = ws == DATA && s_wready[wt];
    assign m_bvalid  = ws == RESP && s_bvalid[wt];
    assign m_bid     = wt ? s_bid[23:12] : s_bid[11:0];
    assign m_bresp   = wt ? s_bresp[3:2] : s_bresp[1:0];
    assign s_bready  = (ws == RESP && m_bready) ? (wt ? 2'b10 : 2'b01) : 2'b00;
    always @(posedge aclk)
        if (!aresetn)
            ws <= IDLE;
        else case (ws)
            IDLE: if (m_awvalid) begin
                s_awid <= m_awid; s_awaddr <= m_awaddr; s_awlen <= m_awlen;
                wt <= (m_awaddr & S1_MASK) == S1_MATCH;
                ws <= ADDR;
            end
            ADDR: if (s_awready[wt]) ws <= DATA;
            DATA: if (m_wvalid && s_wready[wt] && m_wlast) ws <= RESP;
            RESP: if (s_bvalid[wt] && m_bready) ws <= IDLE;
        endcase

    // ---- reads
    reg [1:0] rs = IDLE;
    reg       rt = 1'b0;
    assign m_arready = aresetn && rs == IDLE;
    assign s_arvalid = (rs == ADDR) ? (rt ? 2'b10 : 2'b01) : 2'b00;
    assign m_rvalid  = rs == DATA && s_rvalid[rt];
    assign m_rid     = rt ? s_rid[23:12] : s_rid[11:0];
    assign m_rdata   = rt ? s_rdata[63:32] : s_rdata[31:0];
    assign m_rresp   = rt ? s_rresp[3:2] : s_rresp[1:0];
    assign m_rlast   = rt ? s_rlast[1] : s_rlast[0];
    assign s_rready  = (rs == DATA && m_rready) ? (rt ? 2'b10 : 2'b01) : 2'b00;
    always @(posedge aclk)
        if (!aresetn)
            rs <= IDLE;
        else case (rs)
            IDLE: if (m_arvalid) begin
                s_arid <= m_arid; s_araddr <= m_araddr; s_arlen <= m_arlen;
                rt <= (m_araddr & S1_MASK) == S1_MATCH;
                rs <= ADDR;
            end
            ADDR: if (s_arready[rt]) rs <= DATA;
            DATA: if (s_rvalid[rt] && m_rready && m_rlast) rs <= IDLE;
            default: rs <= IDLE;
        endcase
endmodule
`default_nettype wire
