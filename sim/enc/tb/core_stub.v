// Behavioural stand-in for rtl/h264/h264_core.v (same ports) for the bench `enc_stub`: it
// exercises every interface of the core with content the bench can predict, in a few
// hundred clocks per MB. Not an encoder. Per frame (start && !busy):
//   NAL word 0  {idr_pic_id, 4'd0, frame_num, 2'd0, qp}
//   NAL word 1  {14'd0, slice_type, idr, 1'b0, mb_height, 1'b0, mb_width}
//   per MB k    96 pixel beats (pix_sof / pix_eol checked as the core does: a mismatch
//               aborts the frame with err_framing), cs = fold of the beats;
//               P picture: one read of the tile at ref_base + 384 k, rs = fold of its beats;
//               one write of the tile at rec_base + 384 k: the MB's pixels, every byte
//               XOR (qp + 1);
//               NAL word cs ^ rs, then `nal_extra` more words (cs + j)
//   last word   32'hE0F00000 | number of MBs, 1 + frame_num % 4 bytes kept, nal_last
//   done        when the last word is out; st_bits = 8 x bytes, st_mb_count = MBs,
//               st_intra_count = MBs if idr else 1, st_skip_count = frame_num,
//               st_max_mb_cycles = 24'h012345 if qp = 51 else mb_width, st_cycles.
// Bench controls (set through the hierarchy): nal_extra, hang_mb (the MB index before
// which the stub stops for ever: the watchdog, wd_limit != 0, then drops the frame with
// err_watchdog; with wd_limit = 0 only a reset helps), slow (random pix_ready gaps).
`timescale 1ps / 1ps
module h264_core #(
    parameter CX_LAT = 2
) (
    input              clk,
    input              rst,
    input              start,
    output             busy,
    output reg         done,
    input      [6:0]   mb_width,
    input      [6:0]   mb_height,
    input      [5:0]   qp,
    input              slice_type,
    input              idr,
    input      [3:0]   frame_num,
    input      [15:0]  idr_pic_id,
    input      [23:0]  wd_limit,
    input      [31:0]  ref_base,
    input      [31:0]  rec_base,
    output reg [31:0]  st_bits,
    output reg [15:0]  st_mb_count,
    output reg [15:0]  st_skip_count,
    output reg [15:0]  st_intra_count,
    output reg [31:0]  st_cycles,
    output reg [23:0]  st_max_mb_cycles,
    output reg         st_dropped,
    output reg         err_framing,
    output reg         err_watchdog,
    output reg         err_overflow,
    output reg         err_unsupported,
    input              pix_valid,
    output             pix_ready,
    input      [31:0]  pix_data,
    input              pix_sof,
    input              pix_eol,
    output             nal_valid,
    input              nal_ready,
    output reg [31:0]  nal_data,
    output reg [3:0]   nal_keep,
    output reg         nal_last,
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
    output             rec_valid,
    output     [127:0] rec_data,
    output     [4:0]   rec_blk,
    output     [6:0]   rec_mbx,
    output     [6:0]   rec_mby,
    output reg [31:0]  sim_n_err
);
    // bench controls
    reg [15:0] nal_extra = 16'd0;
    integer    hang_mb = -1;
    reg        slow = 1'b0;

    localparam [3:0] IDLE = 0, HDR0 = 1, HDR1 = 2, PIX = 3, RDREQ = 4, RDDAT = 5, WRREQ = 6, WRDAT = 7,
                     NALMB = 8, NALX = 9, TAIL = 10, FIN = 11;
    reg [3:0]  st;
    reg [6:0]  r_w, r_h, bt, mx, my;
    reg [5:0]  r_qp;
    reg        r_p, r_idr;
    reg [3:0]  r_fn;
    reg [15:0] r_id, xj;
    reg [23:0] r_wd, wd;
    reg [31:0] r_ref, r_rec, cs, rs, nbytes, cyc;
    reg [31:0] mb [0:95];
    reg [15:0] k;
    reg [5:0]  wb;
    reg [15:0] lfsr = 16'hACE1;
    wire       hang = hang_mb >= 0 && k == hang_mb && st == PIX && bt == 7'd0;

    assign busy         = st != IDLE;
    assign pix_ready    = st == PIX && !hang && (!slow || lfsr[0]);
    assign nal_valid    = st == HDR0 || st == HDR1 || st == NALMB || st == NALX || st == TAIL;
    assign rd_req_valid = st == RDREQ;
    assign rd_req_addr  = r_ref + 32'd384 * k;
    assign rd_req_len   = 6'd47;
    assign rd_ready     = 1'b1;
    assign wr_req_valid = st == WRREQ;
    assign wr_req_addr  = r_rec + 32'd384 * k;
    assign wr_req_len   = 6'd47;
    assign wr_valid     = st == WRDAT;
    wire [7:0] xb       = {2'd0, r_qp} + 8'd1;
    assign wr_data      = {mb[{wb, 1'b1}], mb[{wb, 1'b0}]} ^ {8{xb}};
    assign wr_last      = wb == 6'd47;
    assign rec_valid = 1'b0, rec_data = 128'd0, rec_blk = 5'd0, rec_mbx = 7'd0, rec_mby = 7'd0;

    wire        pix_x  = pix_valid && pix_ready;
    wire        nal_x  = nal_valid && nal_ready;
    wire        last_x = mx == r_w - 7'd1, last_y = my == r_h - 7'd1;
    wire        f_err  = pix_x && (pix_sof != (k == 16'd0 && bt == 7'd0) || pix_eol != (bt == 7'd95 && last_x));
    wire [2:0]  kb     = nal_keep[3] ? 3'd4 : nal_keep[2] ? 3'd3 : nal_keep[1] ? 3'd2 : 3'd1;

    always @(*) begin
        nal_keep = 4'hF;
        nal_last = 1'b0;
        case (st)
            HDR0:  nal_data = {r_id, 4'd0, r_fn, 2'd0, r_qp};
            HDR1:  nal_data = {14'd0, r_p, r_idr, 1'b0, r_h, 1'b0, r_w};
            NALMB: nal_data = cs ^ rs;
            NALX:  nal_data = cs + {16'd0, xj};
            default: begin
                nal_data = 32'hE0F00000 | {16'd0, k};
                nal_keep = (4'd2 << r_fn[1:0]) - 4'd1;
                nal_last = 1'b1;
            end
        endcase
    end

    always @(posedge clk) begin
        done <= 1'b0;
        lfsr <= {lfsr[14:0], lfsr[15] ^ lfsr[13] ^ lfsr[12] ^ lfsr[10]};
        if (rst) begin
            st <= IDLE; sim_n_err <= 32'd0;
            st_dropped <= 1'b0; err_framing <= 1'b0; err_watchdog <= 1'b0; err_overflow <= 1'b0;
            err_unsupported <= 1'b0;
        end else begin
            if (st != IDLE) cyc <= cyc + 32'd1;
            if (nal_x) nbytes <= nbytes + {29'd0, kb};
            // unexpected input outside a frame counts as a checker error
            if (st == IDLE && rd_valid) sim_n_err <= sim_n_err + 32'd1;
            // watchdog: clocks without progress while hung
            if (hang && r_wd != 24'd0) wd <= wd + 24'd1; else wd <= 24'd0;
            case (st)
                IDLE: if (start) begin
                    r_w <= mb_width; r_h <= mb_height; r_qp <= qp; r_p <= slice_type; r_idr <= idr;
                    r_fn <= frame_num; r_id <= idr_pic_id; r_wd <= wd_limit; r_ref <= ref_base;
                    r_rec <= rec_base;
                    k <= 16'd0; mx <= 7'd0; my <= 7'd0; bt <= 7'd0; cs <= 32'd0; rs <= 32'd0;
                    nbytes <= 32'd0; cyc <= 32'd0;
                    st_dropped <= 1'b0; err_framing <= 1'b0; err_watchdog <= 1'b0;
                    st <= HDR0;
                end
                HDR0: if (nal_x) st <= HDR1;
                HDR1: if (nal_x) st <= PIX;
                PIX: begin
                    if (pix_x) begin
                        mb[bt] <= pix_data;
                        cs <= {cs[30:0], cs[31]} ^ pix_data;
                        bt <= bt + 7'd1;
                        if (bt == 7'd95) begin
                            bt <= 7'd0;
                            st <= r_p ? RDREQ : WRREQ;
                        end
                    end
                    if (f_err || (r_wd != 24'd0 && wd >= r_wd)) begin
                        st_dropped <= 1'b1;
                        err_framing <= f_err;
                        err_watchdog <= !f_err;
                        st_bits <= {nbytes[28:0], 3'd0};
                        st_mb_count <= k;
                        st_cycles <= cyc;
                        done <= 1'b1;
                        st <= IDLE;
                    end
                end
                RDREQ: if (rd_req_ready) st <= RDDAT;
                RDDAT: if (rd_valid) begin
                    rs <= {rs[28:0], rs[31:29]} ^ rd_data[31:0] ^ rd_data[63:32];
                    if (rd_last) st <= WRREQ;
                end
                WRREQ: if (wr_req_ready) begin
                    wb <= 6'd0;
                    st <= WRDAT;
                end
                WRDAT: if (wr_ready) begin
                    wb <= wb + 6'd1;
                    if (wb == 6'd47) st <= NALMB;
                end
                NALMB: if (nal_x) begin
                    xj <= 16'd0;
                    st <= nal_extra != 16'd0 ? NALX : TAIL;
                    if (nal_extra == 16'd0) begin
                        k <= k + 16'd1;
                        mx <= last_x ? 7'd0 : mx + 7'd1;
                        if (last_x) my <= my + 7'd1;
                        cs <= 32'd0; rs <= 32'd0;
                        st <= (last_x && last_y) ? TAIL : PIX;
                    end
                end
                NALX: if (nal_x) begin
                    xj <= xj + 16'd1;
                    if (xj + 16'd1 == nal_extra) begin
                        k <= k + 16'd1;
                        mx <= last_x ? 7'd0 : mx + 7'd1;
                        if (last_x) my <= my + 7'd1;
                        cs <= 32'd0; rs <= 32'd0;
                        st <= (last_x && last_y) ? TAIL : PIX;
                    end
                end
                TAIL: if (nal_x) st <= FIN;
                FIN: begin
                    st_bits <= {nbytes[28:0], 3'd0};
                    st_mb_count <= k;
                    st_intra_count <= r_idr ? k : 16'd1;
                    st_skip_count <= {12'd0, r_fn};
                    st_cycles <= cyc;
                    st_max_mb_cycles <= r_qp == 6'd51 ? 24'h012345 : {17'd0, r_w};
                    done <= 1'b1;
                    st <= IDLE;
                end
                default: st <= IDLE;
            endcase
        end
    end
endmodule
