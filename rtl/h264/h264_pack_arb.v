// h264_pack_arb: packer input arbiter for S3 (Phase 6b R1, docs/h264-core.md
// §5 "packer input"). N sources (slice-header writer, MB-layer writer,
// CAVLC, ...) each send transactions of words (valid/ready, s_last on the
// last word); the grant goes to one source for a whole transaction and is
// never revoked before its last word has been transferred.
//
// The S3 sequencer keeps syntax order with `allow` (one bit per source):
// a grant is only given to an allowed source (lowest index first if several
// are allowed); `allow` is sampled only when no transaction is open. A
// grant given in a cycle is locked from then on, so the master side's
// valid/data obey valid/ready even if a higher-priority source appears.
// Word format as h264_packer's input (cmd, bits, len).
`timescale 1ns / 1ps
module h264_pack_arb #(
    parameter N = 3,
    parameter NAME = "h264_pack_arb"
) (
    input                 clk,
    input                 rst,
    input      [N-1:0]    allow,
    input      [N-1:0]    s_valid,
    output     [N-1:0]    s_ready,
    input      [2*N-1:0]  s_cmd,
    input      [32*N-1:0] s_bits,
    input      [6*N-1:0]  s_len,
    input      [N-1:0]    s_last,
    output                m_valid,
    input                 m_ready,
    output reg [1:0]      m_cmd,
    output reg [31:0]     m_bits,
    output reg [5:0]      m_len,
    output reg            m_last,
    // simulation: total errors of the in-module checkers (0 without SIM)
    output     [31:0]     sim_n_err
);
    reg  [N-1:0] own;               // locked grant (one-hot), 0 = none
    wire [N-1:0] req = s_valid & allow;
    wire [N-1:0] pick = req & (~req + 1'b1);        // lowest requesting index
    wire [N-1:0] gnt = (own != {N{1'b0}}) ? own : pick;
    assign m_valid = |(gnt & s_valid);
    assign s_ready = gnt & {N{m_ready}};
    wire         fire = m_valid && m_ready;

    integer i;
    always @* begin
        m_cmd = 2'd0; m_bits = 32'd0; m_len = 6'd0; m_last = 1'b0;
        for (i = 0; i < N; i = i + 1)
            if (gnt[i]) begin
                m_cmd  = s_cmd[2 * i +: 2];
                m_bits = s_bits[32 * i +: 32];
                m_len  = s_len[6 * i +: 6];
                m_last = s_last[i];
            end
    end

    always @(posedge clk)
        if (rst)
            own <= {N{1'b0}};
        else
            own <= (fire && m_last) ? {N{1'b0}} : gnt;

`ifdef SIM
    wire [31:0] e_own, e_m;
    wire [32*N-1:0] e_s;
    port_owner_check #(.N(N), .NAME(NAME), .CHECK_GRANT(1)) u_chk_own (
        .clk(clk), .rst(rst), .we(s_valid & s_ready), .req(req), .gnt(gnt),
        .done(gnt & {N{fire && m_last}}), .error(), .n_err(e_own), .n_txn());
    vr_check #(.W(41), .NAME({NAME, ".m"})) u_chk_m (
        .clk(clk), .rst(rst), .valid(m_valid), .ready(m_ready),
        .data({m_cmd, m_bits, m_len, m_last}), .error(), .n_err(e_m), .n_xfer());
    genvar g;
    for (g = 0; g < N; g = g + 1) begin : g_chk
        vr_check #(.W(41), .NAME({NAME, ".s"})) u_chk_s (
            .clk(clk), .rst(rst), .valid(s_valid[g]), .ready(s_ready[g]),
            .data({s_cmd[2 * g +: 2], s_bits[32 * g +: 32], s_len[6 * g +: 6], s_last[g]}),
            .error(), .n_err(e_s[32 * g +: 32]), .n_xfer());
    end
    reg  [31:0] e_sum;
    always @* begin
        e_sum = e_own + e_m;
        for (i = 0; i < N; i = i + 1)
            e_sum = e_sum + e_s[32 * i +: 32];
    end
    assign sim_n_err = e_sum;
`else
    assign sim_n_err = 32'd0;
`endif
endmodule
