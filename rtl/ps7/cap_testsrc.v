// Synthetic audio stream in aud_fifo's format, for the HP0 probe top (Phase 5): lets the
// capture engine and sw/pump run on the board without an HDMI source.
//   header: [63] 1, [62:56] seq, [55:40] 0 (dropped), [38] disc (first block after enable),
//           [37] 1 (B), [35:33] fs code 2 (48 kHz), [32:0] PTS = previous + pts_step
//   sample: [58:48] 0 (flags), [47:24] R = ~L, [23:0] L = running sample count (from 0 at
//           enable)
// One word every `rate` clocks (minimum 1); a word not taken (s_ready low) is held and the
// wait counted in `stalls` (the real aud_fifo would drop instead: the PS can tell by the
// header's dropped field; here the stream stays gap-free so the PS can check every sample).
`default_nettype none
module cap_testsrc (
    input  wire        clk,
    input  wire        en,
    input  wire [15:0] rate,         // clocks per word
    input  wire [7:0]  blk,          // samples per block (1..192)
    input  wire [15:0] pts_step,     // PTS increment per block
    output reg         m_valid = 1'b0,
    output reg  [63:0] m_data,
    input  wire        m_ready,
    output reg  [31:0] words = 0,
    output reg  [31:0] stalls = 0
);
    reg [15:0] tmr = 0;
    reg [7:0]  n = 0;                // samples left in the current block (0: header next)
    reg [6:0]  seq = 0;
    reg [32:0] pts = 0;
    reg [23:0] smp = 0;
    reg        first = 1'b1;
    always @(posedge clk) begin
        if (!en) begin
            m_valid <= 1'b0; tmr <= 0; n <= 0; seq <= 0; pts <= 0; smp <= 0; first <= 1'b1;
        end else if (m_valid) begin
            if (m_ready) begin
                m_valid <= 1'b0;
                words   <= words + 32'd1;
            end else
                stalls  <= stalls + 32'd1;
        end else if (tmr + 16'd1 >= rate) begin
            tmr     <= 0;
            m_valid <= 1'b1;
            if (n == 0) begin
                m_data <= {1'b1, seq, 16'd0, 1'b0, first, 1'b1, 1'b0, 3'd2, pts};
                seq    <= seq + 7'd1;
                pts    <= pts + pts_step;
                first  <= 1'b0;
                n      <= (blk == 0) ? 8'd1 : blk;
            end else begin
                m_data <= {16'd0, ~smp, smp};
                smp    <= smp + 24'd1;
                n      <= n - 8'd1;
            end
        end else
            tmr <= tmr + 16'd1;
    end
endmodule
`default_nettype wire
