// h264_packer: bit packer + emulation prevention + NAL framing for the new
// mode A core (S3, Phase 6b R1, docs/h264-core.md §2, §4.3, D2).
//
// Input: one token per cycle (valid/ready):
//   in_cmd = 0 DATA : in_bits[in_len-1:0] appended to the RBSP, MSB first,
//                     in_len 1..32
//            1 NAL  : start of a NAL unit: emits 00 00 00 01 and the NAL
//                     header byte in_bits[7:0], without emulation
//                     prevention. The RBSP must be byte-aligned and empty
//                     (i.e. the previous NAL was closed with END).
//            2 END  : rbsp_trailing_bits (stop bit, zeros to a byte
//                     boundary); the NAL is flushed, nal_last marks its
//                     last word.
// Output (§4.3): nal_data 32 bits, first byte in bits 7:0, nal_keep (only
// the last word of a NAL may be partial), nal_last.
//
// Pipeline (timing first, D9): A1 (MSB-align the word: shift by 32-len)
// -> A2 (64-bit accumulator: OR the word in at the fill level, emit 4
// bytes when >= 32 bits are held) -> E1 (emulation-prevention flags,
// 4 bytes/cycle: insert 03 after 00 00 when the next byte <= 03) -> E2
// (place up to 6 bytes) -> R (12-byte buffer, 4 bytes out per cycle)
// -> output FIFO (4 words). Every stage moves on valid/ready from
// registered state; the output FIFO decouples nal_ready. Each FIFO side
// owns its pointer (HH-8). Throughput: 1 token/cycle in, 4 bytes/cycle out.
`timescale 1ns / 1ps
module h264_packer #(
    // bench self-test only: 1 = no emulation prevention after a word
    // boundary (zero count reset per group), 2 = a byte group is lost when
    // the output buffer is full
    parameter BUG = 0
) (
    input             clk,
    input             rst,
    input             in_valid,
    output            in_ready,
    input      [1:0]  in_cmd,
    input      [31:0] in_bits,
    input      [5:0]  in_len,
    output            nal_valid,
    input             nal_ready,
    output     [31:0] nal_data,
    output     [3:0]  nal_keep,
    output            nal_last,
    // simulation: total errors of the in-module checkers (0 without SIM)
    output     [31:0] sim_n_err
);
    localparam [1:0] C_DATA = 2'd0, C_NAL = 2'd1, C_END = 2'd2;

    // =====================================================================
    // A1: align the word to the MSB of 32 bits
    // =====================================================================
    reg         a1_valid;
    reg  [1:0]  a1_cmd;
    reg  [31:0] a1_w;
    reg  [5:0]  a1_len;
    reg  [7:0]  a1_hdr;
    wire        a2_take;
    wire        a1_rdy = !a1_valid || a2_take;
    assign in_ready = a1_rdy;
    always @(posedge clk) begin
        if (rst)
            a1_valid <= 1'b0;
        else if (a1_rdy) begin
            a1_valid <= in_valid;
            a1_cmd   <= in_cmd;
            a1_hdr   <= in_bits[7:0];
            if (in_cmd == C_END) begin
                a1_w   <= 32'h8000_0000;            // stop bit
                a1_len <= 6'd1;
            end else begin
                a1_w   <= in_bits << (6'd32 - in_len);
                a1_len <= in_len;
            end
        end
    end

    // =====================================================================
    // A2: bit accumulator -> byte groups {bytes (first in 31:24), cnt, raw, last}
    // =====================================================================
    reg  [63:0] acc;                // valid bits at the top
    reg  [5:0]  nacc;               // < 32 between tokens
    reg         hdr_pend;           // NAL token: header byte still to emit
    reg         g_valid;
    reg  [31:0] g_b;
    reg  [2:0]  g_cnt;
    reg         g_raw, g_last;
    wire        e1_take;
    wire        g_rdy = !g_valid || e1_take;

    wire [63:0] acc1 = acc | ({a1_w, 32'd0} >> nacc[4:0]);
    wire [6:0]  n1 = {1'b0, nacc} + {1'b0, a1_len};
    wire        a2_go = a1_valid && g_rdy;
    assign a2_take = a2_go && !(a1_cmd == C_NAL && !hdr_pend);
    wire [2:0]  end_cnt = (n1[5:0] + 6'd7) >> 3;    // bytes incl. padding, 1..4

    always @(posedge clk) begin
        if (rst) begin
            acc      <= 64'd0;
            nacc     <= 6'd0;
            hdr_pend <= 1'b0;
            g_valid  <= 1'b0;
        end else if (g_rdy) begin
            g_valid <= 1'b0;
            if (a1_valid) begin
                case (a1_cmd)
                    C_NAL: begin
                        g_valid  <= 1'b1;
                        g_raw    <= 1'b1;
                        g_last   <= 1'b0;
                        if (!hdr_pend) begin
                            g_b      <= 32'h0000_0001;
                            g_cnt    <= 3'd4;
                            hdr_pend <= 1'b1;
                        end else begin
                            g_b      <= {a1_hdr, 24'd0};
                            g_cnt    <= 3'd1;
                            hdr_pend <= 1'b0;
                        end
                    end
                    C_END: begin
                        g_valid <= 1'b1;
                        g_raw   <= 1'b0;
                        g_last  <= 1'b1;
                        g_b     <= acc1[63:32];
                        g_cnt   <= end_cnt;
                        acc     <= 64'd0;
                        nacc    <= 6'd0;
                    end
                    default: begin
                        g_raw  <= 1'b0;
                        g_last <= 1'b0;
                        g_b    <= acc1[63:32];
                        g_cnt  <= 3'd4;
                        if (n1 >= 7'd32) begin
                            g_valid <= 1'b1;
                            acc     <= {acc1[31:0], 32'd0};
                            nacc    <= n1[5:0] - 6'd32;
                        end else begin
                            acc     <= acc1;
                            nacc    <= n1[5:0];
                        end
                    end
                endcase
            end
        end
    end
`ifdef SIM
    reg  [31:0] e_nal;
    always @(posedge clk)
        if (rst)
            e_nal <= 32'd0;
        else if (a2_go && a1_cmd == C_NAL && !hdr_pend && nacc != 6'd0) begin
            $display("%0t: h264_packer: ERROR: NAL start with %0d RBSP bits pending", $time, nacc);
            e_nal <= e_nal + 32'd1;
        end
`endif

    // =====================================================================
    // E1: emulation-prevention flags (4 bytes per cycle)
    // =====================================================================
    reg         e1_valid;
    reg  [31:0] e1_b;
    reg  [2:0]  e1_cnt;
    reg  [3:0]  e1_ins;             // insert 03 before byte i
    reg         e1_last;
    reg  [1:0]  zc;                 // trailing zero bytes written (saturated at 2)
    wire        e2_take;
    wire        e1_rdy = !e1_valid || e2_take;
    assign      e1_take = g_valid && e1_rdy;

    reg  [3:0]  ins;
    reg  [1:0]  z;
    integer     ei;
    reg  [7:0]  bb;
    always @* begin
        z = (BUG == 1) ? 2'd0 : zc;
        ins = 4'd0;
        for (ei = 0; ei < 4; ei = ei + 1) begin
            bb = g_b[31 - 8 * ei -: 8];
            if (ei < g_cnt) begin
                if (!g_raw && z == 2'd2 && bb <= 8'd3) begin
                    ins[ei] = 1'b1;
                    z = 2'd0;
                end
                z = (bb == 8'd0) ? ((z == 2'd2) ? 2'd2 : z + 2'd1) : 2'd0;
            end
        end
    end

    always @(posedge clk) begin
        if (rst) begin
            e1_valid <= 1'b0;
            zc       <= 2'd0;
        end else if (e1_rdy) begin
            e1_valid <= g_valid;
            e1_b     <= g_b;
            e1_cnt   <= g_cnt;
            e1_ins   <= ins;
            e1_last  <= g_last;
            if (g_valid)
                zc <= g_last ? 2'd0 : z;
        end
    end

    // =====================================================================
    // E2: place bytes and inserted 03s: up to 6 bytes, first in 47:40
    // =====================================================================
    reg         e2_valid;
    reg  [47:0] e2_b;
    reg  [2:0]  e2_cnt;
    reg         e2_last;
    wire        r_take;
    wire        e2_rdy = !e2_valid || r_take;
    assign      e2_take = e1_valid && e2_rdy;

    reg  [47:0] pb;
    reg  [2:0]  pn;
    integer     pi;
    always @* begin
        pb = 48'd0;
        pn = 3'd0;
        for (pi = 0; pi < 4; pi = pi + 1)
            if (pi < e1_cnt) begin
                if (e1_ins[pi]) begin
                    pb[47 - 8 * pn -: 8] = 8'h03;
                    pn = pn + 3'd1;
                end
                pb[47 - 8 * pn -: 8] = e1_b[31 - 8 * pi -: 8];
                pn = pn + 3'd1;
            end
    end

    always @(posedge clk) begin
        if (rst)
            e2_valid <= 1'b0;
        else if (e2_rdy) begin
            e2_valid <= e1_valid;
            e2_b     <= pb;
            e2_cnt   <= pn;
            e2_last  <= e1_last;
        end
    end

    // =====================================================================
    // R: 12-byte buffer (byte k = k-th byte out), 4 bytes per cycle out
    // =====================================================================
    reg  [7:0]  rb [0:11];
    reg  [3:0]  held;
    reg         fl;                 // a NAL's last byte is in the buffer
    wire        of_full;
    wire        r_push = ((held >= 4'd4) || (fl && held != 4'd0)) && !of_full;
    wire [3:0]  r_out = r_push ? ((held >= 4'd4) ? 4'd4 : held) : 4'd0;
    wire        r_lastw = fl && held <= 4'd4;
    wire        r_store = e2_valid && (held <= 4'd6) && !fl;
    // BUG 2 (self-test): a group arriving while the output FIFO is full is dropped
    assign      r_take = r_store || (BUG == 2 && e2_valid && of_full);
    wire [3:0]  r_base = held - r_out;              // append offset after the shift
    integer     ri;
    always @(posedge clk) begin
        if (rst) begin
            held <= 4'd0;
            fl   <= 1'b0;
        end else begin
            for (ri = 0; ri < 12; ri = ri + 1) begin
                if (r_store && ri >= r_base && ri < r_base + e2_cnt)
                    rb[ri] <= e2_b[47 - 8 * (ri - r_base) -: 8];
                else if (ri + r_out < 12)
                    rb[ri] <= rb[ri + r_out];
            end
            held <= held - r_out + (r_store ? {1'b0, e2_cnt} : 4'd0);
            if (r_store && e2_last)
                fl <= 1'b1;
            else if (r_push && r_lastw)
                fl <= 1'b0;
        end
    end

    // output FIFO, 4 words {last, keep, data}; write pointer owned by R
    reg  [36:0] of_m [0:3];
    reg  [2:0]  of_wp, of_rp;
    assign of_full = (of_wp[1:0] == of_rp[1:0]) && (of_wp[2] != of_rp[2]);
    assign nal_valid = (of_wp != of_rp);
    assign {nal_last, nal_keep, nal_data} = of_m[of_rp[1:0]];
    wire   nal_fire = nal_valid && nal_ready;
    wire [3:0] r_keep = (r_out == 4'd4) ? 4'hF : (r_out == 4'd3) ? 4'h7 : (r_out == 4'd2) ? 4'h3 : 4'h1;
    always @(posedge clk) begin
        if (rst)
            of_wp <= 3'd0;
        else if (r_push) begin
            of_m[of_wp[1:0]] <= {r_lastw, r_keep,
                                 (r_out > 4'd3) ? rb[3] : 8'd0, (r_out > 4'd2) ? rb[2] : 8'd0,
                                 (r_out > 4'd1) ? rb[1] : 8'd0, rb[0]};
            of_wp <= of_wp + 3'd1;
        end
    end
    always @(posedge clk) begin
        if (rst)
            of_rp <= 3'd0;
        else if (nal_fire)
            of_rp <= of_rp + 3'd1;
    end

`ifdef SIM
    wire [31:0] e_in, e_out, e_live;
    vr_check #(.W(40), .NAME("h264_packer.in")) u_chk_in (
        .clk(clk), .rst(rst), .valid(in_valid), .ready(in_ready),
        .data({in_cmd, in_len, in_bits}), .error(), .n_err(e_in), .n_xfer());
    vr_check #(.W(37), .NAME("h264_packer.nal")) u_chk_out (
        .clk(clk), .rst(rst), .valid(nal_valid), .ready(nal_ready),
        .data({nal_last, nal_keep, nal_data}), .error(), .n_err(e_out), .n_xfer());
    liveness_check #(.N(16), .NAME("h264_packer.progress")) u_chk_live (
        .clk(clk), .rst(rst), .start(1'b0), .done(1'b0),
        .busy((a1_valid || g_valid || e1_valid || e2_valid || held >= 4'd4 || fl || nal_valid) && nal_ready),
        .progress(nal_fire || (in_valid && in_ready)),
        .error(), .n_err(e_live), .outstanding(), .n_done(), .max_lat());
    assign sim_n_err = e_in + e_out + e_live + e_nal;
`else
    assign sim_n_err = 32'd0;
`endif
endmodule
