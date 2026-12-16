// NAL writer of the mode A encoder (docs/encoder-interface.md): the core's slice NAL stream
// (h264-core.md 4.3: 32-bit words, first byte in bits 7:0, nal_keep on the last word) ->
// DDR ring through an AXI3 write master (an S_AXI_HP port's write channels), one frame at
// a time, with ring flow control against the PS's read pointer. After cap_audio.v (the
// audio ring), whose burst and pointer scheme it keeps:
//  - free-running byte counts (mod 2^32), ring offset = count & (ring_size - 1); 64-bit
//    beats; INCR bursts of up to 16 beats that never cross a 128-byte boundary of the ring
//    offset (ring_base 4 KiB aligned, ring_size a power of two >= 4 KiB: none crosses
//    4 KiB); a burst goes out when the data up to the next 128-byte boundary is in the data
//    FIFO, or to flush a closed frame; W leads AW's handshake; <= 8 bursts outstanding.
//
// Frame protocol (the sequencer, enc_seq.v):
//   open   (pulse)  a frame starts: f_start = the current allocation count (8-aligned);
//                   NAL words are taken from now on.
//   close  (pulse)  the core's `done`: no more words; a half-filled beat is flushed (padded
//                   with zero bytes; the padding up to the 8-byte boundary is written as 0).
//   f_done (level)  from the close until the next open: every byte of the frame has its B
//                   response. f_len = NAL bytes, f_axi_err = a B response was not OKAY,
//                   f_ovf = the frame did not fit (below).
// An aborted frame is closed without nal_last: its bytes so far stay allocated.
//
// Flow control: a word is taken only if the ring has room beyond what the PS has not
// released (alloc - rd_ptr <= ring_size - MARGIN) and the data FIFO has room; otherwise
// nal_ready is low and the core stalls (ring_wait). If the ring is full although the PS
// has released everything before this frame (rd_ptr = f_start), the frame alone is larger
// than the ring and could never complete: the rest of it is taken and dropped (f_ovf).
//
// stop (level): soft reset: no new bursts; axi_idle when the issued ones have their B
// responses. clr (pulse) then clears every pointer.
`default_nettype none
module enc_nalwr #(
    parameter integer DAT_AW = 9              // data FIFO: 2^DAT_AW beats (block RAM)
) (
    input  wire        clk,
    input  wire        clr,
    input  wire        stop,
    output wire        axi_idle,
    // configuration (static while frames run)
    input  wire [31:12] ring_base,
    input  wire [31:0] ring_size,
    input  wire [31:0] rd_ptr,          // bytes released by the PS (this clock)
    // frame protocol
    input  wire        open,
    input  wire        close,
    output wire        f_done,
    output reg  [31:0] f_start,
    output reg  [31:0] f_len,
    output reg         f_axi_err,
    output reg         f_ovf,
    output reg         ring_wait,
    output wire [31:0] alloc,           // bytes allocated so far
    // core NAL output
    input  wire        nal_valid,
    output wire        nal_ready,
    input  wire [31:0] nal_data,
    input  wire [3:0]  nal_keep,
    input  wire        nal_last,
    // AXI3 write channels
    output reg  [31:0] awaddr,
    output reg  [3:0]  awlen,
    output reg         awvalid,
    input  wire        awready,
    output wire [63:0] wdata,
    output wire        wlast,
    output wire        wvalid,
    input  wire        wready,
    input  wire [1:0]  bresp,
    input  wire        bvalid,
    output wire        bready
);
    localparam [31:0] MARGIN = 32'd64;
    localparam [1:0] F_IDLE = 2'd0, F_OPEN = 2'd1, F_CLOSING = 2'd2, F_CLOSED = 2'd3;
    reg  [1:0]  fs;
    reg  [31:3] alloc_w;                // beats pushed into the data FIFO (= allocated)
    reg  [31:3] sent_w;                 // beats covered by an issued AW
    reg  [31:3] bdone_w;                // beats with a B response
    reg         half_v;
    reg  [31:0] half;
    reg         space_ok, rd_eq, d_full_m;
    wire [31:0] mask = ring_size - 32'd1;
    wire [31:0] alloc_b = {alloc_w, 3'd0};
    assign alloc = alloc_b;

    // ---- data FIFO
    wire        d_valid, d_pop;
    wire [63:0] d_dout;
    reg         d_push;
    reg  [63:0] d_din;
    wire [DAT_AW+1:0] d_level;
    cap_fifo #(.W(64), .AW(DAT_AW)) dfifo (.clk(clk), .clr(clr), .push(d_push), .din(d_din), .full(),
        .pop(d_pop), .dout(d_dout), .valid(d_valid), .level(d_level));

    // ---- input: words -> beats
    wire [31:0] kmask  = {{8{nal_keep[3]}}, {8{nal_keep[2]}}, {8{nal_keep[1]}}, {8{nal_keep[0]}}};
    wire [31:0] nal_m  = nal_data & kmask;
    wire [2:0]  nbytes = {2'd0, nal_keep[0]} + {2'd0, nal_keep[1]} + {2'd0, nal_keep[2]} + {2'd0, nal_keep[3]};
    wire        room   = space_ok && !d_full_m;
    assign nal_ready = fs == F_OPEN && (room || f_ovf);
    wire        acc    = nal_valid && nal_ready;
`ifdef ENC_BUG_NAL_FDONE
    assign f_done = fs == F_CLOSED && sent_w == alloc_w;    // broken variant: B not awaited
`else
    assign f_done = fs == F_CLOSED && bdone_w == alloc_w;
`endif

    always @(posedge clk) begin
        d_push    <= 1'b0;
`ifdef ENC_BUG_NAL_SPACE
        space_ok  <= 1'b1;                  // broken variant (sim/enc/broken.py): no flow control
`else
        space_ok  <= (alloc_b - rd_ptr) <= ring_size - MARGIN && ring_size >= MARGIN;
`endif
        rd_eq     <= rd_ptr == f_start;
        d_full_m  <= d_level >= (1 << DAT_AW) - 4;
        ring_wait <= fs == F_OPEN && nal_valid && !space_ok && !f_ovf;
        if (clr) begin
            fs <= F_IDLE; half_v <= 1'b0; f_ovf <= 1'b0;
        end else begin
            if (acc && !f_ovf) begin
                if (!half_v && !nal_last) begin
                    half   <= nal_m;
                    half_v <= 1'b1;
                end else begin
                    d_din   <= half_v ? {nal_m, half} : {32'd0, nal_m};
                    d_push  <= 1'b1;
                    half_v  <= 1'b0;
                end
            end
            case (fs)
                F_IDLE, F_CLOSED: if (open) begin
                    fs      <= F_OPEN;
                    f_ovf   <= 1'b0;
                    half_v  <= 1'b0;
                end
                F_OPEN: begin
                    // the frame alone fills the ring: drop the rest of it
                    // (a half beat already taken is still flushed at the close)
                    if (nal_valid && !space_ok && rd_eq && !f_ovf)
                        f_ovf <= 1'b1;
                    if (close) fs <= F_CLOSING;
                end
                F_CLOSING: begin
                    if (half_v) begin
                        d_din   <= {32'd0, half};
                        d_push  <= 1'b1;
                        half_v  <= 1'b0;
                    end
                    fs <= F_CLOSED;
                end
            endcase
        end
    end

    // allocation count, frame start and length: one synchronous clear each (clr; for the
    // length also a frame's open), so that it maps onto the flip-flops' reset pins
    wire f_open  = (fs == F_IDLE || fs == F_CLOSED) && open;
    wire beat    = (acc && !f_ovf && (half_v || nal_last)) || (fs == F_CLOSING && half_v);
    always @(posedge clk) begin
        if (clr) alloc_w <= 29'd0;
        else if (beat) alloc_w <= alloc_w + 29'd1;
        if (clr) f_start <= 32'd0;
        else if (f_open) f_start <= alloc_b;
        if (clr || f_open) f_len <= 32'd0;
        else if (acc && !f_ovf) f_len <= f_len + {29'd0, nbytes};
    end

    // ---- AW
    // The issue decision is taken from registers (timing: the 29-bit subtract avail =
    // alloc_w - sent_w -> compare -> issue -> CE of the AW registers was the routed clk_core
    // limit of cp31 E7; cf. cap_audio e5b22ed):
    //  - avail_r = alloc_w - sent_w, updated with the same events (beat +1, issue -blen); it
    //    fits DAT_AW + 2 bits: alloc_w - sent_w <= alloc_w - popped beats = d_level;
    //  - cand_r / blen_r: the burst decision (big or flush, <= 8 outstanding) and its length,
    //    taken from the state of the clock before. Valid at the next clock: issue needs
    //    !awvalid, so no issue happened in that clock (sent_w, aw_p, aroom unchanged), and
    //    otherwise avail only grows (beats) and the outstanding count only falls (B), so a
    //    one-clock-old decision is a burst that the current state allows as well (flush: in
    //    F_CLOSED no beats arrive; a flush taken just after the next open writes allocated
    //    beats of the closed frame, which is still correct). Bursts start at most one clock
    //    later than before.
    localparam integer AVW = DAT_AW + 2;
    reg  [4:0]  bq [0:7];               // burst lengths (beats), AW -> W -> B
    reg  [3:0]  aw_p, w_p, b_p;
    reg  [AVW-1:0] avail_r;
    reg         cand_r;
    reg  [4:0]  blen_r;
`ifdef ENC_BUG_NAL_128
    wire [4:0]  aroom = 5'd16;              // broken variant: bursts cross 128-byte boundaries
`else
    wire [4:0]  aroom = 5'd16 - {1'b0, sent_w[6:3]};
`endif
    wire        big   = avail_r >= {{(AVW-5){1'b0}}, aroom};
    wire        flush = fs == F_CLOSED && avail_r != {AVW{1'b0}};
    wire        issue = !awvalid && !clr && !stop && cand_r;
`ifdef ENC_BUG_NAL_AVAIL
    wire [4:0]  avail_dec = blen_r - 5'd1;  // broken variant: avail_r out of step with sent_w
`else
    wire [4:0]  avail_dec = blen_r;
`endif
    always @(posedge clk) begin
        if (clr) begin
            awvalid <= 1'b0; sent_w <= 29'd0; aw_p <= 4'd0;
            avail_r <= {AVW{1'b0}}; cand_r <= 1'b0;
        end else begin
            avail_r <= avail_r + {{(AVW-1){1'b0}}, beat} - (issue ? {{(AVW-5){1'b0}}, avail_dec} : {AVW{1'b0}});
            cand_r  <= (aw_p - b_p) < 4'd8 && (big || flush);
            if (awvalid && awready) awvalid <= 1'b0;
            if (issue) begin
                awvalid <= 1'b1;
                awaddr  <= {ring_base, 12'd0} + ({sent_w, 3'd0} & mask);
                awlen   <= blen_r[3:0] - 4'd1;
                bq[aw_p[2:0]] <= blen_r;
                aw_p    <= aw_p + 4'd1;
                sent_w  <= sent_w + {24'd0, blen_r};
            end
        end
        blen_r <= big ? aroom : avail_r[4:0];
    end
`ifdef SIM
    always @(posedge clk)
        if (!clr && {{(29-AVW){1'b0}}, avail_r} !== alloc_w - sent_w) begin
            $display("%0t ps: enc_nalwr: ERROR: avail_r out of step", $time);
            $fatal(1, "enc_nalwr: avail_r out of step");
        end
`endif

    // ---- W
    reg        w_act;
    reg  [4:0] w_cnt;
    assign wvalid = w_act && d_valid;
    assign wdata  = d_dout;
    assign wlast  = w_cnt == 5'd1;
    assign d_pop  = wvalid && wready;
    always @(posedge clk) begin
        if (clr) begin
            w_act <= 1'b0; w_p <= 4'd0;
        end else if (!w_act) begin
            if (w_p != aw_p) begin
                w_act <= 1'b1;
                w_cnt <= bq[w_p[2:0]];
            end
        end else if (d_pop) begin
            w_cnt <= w_cnt - 5'd1;
            if (w_cnt == 5'd1) begin
                w_act <= 1'b0;
                w_p   <= w_p + 4'd1;
            end
        end
    end

    // ---- B
    assign bready = 1'b1;
    always @(posedge clk) begin
        if (clr) begin
            b_p <= 4'd0; bdone_w <= 29'd0; f_axi_err <= 1'b0;
        end else begin
            if (open && fs != F_OPEN && fs != F_CLOSING) f_axi_err <= 1'b0;
            if (bvalid) begin
                b_p     <= b_p + 4'd1;
                bdone_w <= bdone_w + {24'd0, bq[b_p[2:0]]};
                if (bresp != 2'b00) f_axi_err <= 1'b1;
            end
        end
    end
    assign axi_idle = aw_p == b_p && !awvalid && !w_act;
endmodule
`default_nettype wire
