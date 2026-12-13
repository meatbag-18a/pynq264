// Bench top for the reference-store masters: enc_axird (as the refill channel) and enc_axiwr
// (as the reconstruction channel), side by side as in enc_top.
`timescale 1ps / 1ps
module refstore_tb (
    input  wire        clk,
    input  wire        rst,
    input  wire        flush,
    output wire        rr_idle, rr_err, rw_idle, rw_err, rw_flushing,
    input  wire        rd_req_valid, output wire rd_req_ready,
    input  wire [31:0] rd_req_addr,  input  wire [5:0] rd_req_len,
    output wire        rd_valid, input wire rd_ready, output wire [63:0] rd_data, output wire rd_last,
    input  wire        wr_req_valid, output wire wr_req_ready,
    input  wire [31:0] wr_req_addr,  input  wire [5:0] wr_req_len,
    input  wire        wr_valid, output wire wr_ready, input wire [63:0] wr_data,
    output wire [31:0] ref_araddr, output wire [3:0] ref_arlen, output wire ref_arvalid,
    input  wire        ref_arready,
    input  wire [63:0] ref_rdata,  input  wire [1:0] ref_rresp, input  wire ref_rlast,
    input  wire        ref_rvalid, output wire       ref_rready,
    output wire [31:0] rec_awaddr, output wire [3:0] rec_awlen, output wire rec_awvalid,
    input  wire        rec_awready,
    output wire [63:0] rec_wdata,  output wire [7:0] rec_wstrb, output wire rec_wlast,
    output wire        rec_wvalid, input  wire       rec_wready,
    input  wire [1:0]  rec_bresp,  input  wire       rec_bvalid, output wire rec_bready
);
    enc_axird refrd (.clk(clk), .rst(rst), .flush(flush), .idle(rr_idle), .err(rr_err),
        .req_valid(rd_req_valid), .req_ready(rd_req_ready), .req_addr(rd_req_addr), .req_len(rd_req_len),
        .dat_valid(rd_valid), .dat_ready(rd_ready), .dat_data(rd_data), .dat_last(rd_last),
        .araddr(ref_araddr), .arlen(ref_arlen), .arvalid(ref_arvalid), .arready(ref_arready),
        .rdata(ref_rdata), .rresp(ref_rresp), .rlast(ref_rlast), .rvalid(ref_rvalid), .rready(ref_rready));
    enc_axiwr recwr (.clk(clk), .rst(rst), .flush(flush), .idle(rw_idle), .flushing(rw_flushing), .err(rw_err),
        .req_valid(wr_req_valid), .req_ready(wr_req_ready), .req_addr(wr_req_addr), .req_len(wr_req_len),
        .dat_valid(wr_valid), .dat_ready(wr_ready), .dat_data(wr_data),
        .awaddr(rec_awaddr), .awlen(rec_awlen), .awvalid(rec_awvalid), .awready(rec_awready),
        .wdata(rec_wdata), .wstrb(rec_wstrb), .wlast(rec_wlast), .wvalid(rec_wvalid), .wready(rec_wready),
        .bresp(rec_bresp), .bvalid(rec_bvalid), .bready(rec_bready));
endmodule
