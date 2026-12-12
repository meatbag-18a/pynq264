// Formal harness for the S3 packer input arbiter (rtl/h264/h264_pack_arb.v),
// F2 (PLAN.md "Later TODOs (verification)"; docs/h264-core.md section 5).
//
// The real h264_pack_arb (N = 3, as in h264_core) is driven by three
// abstract sources and an abstract packer:
//   source i   valid/ready: once s_valid[i] is up it stays up, with cmd /
//              bits / len / last stable, until s_ready[i]. A transaction
//              is 1..L_MAX words (s_last forced on word L_MAX). The bits
//              carry a tag {source, word number} so the mux can be checked.
//   packer     m_ready free (fair within K_RDY cycles in the live checks).
//   allow      the S3 sequencer (h264_mbwriter: one-hot from its order
//              FIFO, popped on txn_done = the packer's last-word transfer):
//              one-hot or zero, and it changes only from zero or in the
//              cycle after a last-word transfer. With `define F_ANY_ALLOW
//              allow is completely free (no assumption) and only the
//              safety assertions that do not depend on the sequencer stay.
//
// The RTL's lock register `own` is exposed as an output port by the .sby
// script (yosys `expose`, the RTL file is unchanged), for the induction
// helper invariants only.
//
// Assertions (shadow transaction f_open / f_own from the s_* transfers):
//   one-hot-or-zero grant (s_ready, and own);
//   a transfer comes only from a valid source (fire == |(s_valid & s_ready));
//   grant only to a requester: a transfer of source i needs allow[i]
//   (sequencer environment only);
//   grant held for the whole transaction: between the first and the last
//   word of source i, no other source transfers, and m_* is source i's;
//   master side obeys valid/ready: m_valid && !m_ready -> m_valid and m_*
//   stable next cycle (the lock, "never revoked");
//   m_* is the granted source's word;
//   bounded response (sequencer environment): a valid, allowed source
//   transfers a word within K_RDY cycles.
`default_nettype none
`timescale 1ns / 1ps
module pack_arb_fv #(
    parameter L_MAX = 4,                // words per transaction, at most
    parameter K_RDY = 3                 // m_ready at least once every K_RDY cycles (live checks)
) (
    input  wire       clk,
    input  wire       rst,
    input  wire [2:0] allow,
    input  wire [2:0] s_valid,
    input  wire [5:0] s_cmd,
    input  wire [17:0] s_len,
    input  wire [2:0] s_last,
    input  wire       m_ready
);
    localparam N = 3;
    wire [2:0]  s_ready;
    wire        m_valid, m_last;
    wire [1:0]  m_cmd;
    wire [31:0] m_bits;
    wire [5:0]  m_len;
    wire [2:0]  own;                    // exposed RTL lock register
    // word tags: {source (2), word number (3)}, rest 0
    reg  [2:0]  f_wn [0:2];             // words of the open transaction sent so far
    wire [95:0] s_bits = {{27'd0, 2'd2, f_wn[2]}, {27'd0, 2'd1, f_wn[1]}, {27'd0, 2'd0, f_wn[0]}};

    h264_pack_arb dut (
        .clk(clk), .rst(rst), .allow(allow), .s_valid(s_valid), .s_ready(s_ready),
        .s_cmd(s_cmd), .s_bits(s_bits), .s_len(s_len), .s_last(s_last),
        .m_valid(m_valid), .m_ready(m_ready), .m_cmd(m_cmd), .m_bits(m_bits), .m_len(m_len),
        .m_last(m_last), .sim_n_err(), .own(own));

    wire [2:0]  xfer = s_valid & s_ready;
    wire        fire = m_valid && m_ready;

`ifdef FORMAL
    reg f_past_valid = 1'b0;
    always @(posedge clk)
        f_past_valid <= 1'b1;
    always @(*)
        assume (rst == !f_past_valid);

    // ------------------------------------------------------------ sources
    genvar g;
    generate
        for (g = 0; g < N; g = g + 1) begin : g_src
            always @(posedge clk)
                if (rst)
                    f_wn[g] <= 3'd0;
                else if (xfer[g])
                    f_wn[g] <= s_last[g] ? 3'd0 : f_wn[g] + 1'b1;
            always @(*) begin
                if (s_valid[g] && f_wn[g] == L_MAX - 1) assume (s_last[g]);
            end
            always @(posedge clk)
                if (f_past_valid && !$past(rst) && $past(s_valid[g] && !s_ready[g]))
                    assume (s_valid[g] && $stable(s_cmd[2*g +: 2]) && $stable(s_len[6*g +: 6])
                            && $stable(s_last[g]));
        end
    endgenerate

    // ------------------------------------------------------------ sequencer
`ifndef F_ANY_ALLOW
    always @(*)
        assume ($onehot0(allow));
    always @(posedge clk)
        if (f_past_valid && !$past(rst) && $past(allow) != 3'd0 && !$past(fire && m_last))
            assume ($stable(allow));
    // packer fairness
    reg  [3:0] f_nrdy;
    always @(posedge clk)
        if (rst || m_ready) f_nrdy <= 4'd0;
        else f_nrdy <= f_nrdy + 1'b1;
    always @(*)
        if (f_nrdy >= K_RDY - 1) assume (m_ready);
`endif

    // ------------------------------------------------------------ shadow transaction
    reg        f_open;
    reg  [2:0] f_own;
    always @(posedge clk)
        if (rst)
            f_open <= 1'b0;
        else if (|xfer) begin
            f_open <= !(|(xfer & s_last));
            f_own <= xfer;
        end

    // ------------------------------------------------------------ safety
    integer i;
    always @(*)
        if (f_past_valid && !rst) begin
            assert ($onehot0(s_ready));
            assert ($onehot0(own));
            assert (fire == |xfer);
            if (f_open) begin
                assert ((xfer & ~f_own) == 3'd0);
                assert ((s_ready & ~f_own) == 3'd0);
                if (m_valid) assert ((s_valid & f_own) != 3'd0);
            end
            for (i = 0; i < N; i = i + 1)
                if (s_ready[i] && s_valid[i])
                    assert (m_valid && m_cmd == s_cmd[2*i +: 2] && m_bits == s_bits[32*i +: 32]
                            && m_len == s_len[6*i +: 6] && m_last == s_last[i]);
`ifndef F_ANY_ALLOW
            assert ((xfer & ~allow) == 3'd0);
`endif
        end
    // master side: valid held, word stable
    always @(posedge clk)
        if (f_past_valid && !$past(rst) && !rst && $past(m_valid && !m_ready))
            assert (m_valid && $stable(m_cmd) && $stable(m_bits) && $stable(m_len) && $stable(m_last));

    // helper invariants (tie the lock register to the shadow)
    always @(*)
        if (f_past_valid && !rst) begin
            if (f_open) assert (own == f_own);
            for (i = 0; i < N; i = i + 1) begin
                if (f_wn[i] != 3'd0) assert (f_open && f_own[i]);
                assert (f_wn[i] < L_MAX);
            end
            if (f_open) assert ((f_own == 3'b001 && f_wn[0] != 3'd0) || (f_own == 3'b010 && f_wn[1] != 3'd0)
                                || (f_own == 3'b100 && f_wn[2] != 3'd0));
            if (own != 3'd0 && !f_open) assert ((own & s_valid) != 3'd0);
`ifndef F_ANY_ALLOW
            if (own != 3'd0) assert ((own & allow) != 3'd0);
`endif
        end

    // ------------------------------------------------------------ bounded response
`ifndef F_ANY_ALLOW
    reg  [3:0] f_w0, f_w1, f_w2;        // cycles valid and allowed without a transfer
    always @(posedge clk)
        if (rst) begin
            f_w0 <= 4'd0; f_w1 <= 4'd0; f_w2 <= 4'd0;
        end else begin
            f_w0 <= (s_valid[0] && allow[0] && !xfer[0]) ? f_w0 + 1'b1 : 4'd0;
            f_w1 <= (s_valid[1] && allow[1] && !xfer[1]) ? f_w1 + 1'b1 : 4'd0;
            f_w2 <= (s_valid[2] && allow[2] && !xfer[2]) ? f_w2 + 1'b1 : 4'd0;
        end
    always @(*)
        if (f_past_valid && !rst) begin
            assert (f_w0 < K_RDY);
            assert (f_w1 < K_RDY);
            assert (f_w2 < K_RDY);
            assert (f_nrdy < K_RDY);
            if (f_w0 != 4'd0) assert (s_valid[0] && allow[0]);
            if (f_w1 != 4'd0) assert (s_valid[1] && allow[1]);
            if (f_w2 != 4'd0) assert (s_valid[2] && allow[2]);
            assert (f_w0 <= f_nrdy && f_w1 <= f_nrdy && f_w2 <= f_nrdy);
        end
`endif

    // ------------------------------------------------------------ covers
    reg  [1:0] f_ntx;                   // completed transactions (saturating)
    reg  [2:0] f_last_src;
    always @(posedge clk)
        if (rst) begin
            f_ntx <= 2'd0; f_last_src <= 3'd0;
        end else if (|(xfer & s_last)) begin
            if (f_ntx != 2'd3) f_ntx <= f_ntx + 1'b1;
            f_last_src <= xfer;
        end
    always @(posedge clk)
        if (f_past_valid && !rst) begin
            // a 3-word transaction with a stall (m_ready low) in the middle
            cover (fire && m_last && m_bits[2:0] == 3'd2 && $past(m_valid && !m_ready));
            // a third transaction, from source 2, right after one from source 1
            cover (f_ntx == 2'd2 && f_last_src == 3'b010 && xfer[2] && s_last[2]);
`ifdef F_ANY_ALLOW
            // a higher-priority source is valid and allowed during another's transaction
            cover (f_open && f_own == 3'b100 && s_valid[0] && allow[0] && xfer[2]);
`endif
        end
`endif
endmodule
`default_nettype wire
