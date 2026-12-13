// Black box of rtl/h264/h264_core.v (its port list, copied) for per-block synthesis of the
// encoder half without the core: rtl/top/blk_syn.sh enc_top enc_top. Not for simulation or
// for the real build.
(* blackbox *)
module h264_core #(
    parameter CX_LAT = 2            // context store read latency (fixed: BRAM + output register)
) (
    input              clk,
    input              rst,
    // ---- per-frame control (spec 4.4), sampled at start && !busy
    input              start,
    output             busy,
    output             done,
    input      [6:0]   mb_width,
    input      [6:0]   mb_height,
    input      [5:0]   qp,
    input              slice_type,  // 0 I, 1 P
    input              idr,
    input      [3:0]   frame_num,
    input      [15:0]  idr_pic_id,
    input      [23:0]  wd_limit,    // 0: watchdog off
    input      [31:0]  ref_base,    // P: reference picture (MB-tiled)
    input      [31:0]  rec_base,    // this picture's reconstruction
    // ---- status (valid after done)
    output     [31:0]  st_bits,
    output     [15:0]  st_mb_count,
    output     [15:0]  st_skip_count,
    output     [15:0]  st_intra_count,
    output     [31:0]  st_cycles,
    output     [23:0]  st_max_mb_cycles,   // max cycles between consecutive MB records into S3
    output             st_dropped,
    output             err_framing,
    output             err_watchdog,
    output             err_overflow,
    output             err_unsupported,
    // ---- pixel input (spec 4.1)
    input              pix_valid,
    output             pix_ready,
    input      [31:0]  pix_data,
    input              pix_sof,
    input              pix_eol,
    // ---- NAL out (spec 4.3)
    output             nal_valid,
    input              nal_ready,
    output     [31:0]  nal_data,
    output     [3:0]   nal_keep,
    output             nal_last,
    // ---- reference store (spec 4.2)
    output             rd_req_valid,
    input              rd_req_ready,
    output     [31:0]  rd_req_addr,
    output     [5:0]   rd_req_len,
    input              rd_valid,
    output             rd_ready,
    input      [63:0]  rd_data,
    input              rd_last,
    output             wr_req_valid,
    input              wr_req_ready,
    output     [31:0]  wr_req_addr,
    output     [5:0]   wr_req_len,
    output             wr_valid,
    input              wr_ready,
    output     [63:0]  wr_data,
    output             wr_last,
    // ---- reconstruction monitor (s2_ipred rec_* blocks as p_recwr takes them)
    output             rec_valid,
    output     [127:0] rec_data,    // sample (x, y) of the 4x4 block at [8(x + 4y) +: 8]
    output     [4:0]   rec_blk,     // 0-15 luma4x4BlkIdx, 16-19 Cb, 20-23 Cr chroma4x4BlkIdx
    output     [6:0]   rec_mbx,
    output     [6:0]   rec_mby,
    // ---- simulation: protocol-checker errors (0 when built without SIM)
    output     [31:0]  sim_n_err
);
endmodule
