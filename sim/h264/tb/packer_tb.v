// Bench harness: 3 sources -> h264_pack_arb -> h264_packer (Phase 6b R1).
`timescale 1ps / 1ps
module packer_tb #(
    parameter BUG = 0
) (
    input         clk,
    input         rst,
    input  [2:0]  allow,
    input         s0_valid, s1_valid, s2_valid,
    output        s0_ready, s1_ready, s2_ready,
    input  [1:0]  s0_cmd, s1_cmd, s2_cmd,
    input  [31:0] s0_bits, s1_bits, s2_bits,
    input  [5:0]  s0_len, s1_len, s2_len,
    input         s0_last, s1_last, s2_last,
    output        nal_valid,
    input         nal_ready,
    output [31:0] nal_data,
    output [3:0]  nal_keep,
    output        nal_last
);
    wire        m_valid, m_ready, m_last;
    wire [1:0]  m_cmd;
    wire [31:0] m_bits;
    wire [5:0]  m_len;
    h264_pack_arb #(.N(3)) u_arb (
        .clk(clk), .rst(rst), .allow(allow),
        .s_valid({s2_valid, s1_valid, s0_valid}), .s_ready({s2_ready, s1_ready, s0_ready}),
        .s_cmd({s2_cmd, s1_cmd, s0_cmd}), .s_bits({s2_bits, s1_bits, s0_bits}),
        .s_len({s2_len, s1_len, s0_len}), .s_last({s2_last, s1_last, s0_last}),
        .m_valid(m_valid), .m_ready(m_ready), .m_cmd(m_cmd), .m_bits(m_bits),
        .m_len(m_len), .m_last(m_last));
    h264_packer #(.BUG(BUG)) u_pk (
        .clk(clk), .rst(rst), .in_valid(m_valid), .in_ready(m_ready), .in_cmd(m_cmd),
        .in_bits(m_bits), .in_len(m_len), .nal_valid(nal_valid), .nal_ready(nal_ready),
        .nal_data(nal_data), .nal_keep(nal_keep), .nal_last(nal_last));
endmodule
