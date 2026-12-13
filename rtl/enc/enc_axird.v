// AXI3 read master (64-bit, an S_AXI_HP port's AR / R channels) behind a request / data
// interface, for the MB feeder and the core's reference refill channel (h264-core.md 4.2).
//
// A request (req_addr, req_len = beats - 1, up to 64 beats) is cut into INCR bursts of at
// most 16 beats; its data comes back on dat_* in order, dat_last on the request's last beat.
// req_addr must be a multiple of 128 bytes (the callers read 384-byte MB tiles from 4 KiB
// aligned buffers), so no burst crosses a 4 KiB boundary. One ARID (0): data returns in
// request order. Requests are taken one at a time, but bursts are issued without waiting
// for data, up to MAX_OUT bursts outstanding (the core keeps <= 4 requests = 12 bursts
// open; the feeder is limited to MAX_OUT).
//
// The R channel is passed through: dat_valid = RVALID, RREADY = dat_ready. `err` pulses
// for each burst that had a beat with RRESP != OKAY (the data is passed on regardless).
//
// flush (level): for a frame abort or the soft reset. No new request is taken and the open
// request's remaining bursts are not issued (an ARVALID already up completes); every beat
// that arrives is taken and dropped (dat_valid stays low). `idle` is high when nothing is
// outstanding; the caller holds flush until then.
`default_nettype none
module enc_axird #(
    parameter integer MAX_OUT = 15            // bursts outstanding, 1..15
) (
    input  wire        clk,
    input  wire        rst,
    input  wire        flush,
    output wire        idle,
    output reg         err,
    input  wire        req_valid,
    output wire        req_ready,
    input  wire [31:0] req_addr,
    input  wire [5:0]  req_len,
    output wire        dat_valid,
    input  wire        dat_ready,
    output wire [63:0] dat_data,
    output wire        dat_last,
    output reg  [31:0] araddr,
    output reg  [3:0]  arlen,
    output reg         arvalid,
    input  wire        arready,
    input  wire [63:0] rdata,
    input  wire [1:0]  rresp,
    input  wire        rlast,
    input  wire        rvalid,
    output wire        rready
);
    reg         open;                   // a request is being cut into bursts
    reg  [6:0]  rem;                    // beats not yet covered by an AR
    reg  [31:7] nxt;                    // address of the next burst (128-byte units)
    reg  [15:0] lastq;                  // per outstanding burst: last of its request
    reg  [3:0]  wp, rp;
    wire [3:0]  n_out = wp - rp;
    reg         berr;                   // an error beat seen in the current burst

    assign req_ready = !open && !flush && !rst;
    wire        take  = req_valid && req_ready;
    wire        big   = rem > 7'd16;
    wire        issue = open && !arvalid && n_out < MAX_OUT[3:0] && !flush;
    wire        r_x   = rvalid && rready;

    assign dat_valid = rvalid && !flush;
    assign dat_data  = rdata;
`ifdef ENC_BUG_RD_LAST
    assign dat_last  = rlast;               // broken variant (sim/enc/broken.py)
`else
    assign dat_last  = rlast && lastq[rp];
`endif
    assign rready    = flush || dat_ready;
    assign idle      = !open && !arvalid && n_out == 4'd0;

    always @(posedge clk) begin
        err <= 1'b0;
        if (rst) begin
            open <= 1'b0; arvalid <= 1'b0; wp <= 4'd0; rp <= 4'd0; berr <= 1'b0;
        end else begin
            if (take) begin
                open <= 1'b1;
                rem  <= {1'b0, req_len} + 7'd1;
                nxt  <= req_addr[31:7];
            end
            if (arvalid && arready) arvalid <= 1'b0;
            if (issue) begin
                arvalid   <= 1'b1;
                araddr    <= {nxt, 7'd0};
                arlen     <= big ? 4'd15 : rem[3:0] - 4'd1;
                lastq[wp] <= !big;
                wp        <= wp + 4'd1;
                nxt       <= nxt + 25'd1;
                rem       <= big ? rem - 7'd16 : 7'd0;
                if (!big) open <= 1'b0;
            end
            if (flush) open <= 1'b0;
            if (r_x) begin
                if (rlast) begin
                    rp   <= rp + 4'd1;
                    berr <= 1'b0;
                    err  <= berr || rresp != 2'b00;
                end else if (rresp != 2'b00)
                    berr <= 1'b1;
            end
        end
    end
endmodule
`default_nettype wire
