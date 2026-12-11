// p_refwin: reference window cache, refill and aligner (Phase 6b Track P,
// P1; docs/h264-pframes.md, docs/h264-core.md §2, §4.2, D6/D7).
// INTERFACE STUB ONLY: no logic, not instantiated anywhere. Reference model:
// sim/h264/models/refstore.py (WindowCache, refill_order, first_user,
// last_user, luma_bank, chroma_bank).
//
// Storage: 3 MB-row slots (reference MB row r' in slot r' mod 3).
//   luma   4 row banks (line mod 4) x 3 column banks (8-px word mod 3),
//          64 bit, 12 lines x ceil(2 mb_width / 3) words each (24 BRAM36);
//   chroma 2 components x 2 column banks (word mod 2), 24 lines x
//          ceil(mb_width / 2) words each (12 BRAM36, D6).
// Refill: tiles in refstore.refill_order (MB rows 0 and 1 column-interleaved,
//   then raster), one 384-B read per tile on the §4.2 read channel
//   (rd_req_len = 47), up to 4 outstanding. Tile (c, r >= 3) is requested
//   only after S1 has finished MB last_user(c, r - 3) (s1_done_addr); S1 may
//   start MB n (win_ok) once every tile with first_user <= n has arrived.
//   P pictures only (I pictures: no reads).
// Read ports (S1):
//   luma  any 4 lines x 16 px at any integer (x, y) inside the picture, one
//         request per cycle, fixed latency (registered BRAM + align, D9);
//         4 requests per 16x16 candidate, to the SAD unit (in_b) and, after
//         the decision, to the prediction buffer (MC fetch);
//   chroma one 8-px line of one component per request at the final MV
//         (integer chroma MV in even-MV mode; 9 x 9 px + bilinear later).
// Out-of-picture coordinates are not supported in v1 (ME does not search
// them, spec §1); edge clamping is a later option (docs/h264-pframes.md P1).
`timescale 1ns / 1ps
module p_refwin (
    input              clk,
    input              rst,
    // frame
    input              start,          // P picture start (frame registers latched)
    input      [6:0]   mb_width,
    input      [6:0]   mb_height,
    input      [31:0]  ref_base,
    // S1 progress
    input      [13:0]  s1_next_addr,   // MB address S1 wants to start
    output             win_ok,         // its window is complete
    input              s1_done,        // pulse: S1 finished the current MB
    // reference store read channel (spec §4.2)
    output             rd_req_valid,
    input              rd_req_ready,
    output     [31:0]  rd_req_addr,
    output     [5:0]   rd_req_len,
    input              rd_valid,
    output             rd_ready,
    input      [63:0]  rd_data,
    input              rd_last,
    // luma read: 4 x 16 px at (x, y)
    input              ly_req,
    input      [10:0]  ly_x,           // picture coordinates (x + mvx), >= 0
    input      [10:0]  ly_y,
    input      [7:0]   ly_tag,
    output             ly_valid,
    output     [511:0] ly_data,        // sample 16 r + c at [8 (16 r + c) +: 8]
    output     [7:0]   ly_tag_out,
    // chroma read: 8 px of one line
    input              c_req,
    input              c_comp,         // 0 Cb, 1 Cr
    input      [9:0]   c_x,
    input      [9:0]   c_y,
    output             c_valid,
    output     [63:0]  c_data          // leftmost sample in bits 7:0
);
endmodule
