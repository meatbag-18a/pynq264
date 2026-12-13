// MB feeder of the mode A encoder (h264-core.md 4.1, D8; docs/frontend-interface.md): reads
// one input frame, MB-tiled in DDR (384 bytes per MB, raster MB order: 256 B luma, 64 B Cb,
// 64 B Cr), through an AXI3 read master (enc_axird, three 16-beat bursts per MB) and feeds
// it to the core's pixel input at the core's pace: each 64-bit beat is two pix beats, low
// half first (a tile is exactly the 96 pix beats of its MB, 4 bytes each, in order).
// pix_sof on the first beat of the frame, pix_eol on the last beat of the last MB of each
// MB row.
//
// start (pulse, when idle): base = the buffer's address (4 KiB aligned), mbw x mbh MBs.
// busy from start until the last beat has been taken by the core, or until an abort has
// drained. abort (pulse): the core dropped the frame (or a soft reset): stop, drop what is
// buffered, drain the read bursts already issued, then busy falls. `err` pulses for a read
// burst with an error response (the frame is fed regardless; the sequencer flags it).
//
// Reads run ahead of the core by at most MAX_OUT bursts in the port plus two beats here;
// R is back-pressured through the two-beat buffer (RREADY is a function of registers).
`default_nettype none
module enc_feeder #(
    parameter integer MAX_OUT = 6
) (
    input  wire        clk,
    input  wire        rst,
    input  wire        start,
    input  wire [31:0] base,
    input  wire [6:0]  mbw,
    input  wire [6:0]  mbh,
    input  wire        abort,
    output wire        busy,
    output wire        err,
    // core pixel input
    output wire        pix_valid,
    input  wire        pix_ready,
    output wire [31:0] pix_data,
    output wire        pix_sof,
    output wire        pix_eol,
    // AXI3 read channels
    output wire [31:0] araddr,
    output wire [3:0]  arlen,
    output wire        arvalid,
    input  wire        arready,
    input  wire [63:0] rdata,
    input  wire [1:0]  rresp,
    input  wire        rlast,
    input  wire        rvalid,
    output wire        rready
);
    localparam [1:0] IDLE = 2'd0, RUN = 2'd1, FLUSH = 2'd2;
    reg  [1:0]  st;
    reg         req_more;               // MBs left to request
    reg  [6:0]  qx, qy;                 // position of the next MB to request
    reg  [31:7] req_a;                  // next tile address / 128 (a tile is 3 x 128 bytes)
    reg  [6:0]  r_w, r_h;
    wire        rd_idle;
    wire        flush = st == FLUSH;
    wire        req_valid = st == RUN && req_more;
    wire        req_ready;
    wire        d_valid, d_ready;
    wire [63:0] d_data;

    enc_axird #(.MAX_OUT(MAX_OUT)) rd (.clk(clk), .rst(rst), .flush(flush), .idle(rd_idle), .err(err),
        .req_valid(req_valid), .req_ready(req_ready), .req_addr({req_a, 7'd0}), .req_len(6'd47),
        .dat_valid(d_valid), .dat_ready(d_ready), .dat_data(d_data), .dat_last(),
        .araddr(araddr), .arlen(arlen), .arvalid(arvalid), .arready(arready),
        .rdata(rdata), .rresp(rresp), .rlast(rlast), .rvalid(rvalid), .rready(rready));

    // two-beat buffer
    reg  [63:0] b0, b1;
    reg  [1:0]  cnt;
    reg         hi;                     // the high half of b0 is next
    assign d_ready = cnt != 2'd2;
    wire        push = d_valid && d_ready;
    assign pix_valid = cnt != 2'd0 && st == RUN;
`ifdef ENC_BUG_FEED_SWAP
    assign pix_data  = hi ? b0[31:0] : b0[63:32];   // broken variant
`else
    assign pix_data  = hi ? b0[63:32] : b0[31:0];
`endif
    wire        pix_x = pix_valid && pix_ready;
    wire        pop   = pix_x && hi;

    // position of the beat at the output
    reg  [6:0]  bt, ox, oy;
    wire        last_bt = bt == 7'd95;
    wire        last_x  = ox == r_w - 7'd1;
    wire        last_y  = oy == r_h - 7'd1;
    reg         first;
    assign pix_sof = first;
`ifdef ENC_BUG_FEED_EOL
    assign pix_eol = last_bt;               // broken variant (sim/enc/broken.py)
`else
    assign pix_eol = last_bt && last_x;
`endif
    assign busy    = st != IDLE;

    always @(posedge clk) begin
        if (rst) begin
            st <= IDLE; cnt <= 2'd0; hi <= 1'b0;
        end else begin
            case (st)
                IDLE: if (start) begin
                    st       <= RUN;
                    req_more <= 1'b1;
                    qx <= 7'd0; qy <= 7'd0;
                    req_a    <= base[31:7];
                    r_w <= mbw; r_h <= mbh;
                    bt <= 7'd0; ox <= 7'd0; oy <= 7'd0;
                    first <= 1'b1;
                    cnt <= 2'd0; hi <= 1'b0;
                end
                RUN: begin
                    if (req_valid && req_ready) begin
                        qx <= qx == r_w - 7'd1 ? 7'd0 : qx + 7'd1;
                        if (qx == r_w - 7'd1) begin
                            qy <= qy + 7'd1;
                            if (qy == r_h - 7'd1) req_more <= 1'b0;
                        end
                        req_a    <= req_a + 25'd3;
                    end
                    if (push) begin
                        if (cnt == 2'd0 || (cnt == 2'd1 && pop)) b0 <= d_data;
                        else                                     b1 <= d_data;
                    end else if (pop)
                        b0 <= b1;
                    cnt <= cnt + {1'b0, push} - {1'b0, pop};
                    if (pix_x) begin
                        hi    <= ~hi;
                        first <= 1'b0;
                        bt    <= last_bt ? 7'd0 : bt + 7'd1;
                        if (last_bt) begin
                            ox <= last_x ? 7'd0 : ox + 7'd1;
                            if (last_x) oy <= oy + 7'd1;
                            if (last_x && last_y) st <= IDLE;
                        end
                    end
                    if (abort) st <= FLUSH;
                end
                FLUSH: begin
                    cnt <= 2'd0; hi <= 1'b0;
`ifdef ENC_BUG_FEED_FLUSH
                    st <= IDLE;                 // broken variant: no drain
`else
                    if (rd_idle) st <= IDLE;
`endif
                end
                default: st <= IDLE;
            endcase
        end
    end
endmodule
`default_nettype wire
