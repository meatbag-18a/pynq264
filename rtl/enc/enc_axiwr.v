// AXI3 write master (64-bit, an S_AXI_HP port's AW / W / B channels) for the core's
// reconstruction channel (h264-core.md 4.2: a request, then its data beats in order).
//
// A request (req_addr, req_len = beats - 1, up to 64 beats; req_addr a multiple of 128
// bytes, see enc_axird.v) is cut into INCR bursts of at most 16 beats. One request at a
// time; the next is taken when all AWs and W beats of the previous one are out (its B
// responses may still be open). W beats pass straight from dat_* once the AW of their
// burst has been issued (AWVALID up; AXI3 lets W lead AW's handshake, as in cap_audio.v).
// `err` pulses for each B response that is not OKAY.
//
// flush (level): for the soft reset, when the core will not deliver the rest of an open
// request's data. No new request is taken. A beat that is already on the W channel stays
// until it is taken (AXI: valid and payload are held), so the source must keep its data up
// until `flushing` rises: the sequencer resets the core only then. From then on the open
// request's bursts are completed with strobe-less beats (nothing is written). `idle`:
// nothing open and no B response outstanding; the caller holds flush until then.
`default_nettype none
module enc_axiwr (
    input  wire        clk,
    input  wire        rst,
    input  wire        flush,
    output wire        idle,
    output wire        flushing,
    output reg         err,
    input  wire        req_valid,
    output wire        req_ready,
    input  wire [31:0] req_addr,
    input  wire [5:0]  req_len,
    input  wire        dat_valid,
    output wire        dat_ready,
    input  wire [63:0] dat_data,
    output reg  [31:0] awaddr,
    output reg  [3:0]  awlen,
    output reg         awvalid,
    input  wire        awready,
    output wire [63:0] wdata,
    output wire [7:0]  wstrb,
    output wire        wlast,
    output wire        wvalid,
    input  wire        wready,
    input  wire [1:0]  bresp,
    input  wire        bvalid,
    output wire        bready
);
    reg  [6:0]  rem_aw;                 // beats not yet covered by an AW
    reg  [6:0]  rem_w;                  // beats not yet sent
    reg  [6:0]  cred;                   // beats covered by an issued AW and not yet sent
    reg  [3:0]  wpos;                   // beat within the burst
    reg  [31:7] nxt;
    reg  [4:0]  n_b;                    // B responses outstanding
    wire        busy = rem_aw != 7'd0 || rem_w != 7'd0;

    assign req_ready = !busy && !flush && !rst;
    wire        take  = req_valid && req_ready;
    wire        big   = rem_aw > 7'd16;
    wire [4:0]  blen  = big ? 5'd16 : rem_aw[4:0];
    wire        issue = rem_aw != 7'd0 && !awvalid && n_b < 5'd15;
    wire        w_ok  = cred != 7'd0;
    reg         fl;                     // flushing: the data source is gone
    reg         pend;                   // a source beat was presented and not taken
    wire        src   = !fl && (!flush || pend);
`ifdef ENC_BUG_WR_FLUSH
    assign wvalid    = w_ok && dat_valid && src;    // broken variant: open bursts are left
`else
    assign wvalid    = w_ok && (fl || (dat_valid && src));
`endif
    assign dat_ready = w_ok && wready && src;
    assign wdata     = dat_data;
`ifdef ENC_BUG_WR_STRB
    assign wstrb     = 8'hff;               // broken variant: the flush writes
`else
    assign wstrb     = fl ? 8'h00 : 8'hff;
`endif
    assign flushing  = fl;
    assign wlast     = wpos == 4'd15 || rem_w == 7'd1;
    wire        w_x   = wvalid && wready;
    assign bready    = 1'b1;
    wire        aw_x  = awvalid && awready;
    assign idle      = !busy && !awvalid && n_b == 5'd0;

    always @(posedge clk) begin
        err <= 1'b0;
        if (rst) begin
            rem_aw <= 7'd0; rem_w <= 7'd0; cred <= 7'd0; wpos <= 4'd0; n_b <= 5'd0;
            awvalid <= 1'b0; fl <= 1'b0; pend <= 1'b0;
        end else begin
            pend <= wvalid && !wready && !fl;
            fl   <= flush && (fl || !(wvalid && !wready));
            if (take) begin
                rem_aw <= {1'b0, req_len} + 7'd1;
                rem_w  <= {1'b0, req_len} + 7'd1;
                nxt    <= req_addr[31:7];
                wpos   <= 4'd0;
            end
            if (aw_x) awvalid <= 1'b0;
            if (issue) begin
                awvalid <= 1'b1;
                awaddr  <= {nxt, 7'd0};
                awlen   <= blen[3:0] - 4'd1;
                nxt     <= nxt + 25'd1;
                rem_aw  <= rem_aw - {2'd0, blen};
            end
            cred <= cred + (issue ? {2'd0, blen} : 7'd0) - {6'd0, w_x};
            if (w_x) begin
                rem_w <= rem_w - 7'd1;
                wpos  <= wlast ? 4'd0 : wpos + 4'd1;
            end
            n_b <= n_b + {4'd0, issue} - {4'd0, bvalid};
            if (bvalid && bresp != 2'b00) err <= 1'b1;
        end
    end
endmodule
`default_nettype wire
