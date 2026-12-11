// h264_coef_feed: S3 coefficient reader (Phase 6b R1, docs/h264-core.md §2
// "coefficient buffer"). Takes block descriptors from h264_mbwriter, reads
// the block's rows from the coefficient buffer (BRAM read port, data one
// cycle after the address, registered output) and feeds h264_cavlc.
//
// Coefficient buffer layout: addr = {slot[1:0], blk[4:0], row[1:0]} with
// S2's block numbering (s2_xform co_blk; one 64-bit word per raster row,
// level x in bits 16x+15:16x): 0-15 luma4x4BlkIdx, 16-19 Cb AC, 20-23 Cr
// AC, 24 I16 luma DC (4 rows, raster by block position), 25/26 Cb/Cr DC
// (row 0, raster 2x2). The zig-zag is applied in h264_cavlc.
// slot_free pulses when the data of the last read of an MB has come back
// (or RD_LAT cycles after an MB's kind-3 descriptor, for an MB without
// blocks), one pulse per MB, in MB order.
// Reads are issued only with room in the 8-entry output FIFO (issue and
// read pointers owned by each side, HH-8), so BRAM latency never needs a
// stall of the read port. 8 entries cover the issue -> FIFO -> pop loop
// (~5 cycles at RD_LAT 2), so a continuously ready CAVLC gets one row per
// cycle (R1b: with 4 entries a block took ~5 cycles instead of 4).
`timescale 1ns / 1ps
module h264_coef_feed #(
    // cycles from cb_rd/cb_addr (registered here) to cb_data: 1 for a BRAM
    // read, 2 with the BRAM output register (spec: register BRAM outputs)
    parameter RD_LAT = 2,
    // bench self-test only: 1 = the room check allows 9 rows (the FIFO
    // overwrites its oldest row when the CAVLC stalls)
    parameter BUG = 0
) (
    input             clk,
    input             rst,
    input             d_valid,
    output            d_ready,
    input      [1:0]  d_slot,
    input      [4:0]  d_id,
    input      [1:0]  d_kind,
    input      [4:0]  d_nc,
    input             d_mblast,
    // coefficient buffer read port
    output reg        cb_rd,
    output reg [8:0]  cb_addr,      // {slot, blk, row}
    input      [63:0] cb_data,
    // CAVLC input
    output            c_valid,
    input             c_ready,
    output     [63:0] c_data,
    output     [1:0]  c_kind,
    output     [4:0]  c_nc,
    output reg        slot_free,
    // simulation: total errors of the in-module checkers (0 without SIM)
    output     [31:0] sim_n_err
);
    reg  [1:0]  beat;
    wire [1:0]  nbeat = (d_kind == 2'd2) ? 2'd0 : 2'd3;     // last beat index
    // descriptor id (h264_mbwriter: 0-15 luma, 16 I16 DC, 17/18 chroma DC,
    // 19-26 chroma AC) -> S2 block number
    wire [4:0]  blk = (d_id < 5'd16) ? d_id : (d_id == 5'd16) ? 5'd24 :
                      (d_id <= 5'd18) ? d_id + 5'd8 : d_id - 5'd3;
    // FIFO: issue pointer (reads issued), write pointer (data arrived), read pointer
    reg  [3:0]  ip, wp, rp;
    wire        room = (ip - rp) < ((BUG == 1) ? 4'd9 : 4'd8);
    wire        dummy = (d_kind == 2'd3);
    wire        issue = d_valid && !dummy && room;
    wire        blk_end = dummy ? d_valid : (issue && beat == nbeat);
    assign d_ready = blk_end;

    reg  [70:0] fm [0:7];
    reg  [RD_LAT:0] p_rd;           // read in flight, by age (p_rd[0] = cb_rd)
    reg  [6:0]  p_meta [0:RD_LAT];  // kind, nc of the reads in flight
    reg  [RD_LAT:0] p_free;
    integer     k;
    always @(posedge clk) begin
        if (rst) begin
            beat <= 2'd0;
            ip <= 4'd0;
            cb_rd <= 1'b0;
            p_rd <= {(RD_LAT + 1){1'b0}};
            wp <= 4'd0;
            slot_free <= 1'b0;
            p_free <= {(RD_LAT + 1){1'b0}};
        end else begin
            cb_rd <= issue;
            cb_addr <= {d_slot, blk, beat};
            p_rd <= {p_rd[RD_LAT - 1:0], issue};
            p_meta[0] <= {d_kind, d_nc};
            for (k = 1; k <= RD_LAT; k = k + 1)
                p_meta[k] <= p_meta[k - 1];
            p_free <= {p_free[RD_LAT - 1:0], blk_end && d_mblast};
            slot_free <= p_free[RD_LAT];
            if (issue) begin
                ip <= ip + 4'd1;
                beat <= (beat == nbeat) ? 2'd0 : beat + 2'd1;
            end
            if (p_rd[RD_LAT]) begin         // BRAM data valid this cycle
                fm[wp[2:0]] <= {p_meta[RD_LAT], cb_data};
                wp <= wp + 4'd1;
            end
        end
    end
    // read side
    assign c_valid = (wp != rp);
    assign {c_kind, c_nc, c_data} = fm[rp[2:0]];
    always @(posedge clk)
        if (rst)
            rp <= 4'd0;
        else if (c_valid && c_ready)
            rp <= rp + 4'd1;

`ifdef SIM
    vr_check #(.W(71), .NAME("h264_coef_feed.cavlc")) u_chk_c (
        .clk(clk), .rst(rst), .valid(c_valid), .ready(c_ready),
        .data({c_kind, c_nc, c_data}), .error(), .n_err(sim_n_err), .n_xfer());
`else
    assign sim_n_err = 32'd0;
`endif
endmodule
