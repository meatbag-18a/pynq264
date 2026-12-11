// p_recwr: reconstruction write path to the reference store (Phase 6b
// Track P, P1; docs/h264-pframes.md P1 "Write", docs/h264-core.md §4.2,
// D7). Bench: sim/h264/test_p_refwin.py (run.py p_refwin, harness
// tb/refwin_tb.v).
//
// Input: S2's recon port (s2_ipred rec_*, AB11): one 4x4 block per beat,
// sample (x, y) at [8(x + 4y) +: 8], rec_blk 0-15 luma4x4BlkIdx, 16-19 Cb,
// 20-23 Cr chroma4x4BlkIdx, with the MB position. Blocks of up to NSLOT
// consecutive MBs may arrive in any order (S2 issues two MBs at a time).
// Output: one write transaction per MB, in MB order, at rec_base + 384 n
// (n = raster MB address), len = 47, beats in tile order (luma rows 0-15,
// 2 beats per row, then Cb 8 beats, then Cr 8 beats), sample x of a beat
// at [8x +: 8] (refstore.pack_mb / beats).
//
// Assembly buffer: NSLOT MB slots (MB n in slot n mod NSLOT; a block of
// MB n waits while n >= written + NSLOT), 4 banks by row mod 4, 64 bit with
// 32-bit write enables, 12 words per MB per bank: a block is written in one
// cycle (4 rows, 4 banks), a beat read in one. NSLOT = 16 (6 KB, >= 10 MBs
// of write latency slack as the spec's 4 KB FIFO): 192 x 64 per bank,
// 4 BRAM36 in all. Every block is written once; a slot is freed when its
// last beat has left the buffer.
//
// BUG (broken variants for the bench self-test): 1 block 23 of every MB
// into the next MB's slot, 2 tile address step 256 instead of 384.
//
// Abort: the open write transaction (request offered or accepted) is
// finished from its full slot; then nothing more is requested and blocks are
// taken and dropped until the next start. busy while a transaction is open.
//
// `start` (every picture, I and P) latches rec_base / mb_width and resets
// the MB counter; `written` counts MBs whose last beat was accepted.
`timescale 1ps / 1ps
module p_recwr #(
    parameter NSLOT = 16,           // power of 2
    parameter SW    = 4,            // log2(NSLOT)
    parameter BUG   = 0             // 1: block 23 into the next MB's slot, 2: tile address step 256
) (
    input              clk,
    input              rst,
    input              start,
    input              abort,       // frame dropped: finish an accepted write, drop the rest
    output             busy,        // a write transaction is open
    input      [6:0]   mb_width,
    input      [31:0]  rec_base,
    output reg [13:0]  written,
    // recon in
    input              rec_valid,
    output             rec_ready,
    input      [127:0] rec_data,
    input      [4:0]   rec_blk,
    input      [6:0]   rec_mbx,
    input      [6:0]   rec_mby,
    // reference store write channel (spec §4.2)
    output reg         wr_req_valid,
    input              wr_req_ready,
    output reg [31:0]  wr_req_addr,
    output     [5:0]   wr_req_len,
    output             wr_valid,
    input              wr_ready,
    output     [63:0]  wr_data,
    output             wr_last
);
    localparam DEPTH = 12 * NSLOT;
    assign wr_req_len = 6'd47;

    reg  [6:0]  fw;
    always @(posedge clk) if (start) fw <= mb_width;

    // ---------------------------------------------------------------- input stages
    // A: capture; B: MB address n = mby * mbw + mbx; then wait for the slot
    reg         a_v, b_v;
    reg  [127:0] a_d, b_d;
    reg  [4:0]  a_blk, b_blk;
    reg  [6:0]  a_x, a_y;
    reg  [13:0] b_n;
    wire [13:0] lag = b_n - written;
    wire        b_go = b_v && lag < NSLOT;
    wire        a_go = a_v && (!b_v || b_go);
    reg         ab;                 // aborted: drop input, no new transactions
    assign rec_ready = ab || !a_v || a_go;
    always @(posedge clk) begin
        if (rst || start) ab <= 1'b0;
        else if (abort) ab <= 1'b1;
        if (rst || start || abort || ab) begin
            a_v <= 1'b0;
            b_v <= 1'b0;
        end else begin
            if (rec_ready) begin
                a_v <= rec_valid;
                a_d <= rec_data; a_blk <= rec_blk; a_x <= rec_mbx; a_y <= rec_mby;
            end
            if (a_go) begin
                b_v <= 1'b1;
                b_d <= a_d; b_blk <= a_blk;
                b_n <= a_y * fw + a_x;
            end else if (b_go)
                b_v <= 1'b0;
        end
    end

    // ---------------------------------------------------------------- buffer write
    wire [SW-1:0] b_slot = b_n[SW-1:0] + ((BUG == 1 && b_blk == 5'd23) ? 1'b1 : 1'b0);
    wire        b_luma = b_blk < 5'd16;
    wire [1:0]  b_bx = {b_blk[2], b_blk[0]}, b_by = {b_blk[3], b_blk[1]};
    wire        b_cr = b_blk >= 5'd20;
    wire [7:0]  b_base = {b_slot, 3'd0} + {b_slot, 2'd0};       // 12 slot
    wire [7:0]  b_wa = b_base + (b_luma ? {b_by, b_bx[1]} : 4'd8 + {b_cr, b_blk[1]});
    wire        b_half = b_luma ? b_bx[0] : b_blk[0];
    reg  [4:0]  cnt [0:NSLOT-1];
    integer s;

    // ---------------------------------------------------------------- writer
    // read beat rb of the slot of MB `written`: bank y & 3, word as above
    reg         req_done;           // request of MB `written` accepted
    reg  [5:0]  rb;                 // next beat to read from the buffer
    reg  [1:0]  fc;                 // output FIFO entries
    reg         rp_v;               // read in flight (data next cycle)
    reg  [5:0]  rp_b;
    wire [SW-1:0] w_slot = written[SW-1:0];
    wire [7:0]  w_base = {w_slot, 3'd0} + {w_slot, 2'd0};
    wire        rb_luma = rb < 6'd32;
    wire [3:0]  rb_y = rb_luma ? rb[4:1] : {1'b0, rb[2:0]};
    wire [7:0]  r_a = w_base + (rb_luma ? {rb_y[3:2], rb[0]} : 4'd8 + {rb[3], rb_y[2]});
    wire [1:0]  r_bank = rb_y[1:0];
    wire        f_pop = wr_valid && wr_ready;
    wire        rd_issue = req_done && rb != 6'd48 && (fc + rp_v - f_pop) < 2'd2;
    reg  [1:0]  rp_bank;

    genvar g;
    wire [63:0] bq [0:3];
    generate
        for (g = 0; g < 4; g = g + 1) begin : bk
            reg [63:0] m [0:DEPTH-1];
            reg [63:0] q;
            always @(posedge clk) begin
                if (b_go && !b_half) m[b_wa][31:0] <= b_d[32 * g +: 32];
                if (b_go && b_half) m[b_wa][63:32] <= b_d[32 * g +: 32];
                if (rd_issue && r_bank == g) q <= m[r_a];
            end
            assign bq[g] = q;
        end
    endgenerate

    // output FIFO (2 entries): head f0
    reg  [63:0] f0, f1;
    reg         l0, l1;
    assign wr_valid = fc != 2'd0;
    assign wr_data = f0;
    assign wr_last = l0;
    wire        push = rp_v;
    wire [63:0] pd = bq[rp_bank];
    wire        pl = rp_b == 6'd47;
    wire        slot_full = cnt[w_slot] == 5'd24;
    assign busy = wr_req_valid || req_done;

    always @(posedge clk) begin
        if (rst || start) begin
            written <= 14'd0;
            req_done <= 1'b0;
            wr_req_valid <= 1'b0;
            rb <= 6'd0;
            fc <= 2'd0;
            rp_v <= 1'b0;
            for (s = 0; s < NSLOT; s = s + 1) cnt[s] <= 5'd0;
            if (start) wr_req_addr <= rec_base;
        end else begin
            if (!wr_req_valid && !req_done && slot_full && !ab && !abort) wr_req_valid <= 1'b1;
            if (wr_req_valid && wr_req_ready) begin
                wr_req_valid <= 1'b0;
                req_done <= 1'b1;
            end
            rp_v <= rd_issue;
            rp_b <= rb;
            rp_bank <= r_bank;
            if (rd_issue) rb <= rb + 6'd1;
            // FIFO
            case ({push, f_pop})
            2'b10: begin
                if (fc == 2'd0) begin f0 <= pd; l0 <= pl; end
                else begin f1 <= pd; l1 <= pl; end
                fc <= fc + 2'd1;
            end
            2'b01: begin
                f0 <= f1; l0 <= l1;
                fc <= fc - 2'd1;
            end
            2'b11: begin
                if (fc == 2'd1) begin f0 <= pd; l0 <= pl; end
                else begin f0 <= f1; l0 <= l1; f1 <= pd; l1 <= pl; end
            end
            default: ;
            endcase
            // block counts; slot freed when its last beat leaves the FIFO
            for (s = 0; s < NSLOT; s = s + 1) begin
                if (b_go && b_slot == s) cnt[s] <= cnt[s] + 5'd1;
                if (f_pop && l0 && w_slot == s) cnt[s] <= 5'd0;
            end
            if (f_pop && l0) begin
                written <= written + 14'd1;
                wr_req_addr <= wr_req_addr + ((BUG == 2) ? 32'd256 : 32'd384);
                req_done <= 1'b0;
                rb <= 6'd0;
            end
        end
    end

`ifdef SIM
    integer n_err = 0;
    always @(posedge clk) begin
        if (!rst && !start && b_go && cnt[b_slot] == 5'd24 && !(f_pop && l0 && w_slot == b_slot)) begin
            $display("%0t ps: p_recwr: ERROR: block %0d of MB %0d into a full slot", $time, b_blk, b_n);
            n_err = n_err + 1;
        end
        if (!rst && b_v && b_n < written) begin
            $display("%0t ps: p_recwr: ERROR: block of MB %0d already written", $time, b_n);
            n_err = n_err + 1;
        end
    end
`endif
endmodule
